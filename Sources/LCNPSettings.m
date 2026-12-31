// LCNPSettings.m
// LC原生插件（LC-iOSNative）
// 功能开关 + 设置/源/模块三页。风格照 iOS 原生（系统设置式分组列表、系统字体、
// SF Symbols），不照抄 LC 界面。全部防御性：读不到 LC 数据给中文空状态，绝不闪退。

#import "LCNPSettings.h"
#import "LCNPLog.h"
#import "LCNPDesktop.h"
#import "LCNPFloatingBall.h"
#import "LCNPPet.h"
#import "LCNPGuest.h"
#import <objc/message.h>
#import <dlfcn.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <PhotosUI/PhotosUI.h>
#import <ImageIO/ImageIO.h>
#import <CommonCrypto/CommonDigest.h>
#import <Security/Security.h>
#import <sys/stat.h>

// 全局玻璃/圆角风格助手已下沉 LCNPCommon 统一提供（与 Desktop/Guest
// 同一份实现，键名/默认值/遮罩逻辑不再三处漂移）；本文件只声明使用。
// 签名与 LCNPCommon 统一实现一致（LaunchAnimationStyle 含
// 旧开关迁移，StyleGlass 幂等重套）：
extern id LCNPStyleStored(NSString *suffix);
extern BOOL LCNPStyleGlassEnabled(void);
extern CGFloat LCNPStyleTransparency(void);
extern CGFloat LCNPStyleCorner(CGFloat radius);
extern NSInteger LCNPLaunchAnimationStyle(void);
extern UIVisualEffectView *LCNPStyleGlass(UIVisualEffectView *view);

/// Tweaks 双目录推导（自更新与模块页共用一份）：
/// 原生 Documents/Tweaks 在前、应用组 LiveContainer/Tweaks 在后。
static NSArray<NSURL *> *LCNPSettingsTweakDirectoryURLs(void) {
    NSMutableArray<NSURL *> *urls = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    @try {
        for (NSURL *apps in @[[LCNPEnv privateApplicationsURL] ?: [NSNull null],
                              [LCNPEnv sharedApplicationsURL] ?: [NSNull null]]) {
            if (![apps isKindOfClass:[NSURL class]]) continue;
            NSURL *tweaks = [[apps URLByDeletingLastPathComponent]
                URLByAppendingPathComponent:@"Tweaks" isDirectory:YES];
            NSString *key = tweaks.URLByResolvingSymlinksInPath.path
                ?: tweaks.path;
            if (key.length > 0 && ![seen containsObject:key]) {
                [seen addObject:key];
                [urls addObject:tweaks];
            }
        }
    } @catch (NSException *exception) {}
    return urls;
}

/// 给 Mach-O 文件补 rpath（自更新与模块导入共用一份）：
/// 宿主符号在才调，找不到不拦。
static void LCNPSettingsPatchRPathAtFileURL(NSURL *file) {
    @try {
        if (file == nil) return;
        typedef void (^LCNPParseCallback)(const char *, void *, int,
                                          void *, uint64_t);
        typedef id (*LCNPParseFn)(const char *, BOOL, LCNPParseCallback);
        typedef void (*LCNPPatchFn)(const char *, void *);
        LCNPParseFn parse = (LCNPParseFn)dlsym(RTLD_DEFAULT,
                                               "LCParseMachO");
        LCNPPatchFn patch = (LCNPPatchFn)dlsym(RTLD_DEFAULT,
                                               "LCPatchAddRPath");
        if (parse == NULL || patch == NULL) return;
        parse(file.path.UTF8String, NO,
              ^(const char *path, void *header, int fd, void *filePtr,
                uint64_t size) {
                  patch(path, header);
              });
    } @catch (NSException *exception) {}
}

static NSString *const LCNPRepoURLString = @"https://github.com/boshao1996/LC-iOSNative";
static NSString *const LCNPSanHeYiRepoURLString = @"https://github.com/boshao1996/LC-SanHeYi";
static NSString *const LCNPUpdateRepo = @"boshao1996/LC-iOSNative";

/// 更新弹窗标题真居中：系统标题标签宽度只包文字且靠左，
/// 只改 textAlignment 不居中（真机截图证），须把标签撑满
/// 父视图可用宽再居中对齐；调用方在 layoutIfNeeded 之后调
/// 且之后不再触发布局，免自动布局把 frame 冲回靠左。
/// 正文左对齐不变，找不到就什么都不做，照常弹出。
static void LCNPSettingsCenterAlertTitleLabel(UIView *view,
                                              NSString *title) {
    if (view == nil || title.length == 0) return;
    if ([view isKindOfClass:[UILabel class]] &&
        [((UILabel *)view).text isEqualToString:title]) {
        UILabel *label = (UILabel *)view;
        label.textAlignment = NSTextAlignmentCenter;
        UIView *parent = label.superview;
        if (parent != nil && parent.bounds.size.width > 0.0) {
            CGFloat margin = label.frame.origin.x;
            if (margin < 0.0 || margin > 40.0) margin = 16.0;
            CGFloat width = parent.bounds.size.width - margin * 2.0;
            if (width > label.frame.size.width) {
                CGRect frame = label.frame;
                frame.origin.x = margin;
                frame.size.width = width;
                label.frame = frame;
            }
        }
        return;
    }
    for (UIView *subview in view.subviews) {
        LCNPSettingsCenterAlertTitleLabel(subview, title);
    }
}

#pragma mark - 功能开关

@interface LCNPSettings ()
+ (NSURL *)customWallpaperFileURL;
+ (NSURL *)customWallpaperGIFFileURL;
/// 是否已设置自定义背景图片：只查文件大小/旧存值长度，
/// 不把整张图读进内存（设置页每行配置都要问一次）。
+ (BOOL)hasCustomWallpaper;
@end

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
                colorWithAlphaComponent:0.55];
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

@implementation LCNPSettings

+ (BOOL)boolForKey:(NSString *)key defaultValue:(BOOL)defaultValue {
    @try {
        id value = [[LCNPEnv pluginDefaults]
            objectForKey:[LCNPDefaultsPrefix stringByAppendingString:key]];
        if ([value isKindOfClass:[NSNumber class]]) {
            return [(NSNumber *)value boolValue]; // 已选过 = 尊重存值
        }
        return defaultValue; // 没存过 = 用该开关自己的默认
    } @catch (NSException *exception) {
        return defaultValue;
    }
}

+ (BOOL)boolForKey:(NSString *)key {
    return [self boolForKey:key defaultValue:YES];
}

+ (void)setBool:(BOOL)value forKey:(NSString *)key {
    @try {
        NSUserDefaults *defaults = [LCNPEnv pluginDefaults];
        [defaults setBool:value
                   forKey:[LCNPDefaultsPrefix stringByAppendingString:key]];
        [defaults synchronize];
    } @catch (NSException *exception) {
        // 存不下也不崩，下次仍按默认开。
    }
}

+ (BOOL)launchAnimationEnabled { return [self boolForKey:@"module.launchAnimation"]; }
// 悬浮球未选过时默认开启；用户已手动关过则尊重存值。
+ (BOOL)floatingBallEnabled {
    return [self boolForKey:@"module.floatingBall" defaultValue:YES];
}
+ (BOOL)dockEnabled { return [self boolForKey:@"module.dock"]; }
+ (BOOL)searchEnabled { return [self boolForKey:@"module.search"]; }
+ (BOOL)backgroundKeepAliveEnabled {
    return [self boolForKey:@"module.backgroundKeepAlive" defaultValue:YES];
}
// 三合一同款判定，时长改选项：无限（默认）/15/30 分钟/1/2/4 小时；
// 最小化省电保护默认开。已选过尊重存值。
+ (CGFloat)backgroundKeepAliveMinutes {
    return [self doubleForKey:@"module.backgroundKeepAliveMinutes"
                 defaultValue:0 min:0 max:240];
}
+ (BOOL)backgroundKeepAlivePowerSaveEnabled {
    return [self boolForKey:@"module.backgroundKeepAlivePowerSave"
               defaultValue:YES];
}
+ (BOOL)cardSmartTintEnabled {
    return [self boolForKey:@"appearance.cardSmartTint" defaultValue:YES];
}

+ (void)setLaunchAnimationEnabled:(BOOL)enabled { [self setBool:enabled forKey:@"module.launchAnimation"]; }
+ (void)setFloatingBallEnabled:(BOOL)enabled { [self setBool:enabled forKey:@"module.floatingBall"]; }

+ (CGFloat)doubleForKey:(NSString *)key
           defaultValue:(CGFloat)defaultValue
                    min:(CGFloat)minValue
                    max:(CGFloat)maxValue {
    @try {
        id value = [[LCNPEnv pluginDefaults]
            objectForKey:[LCNPDefaultsPrefix stringByAppendingString:key]];
        if ([value isKindOfClass:[NSNumber class]]) {
            return LCNPClamp([value doubleValue], minValue, maxValue);
        }
        return defaultValue;
    } @catch (NSException *exception) {
        return defaultValue;
    }
}
+ (void)setDouble:(CGFloat)value forKey:(NSString *)key {
    @try {
        NSUserDefaults *defaults = [LCNPEnv pluginDefaults];
        [defaults setObject:@(value)
                     forKey:[LCNPDefaultsPrefix stringByAppendingString:key]];
        [defaults synchronize];
    } @catch (NSException *exception) {
    }
}
// 旧悬浮球设置键原样恢复，用户以前调过的大小/透明度等继续生效。
+ (CGFloat)floatingBallDiameter {
    // 默认 60，单击展开的竖列图标跟随此大小与球同大；范围 36–72。
    // 旧默认 72/44 的存值一次性迁到 60（之后手动调回旧值不再迁）；
    // 其他已手动调过的大小尊重存值。
    @try {
        NSUserDefaults *defaults = [LCNPEnv pluginDefaults];
        NSString *key = [LCNPDefaultsPrefix
            stringByAppendingString:@"floatingBall.diameter"];
        NSString *migratedKey = [LCNPDefaultsPrefix
            stringByAppendingString:@"floatingBall.diameter60Migrated"];
        if (![defaults boolForKey:migratedKey]) {
            [defaults setBool:YES forKey:migratedKey];
            id stored = [defaults objectForKey:key];
            if ([stored isKindOfClass:[NSNumber class]] &&
                (fabs([stored doubleValue] - 72.0) < 0.5 ||
                 fabs([stored doubleValue] - 44.0) < 0.5)) {
                [defaults setObject:@60.0 forKey:key];
                [defaults synchronize];
                return 60.0;
            }
            [defaults synchronize];
        }
    } @catch (NSException *exception) {
    }
    return [self doubleForKey:@"floatingBall.diameter"
                 defaultValue:60.0 min:36.0 max:72.0];
}
+ (CGFloat)floatingBallOpacity {
    // 默认 80%，选项 30%/50%/80%/100%，范围 30%–100%；
    // 旧默认 54%/72% 的存值一次性迁到 80%（72% 已无此选项，
    // 之后手动选其他档位不再迁），其他已选过的不透明度尊重存值。
    @try {
        NSUserDefaults *defaults = [LCNPEnv pluginDefaults];
        NSString *key = [LCNPDefaultsPrefix
            stringByAppendingString:@"floatingBall.opacity"];
        NSString *migratedKey = [LCNPDefaultsPrefix
            stringByAppendingString:@"floatingBall.opacity80Migrated"];
        if (![defaults boolForKey:migratedKey]) {
            [defaults setBool:YES forKey:migratedKey];
            id stored = [defaults objectForKey:key];
            if ([stored isKindOfClass:[NSNumber class]] &&
                (fabs([stored doubleValue] - 0.54) < 0.005 ||
                 fabs([stored doubleValue] - 0.72) < 0.005)) {
                [defaults setObject:@0.80 forKey:key];
                [defaults synchronize];
                return 0.80;
            }
            [defaults synchronize];
        }
    } @catch (NSException *exception) {
    }
    return [self doubleForKey:@"floatingBall.opacity"
                 defaultValue:0.80 min:0.30 max:1.0];
}
+ (BOOL)floatingBallIdleHideEnabled {
    // 沿用旧闲置淡化开关的存值：以前关过闲置的仍关，默认开。
    return [self boolForKey:@"floatingBall.idleFadeEnabled"];
}
+ (NSTimeInterval)floatingBallIdleHideDelay {
    // 沿用旧淡化等待秒数作直接隐藏等待：未选过默认 10 秒，已选过尊重存值。
    return [self doubleForKey:@"floatingBall.idleFadeDelay"
                 defaultValue:10.0 min:1.0 max:10.0];
}
+ (BOOL)floatingBallEdgeSnapEnabled {
    return [self boolForKey:@"floatingBall.edgeSnapEnabled"];
}
+ (NSTimeInterval)floatingBallEdgeSnapDelay {
    // 未选过默认停 5 秒贴边吸附；已选过尊重存值，不覆盖。
    return [self doubleForKey:@"floatingBall.edgeSnapDelay"
                 defaultValue:5.0 min:1.0 max:10.0];
}
+ (BOOL)floatingBallRedDotBlinkEnabled {
    return [self boolForKey:@"floatingBall.redDotBlinkEnabled"];
}
+ (void)setFloatingBallDiameter:(CGFloat)diameter {
    [self setDouble:LCNPClamp(diameter, 36.0, 72.0)
             forKey:@"floatingBall.diameter"];
}
+ (void)setFloatingBallOpacity:(CGFloat)opacity {
    [self setDouble:LCNPClamp(opacity, 0.30, 1.0)
             forKey:@"floatingBall.opacity"];
}
+ (void)setFloatingBallIdleHideEnabled:(BOOL)enabled {
    [self setBool:enabled forKey:@"floatingBall.idleFadeEnabled"];
}
+ (void)setFloatingBallIdleHideDelay:(NSTimeInterval)delay {
    [self setDouble:LCNPClamp(delay, 1.0, 10.0)
             forKey:@"floatingBall.idleFadeDelay"];
}
+ (void)setFloatingBallEdgeSnapEnabled:(BOOL)enabled {
    [self setBool:enabled forKey:@"floatingBall.edgeSnapEnabled"];
}
+ (void)setFloatingBallEdgeSnapDelay:(NSTimeInterval)delay {
    [self setDouble:LCNPClamp(delay, 1.0, 10.0)
             forKey:@"floatingBall.edgeSnapDelay"];
}
+ (void)setFloatingBallRedDotBlinkEnabled:(BOOL)enabled {
    [self setBool:enabled forKey:@"floatingBall.redDotBlinkEnabled"];
}
+ (void)setDockEnabled:(BOOL)enabled { [self setBool:enabled forKey:@"module.dock"]; }
+ (void)setSearchEnabled:(BOOL)enabled { [self setBool:enabled forKey:@"module.search"]; }
+ (void)setBackgroundKeepAliveEnabled:(BOOL)enabled {
    [self setBool:enabled forKey:@"module.backgroundKeepAlive"];
}
+ (void)setBackgroundKeepAliveMinutes:(CGFloat)minutes {
    [self setDouble:LCNPClamp(round(minutes), 0, 240)
             forKey:@"module.backgroundKeepAliveMinutes"];
}
+ (void)setBackgroundKeepAlivePowerSaveEnabled:(BOOL)enabled {
    [self setBool:enabled forKey:@"module.backgroundKeepAlivePowerSave"];
}
+ (void)setCardSmartTintEnabled:(BOOL)enabled {
    [self setBool:enabled forKey:@"appearance.cardSmartTint"];
}
+ (CGFloat)wallpaperOpacity {
    return [self doubleForKey:@"wallpaper.opacity"
                 defaultValue:1.0 min:0.2 max:1.0];
}
+ (void)setWallpaperOpacity:(CGFloat)opacity {
    [self setDouble:LCNPClamp(opacity, 0.2, 1.0)
             forKey:@"wallpaper.opacity"];
}
// 布局模式内存缓存：选完立即以缓存为准重建桌面，不等 defaults
// 跨 suite 同步（宿主 appGroup 与 standard 可能读到旧值，表现为选了无效）。
static NSInteger LCNPDesktopLayoutModeCache = -1;
// 未选过布局时的默认：极简图标桌面。只在两个 defaults 都没有有效存值时使用，
// 不写回存值，避免把默认误记成用户已选择；已有选择始终优先、不覆盖。
static const LCNPDesktopLayoutMode LCNPDefaultDesktopLayoutMode =
    LCNPDesktopLayoutModeNative;
// 已删的二次元游戏卡片(2)/横向游戏封面(3)/大型海报展示(4)/横幅磁贴(5)/
// 聚合文件夹(6)/精选混合桌面(7)/原版列表(8)旧存值统一迁移到 iOS 桌面网格。
static BOOL LCNPDesktopLayoutModeIsValid(NSInteger mode) {
    return mode == LCNPDesktopLayoutModeNative ||
           mode == LCNPDesktopLayoutModeSanHeYiGrid;
}
static BOOL LCNPDesktopLayoutModeIsDeleted(NSInteger mode) {
    return mode >= 2 && mode <= 8;
}
static LCNPDesktopLayoutMode LCNPDesktopLayoutModeNormalized(NSInteger mode) {
    if (LCNPDesktopLayoutModeIsDeleted(mode)) {
        return LCNPDesktopLayoutModeSanHeYiGrid;
    }
    return LCNPDesktopLayoutModeIsValid(mode)
        ? (LCNPDesktopLayoutMode)mode : LCNPDefaultDesktopLayoutMode;
}
+ (LCNPDesktopLayoutMode)desktopLayoutMode {
    if (LCNPDesktopLayoutModeCache >= 0) {
        LCNPDesktopLayoutMode cached =
            LCNPDesktopLayoutModeNormalized(LCNPDesktopLayoutModeCache);
        if (cached != (LCNPDesktopLayoutMode)LCNPDesktopLayoutModeCache) {
            [self setDesktopLayoutMode:cached];
        }
        return cached;
    }
    @try {
        NSString *key = [LCNPDefaultsPrefix
            stringByAppendingString:@"desktop.layoutMode"];
        for (NSUserDefaults *defaults in
             @[[LCNPEnv pluginDefaults],
               [NSUserDefaults standardUserDefaults]]) {
            id value = [defaults objectForKey:key];
            if ([value isKindOfClass:[NSNumber class]]) {
                NSInteger mode = [value integerValue];
                if (LCNPDesktopLayoutModeIsValid(mode) ||
                    LCNPDesktopLayoutModeIsDeleted(mode)) {
                    LCNPDesktopLayoutMode normalized =
                        LCNPDesktopLayoutModeNormalized(mode);
                    if (normalized != (LCNPDesktopLayoutMode)mode) {
                        // 双写回迁移后的值，下次启动不再读到已删布局。
                        [self setDesktopLayoutMode:normalized];
                    } else {
                        LCNPDesktopLayoutModeCache = normalized;
                    }
                    return normalized;
                }
            }
        }
    } @catch (NSException *exception) {}
    // 两个 defaults 都没有有效存值 = 未选过：默认极简图标桌面，只缓存不落盘。
    LCNPDesktopLayoutModeCache = LCNPDefaultDesktopLayoutMode;
    return LCNPDefaultDesktopLayoutMode;
}
+ (void)setDesktopLayoutMode:(LCNPDesktopLayoutMode)mode {
    LCNPDesktopLayoutMode valid = LCNPDesktopLayoutModeNormalized(mode);
    LCNPDesktopLayoutModeCache = valid;
    @try {
        NSString *key = [LCNPDefaultsPrefix
            stringByAppendingString:@"desktop.layoutMode"];
        // 双写：appGroup 与 standard 都存，任一读路径都拿到新值。
        for (NSUserDefaults *defaults in
             @[[LCNPEnv pluginDefaults],
               [NSUserDefaults standardUserDefaults]]) {
            [defaults setInteger:valid forKey:key];
            [defaults synchronize];
        }
    } @catch (NSException *exception) {}
}
static NSInteger LCNPDesktopLayoutDensityCache = -1;
// 紧凑档已删：旧存值 2（紧凑）/3（超紧凑）统一迁移到标准；
// 其余无效值回落默认舒适。只剩 0 标准 / 1 舒适两档。
static NSInteger LCNPDesktopLayoutDensityNormalized(NSInteger density) {
    if (density == 2 || density == 3) return 0;
    return (density == 0 || density == 1) ? density : 1;
}
+ (NSInteger)desktopLayoutDensity {
    if (LCNPDesktopLayoutDensityCache >= 0) {
        NSInteger cached =
            LCNPDesktopLayoutDensityNormalized(LCNPDesktopLayoutDensityCache);
        if (cached != LCNPDesktopLayoutDensityCache) {
            [self setDesktopLayoutDensity:cached];
        }
        return cached;
    }
    @try {
        NSString *key = [LCNPDefaultsPrefix
            stringByAppendingString:@"desktop.layoutDensity"];
        for (NSUserDefaults *defaults in
             @[[LCNPEnv pluginDefaults],
               [NSUserDefaults standardUserDefaults]]) {
            id value = [defaults objectForKey:key];
            if ([value isKindOfClass:[NSNumber class]]) {
                NSInteger density = [value integerValue];
                if (density >= 0 && density <= 3) {
                    NSInteger normalized =
                        LCNPDesktopLayoutDensityNormalized(density);
                    if (normalized != density) {
                        // 双写回迁移后的值，下次启动不再读到已删密度。
                        [self setDesktopLayoutDensity:normalized];
                    } else {
                        LCNPDesktopLayoutDensityCache = normalized;
                    }
                    return normalized;
                }
            }
        }
    } @catch (NSException *exception) {}
    // 两个 defaults 都没有有效存值 = 未选过：默认舒适，只缓存不落盘，
    // 避免把未选误记成已选；已保存的选择在上面优先返回，不覆盖。
    LCNPDesktopLayoutDensityCache = 1;
    return 1;
}
+ (void)setDesktopLayoutDensity:(NSInteger)density {
    NSInteger valid = LCNPDesktopLayoutDensityNormalized(density);
    LCNPDesktopLayoutDensityCache = valid;
    @try {
        NSString *key = [LCNPDefaultsPrefix
            stringByAppendingString:@"desktop.layoutDensity"];
        for (NSUserDefaults *defaults in
             @[[LCNPEnv pluginDefaults],
               [NSUserDefaults standardUserDefaults]]) {
            [defaults setInteger:valid forKey:key];
            [defaults synchronize];
        }
    } @catch (NSException *exception) {}
}
+ (NSString *)nameForDesktopLayoutDensity:(NSInteger)density {
    switch (LCNPDesktopLayoutDensityNormalized(density)) {
        case 1: return @"舒适";
        default: return @"标准";
    }
}
+ (CGFloat)desktopLayoutDensityFactor {
    switch ([self desktopLayoutDensity]) {
        case 1: return 1.12;
        default: return 1.0;
    }
}
+ (NSString *)nameForDesktopLayoutMode:(LCNPDesktopLayoutMode)mode {
    switch (LCNPDesktopLayoutModeNormalized(mode)) {
        case LCNPDesktopLayoutModeSanHeYiGrid: return @"iOS 桌面网格";
        case LCNPDesktopLayoutModeNative:
        default: return @"极简图标桌面";
    }
}

#pragma mark 内置风景主题

static UIColor *LCNPThemeColor(CGFloat r, CGFloat g, CGFloat b) {
    return [UIColor colorWithRed:r / 255.0 green:g / 255.0
                            blue:b / 255.0 alpha:1.0];
}

+ (NSArray<NSDictionary *> *)allWallpaperThemes {
    // 主题池 72 套（程序绘制）：24 种风格场景各 3 套配色/名字。
    static NSArray<NSDictionary *> *themes = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        themes = @[
            @{@"id": @"sunsetSea", @"scene": @"sunsetSea", @"name": @"日落海边", @"colors": @[
                LCNPThemeColor(72, 42, 118), LCNPThemeColor(214, 84, 96),
                LCNPThemeColor(252, 170, 92)]},
            @{@"id": @"starrySnowMountain", @"scene": @"starrySnowMountain", @"name": @"星空雪山", @"colors": @[
                LCNPThemeColor(6, 12, 44), LCNPThemeColor(22, 44, 96),
                LCNPThemeColor(72, 110, 168)]},
            @{@"id": @"forestDawn", @"scene": @"forestDawn", @"name": @"森林晨光", @"colors": @[
                LCNPThemeColor(16, 66, 84), LCNPThemeColor(52, 138, 122),
                LCNPThemeColor(196, 226, 168)]},
            @{@"id": @"auroraLake", @"scene": @"auroraLake", @"name": @"极光湖面", @"colors": @[
                LCNPThemeColor(4, 14, 38), LCNPThemeColor(10, 42, 78),
                LCNPThemeColor(18, 92, 96)]},
            @{@"id": @"beachDay", @"scene": @"beachDay", @"name": @"晴空海滩", @"colors": @[
                LCNPThemeColor(52, 140, 232), LCNPThemeColor(120, 200, 244),
                LCNPThemeColor(214, 242, 250)]},
            @{@"id": @"sakuraBloom", @"scene": @"sakuraBloom", @"name": @"樱花春日", @"colors": @[
                LCNPThemeColor(126, 168, 232), LCNPThemeColor(246, 184, 210),
                LCNPThemeColor(255, 232, 238)]},
            @{@"id": @"tropicalIsland", @"scene": @"tropicalIsland", @"name": @"热带海岛", @"colors": @[
                LCNPThemeColor(36, 150, 214), LCNPThemeColor(80, 214, 220),
                LCNPThemeColor(255, 238, 190)]},
            @{@"id": @"mapleAutumn", @"scene": @"mapleAutumn", @"name": @"红枫秋日", @"colors": @[
                LCNPThemeColor(92, 54, 112), LCNPThemeColor(226, 104, 62),
                LCNPThemeColor(252, 190, 104)]},
            @{@"id": @"minimalGradient", @"scene": @"minimalGradient", @"name": @"极简渐变", @"colors": @[
                LCNPThemeColor(32, 48, 110), LCNPThemeColor(86, 96, 205),
                LCNPThemeColor(46, 178, 190)]},
            @{@"id": @"sunsetSea2", @"scene": @"sunsetSea", @"name": @"晚霞海岸", @"colors": @[
                LCNPThemeColor(88, 36, 104), LCNPThemeColor(238, 104, 92),
                LCNPThemeColor(255, 196, 110)]},
            @{@"id": @"sunsetSea3", @"scene": @"sunsetSea", @"name": @"暮色海湾", @"colors": @[
                LCNPThemeColor(44, 34, 92), LCNPThemeColor(168, 72, 116),
                LCNPThemeColor(244, 150, 96)]},
            @{@"id": @"starrySnowMountain2", @"scene": @"starrySnowMountain", @"name": @"月夜雪峰", @"colors": @[
                LCNPThemeColor(10, 18, 58), LCNPThemeColor(34, 62, 120),
                LCNPThemeColor(96, 140, 196)]},
            @{@"id": @"starrySnowMountain3", @"scene": @"starrySnowMountain", @"name": @"银河群山", @"colors": @[
                LCNPThemeColor(16, 10, 52), LCNPThemeColor(52, 44, 112),
                LCNPThemeColor(110, 118, 190)]},
            @{@"id": @"forestDawn2", @"scene": @"forestDawn", @"name": @"林间薄雾", @"colors": @[
                LCNPThemeColor(28, 82, 88), LCNPThemeColor(86, 160, 140),
                LCNPThemeColor(220, 238, 190)]},
            @{@"id": @"forestDawn3", @"scene": @"forestDawn", @"name": @"青翠山林", @"colors": @[
                LCNPThemeColor(10, 54, 62), LCNPThemeColor(34, 120, 96),
                LCNPThemeColor(150, 214, 150)]},
            @{@"id": @"auroraLake2", @"scene": @"auroraLake", @"name": @"极光夜幕", @"colors": @[
                LCNPThemeColor(6, 20, 52), LCNPThemeColor(18, 62, 102),
                LCNPThemeColor(28, 120, 118)]},
            @{@"id": @"auroraLake3", @"scene": @"auroraLake", @"name": @"湖畔星光", @"colors": @[
                LCNPThemeColor(12, 16, 48), LCNPThemeColor(34, 52, 104),
                LCNPThemeColor(52, 110, 140)]},
            @{@"id": @"beachDay2", @"scene": @"beachDay", @"name": @"碧海蓝天", @"colors": @[
                LCNPThemeColor(36, 122, 220), LCNPThemeColor(92, 188, 242),
                LCNPThemeColor(196, 238, 252)]},
            @{@"id": @"beachDay3", @"scene": @"beachDay", @"name": @"夏日海岸", @"colors": @[
                LCNPThemeColor(64, 158, 236), LCNPThemeColor(140, 214, 246),
                LCNPThemeColor(236, 248, 238)]},
            @{@"id": @"sakuraBloom2", @"scene": @"sakuraBloom", @"name": @"粉樱漫天", @"colors": @[
                LCNPThemeColor(150, 170, 238), LCNPThemeColor(252, 196, 220),
                LCNPThemeColor(255, 240, 244)]},
            @{@"id": @"sakuraBloom3", @"scene": @"sakuraBloom", @"name": @"春日花海", @"colors": @[
                LCNPThemeColor(104, 156, 226), LCNPThemeColor(232, 168, 206),
                LCNPThemeColor(255, 226, 214)]},
            @{@"id": @"tropicalIsland2", @"scene": @"tropicalIsland", @"name": @"椰影海岛", @"colors": @[
                LCNPThemeColor(24, 138, 204), LCNPThemeColor(64, 202, 212),
                LCNPThemeColor(255, 244, 200)]},
            @{@"id": @"tropicalIsland3", @"scene": @"tropicalIsland", @"name": @"碧海环礁", @"colors": @[
                LCNPThemeColor(18, 120, 196), LCNPThemeColor(72, 222, 226),
                LCNPThemeColor(224, 250, 220)]},
            @{@"id": @"mapleAutumn2", @"scene": @"mapleAutumn", @"name": @"枫林晚照", @"colors": @[
                LCNPThemeColor(104, 44, 96), LCNPThemeColor(242, 118, 58),
                LCNPThemeColor(255, 206, 116)]},
            @{@"id": @"mapleAutumn3", @"scene": @"mapleAutumn", @"name": @"秋意山林", @"colors": @[
                LCNPThemeColor(76, 44, 96), LCNPThemeColor(204, 88, 64),
                LCNPThemeColor(246, 176, 96)]},
            @{@"id": @"minimalGradient2", @"scene": @"minimalGradient", @"name": @"雾蓝渐变", @"colors": @[
                LCNPThemeColor(52, 72, 128), LCNPThemeColor(104, 132, 214),
                LCNPThemeColor(96, 196, 210)]},
            @{@"id": @"minimalGradient3", @"scene": @"minimalGradient", @"name": @"青紫流光", @"colors": @[
                LCNPThemeColor(48, 36, 104), LCNPThemeColor(118, 82, 198),
                LCNPThemeColor(64, 196, 188)]},
            @{@"id": @"desertDunes", @"scene": @"desertDunes", @"name": @"大漠落日", @"colors": @[
                LCNPThemeColor(58, 36, 92), LCNPThemeColor(214, 110, 72),
                LCNPThemeColor(252, 196, 120)]},
            @{@"id": @"desertDunes2", @"scene": @"desertDunes", @"name": @"金色沙丘", @"colors": @[
                LCNPThemeColor(84, 54, 110), LCNPThemeColor(238, 140, 80),
                LCNPThemeColor(255, 220, 150)]},
            @{@"id": @"desertDunes3", @"scene": @"desertDunes", @"name": @"大漠星夜", @"colors": @[
                LCNPThemeColor(16, 20, 58), LCNPThemeColor(88, 62, 110),
                LCNPThemeColor(214, 150, 104)]},
            @{@"id": @"cityNight", @"scene": @"cityNight", @"name": @"城市夜色", @"colors": @[
                LCNPThemeColor(10, 16, 52), LCNPThemeColor(34, 48, 104),
                LCNPThemeColor(96, 90, 160)]},
            @{@"id": @"cityNight2", @"scene": @"cityNight", @"name": @"霓虹都市", @"colors": @[
                LCNPThemeColor(24, 10, 58), LCNPThemeColor(76, 36, 120),
                LCNPThemeColor(190, 70, 150)]},
            @{@"id": @"cityNight3", @"scene": @"cityNight", @"name": @"雨夜街灯", @"colors": @[
                LCNPThemeColor(14, 28, 58), LCNPThemeColor(44, 74, 112),
                LCNPThemeColor(120, 150, 170)]},
            @{@"id": @"galaxyNebula", @"scene": @"galaxyNebula", @"name": @"星云幻境", @"colors": @[
                LCNPThemeColor(18, 8, 54), LCNPThemeColor(72, 36, 128),
                LCNPThemeColor(168, 80, 190)]},
            @{@"id": @"galaxyNebula2", @"scene": @"galaxyNebula", @"name": @"银河之心", @"colors": @[
                LCNPThemeColor(10, 12, 48), LCNPThemeColor(48, 52, 130),
                LCNPThemeColor(110, 140, 220)]},
            @{@"id": @"galaxyNebula3", @"scene": @"galaxyNebula", @"name": @"紫雾星河", @"colors": @[
                LCNPThemeColor(30, 12, 66), LCNPThemeColor(96, 48, 150),
                LCNPThemeColor(210, 120, 200)]},
            @{@"id": @"bambooMist", @"scene": @"bambooMist", @"name": @"竹林听雨", @"colors": @[
                LCNPThemeColor(24, 66, 66), LCNPThemeColor(74, 140, 118),
                LCNPThemeColor(196, 226, 196)]},
            @{@"id": @"bambooMist2", @"scene": @"bambooMist", @"name": @"幽篁深处", @"colors": @[
                LCNPThemeColor(12, 48, 52), LCNPThemeColor(44, 110, 96),
                LCNPThemeColor(150, 204, 168)]},
            @{@"id": @"bambooMist3", @"scene": @"bambooMist", @"name": @"晨雾竹海", @"colors": @[
                LCNPThemeColor(52, 96, 92), LCNPThemeColor(120, 176, 150),
                LCNPThemeColor(232, 244, 214)]},
            @{@"id": @"lavenderField", @"scene": @"lavenderField", @"name": @"薰衣草田", @"colors": @[
                LCNPThemeColor(92, 96, 190), LCNPThemeColor(168, 140, 230),
                LCNPThemeColor(248, 214, 238)]},
            @{@"id": @"lavenderField2", @"scene": @"lavenderField", @"name": @"紫色花海", @"colors": @[
                LCNPThemeColor(76, 72, 170), LCNPThemeColor(146, 116, 224),
                LCNPThemeColor(240, 200, 240)]},
            @{@"id": @"lavenderField3", @"scene": @"lavenderField", @"name": @"暮光花田", @"colors": @[
                LCNPThemeColor(64, 52, 140), LCNPThemeColor(150, 96, 196),
                LCNPThemeColor(252, 190, 190)]},
            @{@"id": @"snowForest", @"scene": @"snowForest", @"name": @"雪原松林", @"colors": @[
                LCNPThemeColor(92, 132, 196), LCNPThemeColor(168, 202, 236),
                LCNPThemeColor(240, 248, 255)]},
            @{@"id": @"snowForest2", @"scene": @"snowForest", @"name": @"冬日暖阳", @"colors": @[
                LCNPThemeColor(120, 160, 220), LCNPThemeColor(196, 222, 246),
                LCNPThemeColor(255, 244, 220)]},
            @{@"id": @"snowForest3", @"scene": @"snowForest", @"name": @"月下雪原", @"colors": @[
                LCNPThemeColor(28, 44, 96), LCNPThemeColor(76, 110, 170),
                LCNPThemeColor(210, 230, 250)]},
            @{@"id": @"volcanoDusk", @"scene": @"volcanoDusk", @"name": @"火山暮色", @"colors": @[
                LCNPThemeColor(44, 24, 66), LCNPThemeColor(150, 54, 66),
                LCNPThemeColor(250, 150, 80)]},
            @{@"id": @"volcanoDusk2", @"scene": @"volcanoDusk", @"name": @"熔岩之心", @"colors": @[
                LCNPThemeColor(30, 16, 48), LCNPThemeColor(120, 36, 56),
                LCNPThemeColor(255, 120, 60)]},
            @{@"id": @"volcanoDusk3", @"scene": @"volcanoDusk", @"name": @"烟霞火山", @"colors": @[
                LCNPThemeColor(66, 38, 86), LCNPThemeColor(190, 86, 86),
                LCNPThemeColor(255, 190, 120)]},
            @{@"id": @"canyonRiver", @"scene": @"canyonRiver", @"name": @"峡谷清流", @"colors": @[
                LCNPThemeColor(70, 110, 190), LCNPThemeColor(220, 150, 110),
                LCNPThemeColor(250, 214, 170)]},
            @{@"id": @"canyonRiver2", @"scene": @"canyonRiver", @"name": @"红岩峡谷", @"colors": @[
                LCNPThemeColor(96, 80, 160), LCNPThemeColor(216, 116, 84),
                LCNPThemeColor(252, 200, 140)]},
            @{@"id": @"canyonRiver3", @"scene": @"canyonRiver", @"name": @"幽谷溪涧", @"colors": @[
                LCNPThemeColor(36, 84, 120), LCNPThemeColor(120, 160, 150),
                LCNPThemeColor(226, 238, 200)]},
            @{@"id": @"moonSea", @"scene": @"moonSea", @"name": @"月映沧海", @"colors": @[
                LCNPThemeColor(8, 18, 56), LCNPThemeColor(28, 58, 116),
                LCNPThemeColor(90, 140, 190)]},
            @{@"id": @"moonSea2", @"scene": @"moonSea", @"name": @"海上明月", @"colors": @[
                LCNPThemeColor(14, 26, 72), LCNPThemeColor(44, 84, 146),
                LCNPThemeColor(140, 190, 220)]},
            @{@"id": @"moonSea3", @"scene": @"moonSea", @"name": @"静夜听潮", @"colors": @[
                LCNPThemeColor(6, 14, 44), LCNPThemeColor(22, 48, 96),
                LCNPThemeColor(70, 120, 168)]},
            @{@"id": @"rainbowValley", @"scene": @"rainbowValley", @"name": @"彩虹山谷", @"colors": @[
                LCNPThemeColor(72, 150, 236), LCNPThemeColor(160, 214, 246),
                LCNPThemeColor(240, 250, 240)]},
            @{@"id": @"rainbowValley2", @"scene": @"rainbowValley", @"name": @"雨后晴空", @"colors": @[
                LCNPThemeColor(86, 164, 240), LCNPThemeColor(180, 226, 250),
                LCNPThemeColor(255, 246, 220)]},
            @{@"id": @"rainbowValley3", @"scene": @"rainbowValley", @"name": @"虹桥飞渡", @"colors": @[
                LCNPThemeColor(64, 128, 220), LCNPThemeColor(150, 200, 244),
                LCNPThemeColor(238, 240, 255)]},
            @{@"id": @"neonGrid", @"scene": @"neonGrid", @"name": @"赛博落日", @"colors": @[
                LCNPThemeColor(24, 8, 58), LCNPThemeColor(120, 30, 120),
                LCNPThemeColor(255, 90, 140)]},
            @{@"id": @"neonGrid2", @"scene": @"neonGrid", @"name": @"霓虹网格", @"colors": @[
                LCNPThemeColor(12, 10, 48), LCNPThemeColor(70, 30, 140),
                LCNPThemeColor(60, 220, 240)]},
            @{@"id": @"neonGrid3", @"scene": @"neonGrid", @"name": @"复古电波", @"colors": @[
                LCNPThemeColor(36, 12, 70), LCNPThemeColor(160, 44, 130),
                LCNPThemeColor(255, 160, 90)]},
            @{@"id": @"abstractGeo", @"scene": @"abstractGeo", @"name": @"几何幻彩", @"colors": @[
                LCNPThemeColor(36, 44, 120), LCNPThemeColor(96, 110, 220),
                LCNPThemeColor(80, 210, 210)]},
            @{@"id": @"abstractGeo2", @"scene": @"abstractGeo", @"name": @"撞色几何", @"colors": @[
                LCNPThemeColor(120, 36, 110), LCNPThemeColor(240, 110, 90),
                LCNPThemeColor(255, 214, 120)]},
            @{@"id": @"abstractGeo3", @"scene": @"abstractGeo", @"name": @"梦境几何", @"colors": @[
                LCNPThemeColor(52, 70, 150), LCNPThemeColor(150, 130, 230),
                LCNPThemeColor(170, 230, 220)]},
            @{@"id": @"oceanWave", @"scene": @"oceanWave", @"name": @"巨浪滔天", @"colors": @[
                LCNPThemeColor(28, 92, 170), LCNPThemeColor(64, 160, 220),
                LCNPThemeColor(220, 244, 252)]},
            @{@"id": @"oceanWave2", @"scene": @"oceanWave", @"name": @"碧波万顷", @"colors": @[
                LCNPThemeColor(20, 110, 180), LCNPThemeColor(72, 190, 226),
                LCNPThemeColor(236, 250, 244)]},
            @{@"id": @"oceanWave3", @"scene": @"oceanWave", @"name": @"浪花朵朵", @"colors": @[
                LCNPThemeColor(44, 124, 200), LCNPThemeColor(110, 204, 238),
                LCNPThemeColor(255, 250, 238)]},
            @{@"id": @"waterfallCliff", @"scene": @"waterfallCliff", @"name": @"飞瀑流泉", @"colors": @[
                LCNPThemeColor(36, 96, 110), LCNPThemeColor(96, 170, 160),
                LCNPThemeColor(226, 246, 232)]},
            @{@"id": @"waterfallCliff2", @"scene": @"waterfallCliff", @"name": @"云崖飞瀑", @"colors": @[
                LCNPThemeColor(52, 110, 140), LCNPThemeColor(130, 196, 190),
                LCNPThemeColor(244, 250, 240)]},
            @{@"id": @"waterfallCliff3", @"scene": @"waterfallCliff", @"name": @"深山瀑布", @"colors": @[
                LCNPThemeColor(20, 70, 84), LCNPThemeColor(64, 140, 130),
                LCNPThemeColor(190, 230, 210)]},
            @{@"id": @"sunflowerField", @"scene": @"sunflowerField", @"name": @"向日葵田", @"colors": @[
                LCNPThemeColor(64, 150, 236), LCNPThemeColor(170, 220, 246),
                LCNPThemeColor(255, 240, 190)]},
            @{@"id": @"sunflowerField2", @"scene": @"sunflowerField", @"name": @"夏日花田", @"colors": @[
                LCNPThemeColor(80, 164, 240), LCNPThemeColor(190, 232, 248),
                LCNPThemeColor(255, 246, 200)]},
            @{@"id": @"sunflowerField3", @"scene": @"sunflowerField", @"name": @"金色原野", @"colors": @[
                LCNPThemeColor(96, 140, 220), LCNPThemeColor(220, 200, 150),
                LCNPThemeColor(255, 236, 170)]},
        ];
    });
    return themes;
}

static NSArray<NSDictionary *> *LCNPWallpaperBatch = nil;
static NSString *LCNPWallpaperBatchDay = nil;

/// 按种子抽 9 套：24 种风格里抽 9 种不同风格，各抽 1 套配色。
+ (NSArray<NSDictionary *> *)wallpaperBatchWithSeed:(uint32_t)seed {
    NSMutableDictionary<NSString *, NSMutableArray *> *byScene =
        [NSMutableDictionary dictionary];
    NSMutableArray<NSString *> *scenes = [NSMutableArray array];
    for (NSDictionary *theme in [self allWallpaperThemes]) {
        NSString *scene = theme[@"scene"] ?: theme[@"id"];
        if (byScene[scene] == nil) {
            byScene[scene] = [NSMutableArray array];
            [scenes addObject:scene];
        }
        [byScene[scene] addObject:theme];
    }
    uint32_t state = seed ?: 1;
    for (NSInteger i = (NSInteger)scenes.count - 1; i > 0; i--) {
        state = state * 1664525u + 1013904223u;
        NSInteger j = (state >> 8) % (uint32_t)(i + 1);
        [scenes exchangeObjectAtIndex:i withObjectAtIndex:j];
    }
    NSMutableArray<NSDictionary *> *batch = [NSMutableArray array];
    // 24 种风格里随机抽 9 种不同风格，每种再抽 1 套配色。
    for (NSString *scene in [scenes subarrayWithRange:
             NSMakeRange(0, MIN((NSUInteger)9, scenes.count))]) {
        NSArray *variants = byScene[scene];
        state = state * 1664525u + 1013904223u;
        [batch addObject:variants[(state >> 8) % variants.count]];
    }
    return [batch copy];
}

/// 今日 9 套：按本地日期种子随机，同一天不变、跨天换一批；
/// 点「换一批」后当天以手动抽的为准（见 refreshWallpaperThemes）。
+ (NSArray<NSDictionary *> *)wallpaperThemes {
    NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
    formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    formatter.dateFormat = @"yyyyMMdd";
    NSString *today = [formatter stringFromDate:[NSDate date]];
    @synchronized ([LCNPSettings class]) {
        if (LCNPWallpaperBatch != nil &&
            [LCNPWallpaperBatchDay isEqualToString:today]) {
            return LCNPWallpaperBatch;
        }
        uint32_t seed = (uint32_t)[today integerValue] * 2654435761u;
        LCNPWallpaperBatch = [self wallpaperBatchWithSeed:seed];
        LCNPWallpaperBatchDay = [today copy];
        return LCNPWallpaperBatch;
    }
}

/// 换一批：真随机重抽 9 套（与当前批不同），当天内保持。
+ (NSArray<NSDictionary *> *)refreshWallpaperThemes {
    NSArray<NSDictionary *> *current = [self wallpaperThemes];
    NSMutableSet<NSString *> *currentIDs = [NSMutableSet set];
    for (NSDictionary *theme in current) [currentIDs addObject:theme[@"id"]];
    NSArray<NSDictionary *> *batch = current;
    for (NSInteger attempt = 0; attempt < 12; attempt++) {
        batch = [self wallpaperBatchWithSeed:arc4random()];
        NSMutableSet<NSString *> *ids = [NSMutableSet set];
        for (NSDictionary *theme in batch) [ids addObject:theme[@"id"]];
        if (![ids isEqualToSet:currentIDs]) break;
    }
    @synchronized ([LCNPSettings class]) {
        LCNPWallpaperBatch = batch;
    }
    return batch;
}

/// 旧八套纯色/渐变主题 id 映射到最接近的风景主题。
static NSString *LCNPMappedWallpaperThemeID(NSString *themeID) {
    static NSDictionary<NSString *, NSString *> *legacy = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        legacy = @{
            @"deepBlue": @"auroraLake",
            @"purpleSunset": @"sunsetSea",
            @"tealGreen": @"forestDawn",
            @"warmOrange": @"mapleAutumn",
            @"desertDunes": @"sakuraBloom",
            @"animeSky": @"tropicalIsland",
            @"cityNight": @"mapleAutumn",
            @"pinkPurple": @"sunsetSea",
            @"aurora": @"auroraLake",
            @"pureBlack": @"starrySnowMountain",
            @"pureWhite": @"beachDay",
            @"nebulaSpace": @"minimalGradient",
        };
    });
    return legacy[themeID] ?: themeID;
}

#pragma mark 风景主题程序绘制

static void LCNPDrawSkyGradient(CGContextRef ctx, CGRect rect,
                                NSArray<UIColor *> *colors) {
    NSMutableArray *cg = [NSMutableArray array];
    for (UIColor *c in colors) [cg addObject:(id)c.CGColor];
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGFloat locations[] = {0.0, 0.55, 1.0};
    CGGradientRef gradient = CGGradientCreateWithColors(
        space, (__bridge CFArrayRef)cg, locations);
    CGContextDrawLinearGradient(ctx, gradient,
        CGPointMake(CGRectGetMidX(rect), CGRectGetMinY(rect)),
        CGPointMake(CGRectGetMidX(rect), CGRectGetMaxY(rect)), 0);
    CGGradientRelease(gradient);
    CGColorSpaceRelease(space);
}

static void LCNPDrawGlow(CGContextRef ctx, CGPoint center, CGFloat radius,
                         UIColor *color) {
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    NSArray *cg = @[(id)[color colorWithAlphaComponent:0.85].CGColor,
                    (id)[color colorWithAlphaComponent:0.0].CGColor];
    CGFloat locations[] = {0.0, 1.0};
    CGGradientRef gradient = CGGradientCreateWithColors(
        space, (__bridge CFArrayRef)cg, locations);
    CGContextDrawRadialGradient(ctx, gradient, center, 0, center, radius, 0);
    CGGradientRelease(gradient);
    CGColorSpaceRelease(space);
}

static void LCNPDrawDisc(CGContextRef ctx, CGPoint center, CGFloat radius,
                         UIColor *color) {
    CGContextSetFillColorWithColor(ctx, color.CGColor);
    CGContextFillEllipseInRect(ctx, CGRectMake(center.x - radius,
        center.y - radius, radius * 2, radius * 2));
}

/// 确定性星点（同主题每次绘制一致）。
static void LCNPDrawStars(CGContextRef ctx, CGFloat w, CGFloat h,
                          NSInteger count, uint32_t seed, CGFloat maxY) {
    uint32_t state = seed;
    for (NSInteger i = 0; i < count; i++) {
        state = state * 1664525u + 1013904223u;
        CGFloat x = (state >> 8) % 1000 / 1000.0 * w;
        state = state * 1664525u + 1013904223u;
        CGFloat y = (state >> 8) % 1000 / 1000.0 * h * maxY;
        state = state * 1664525u + 1013904223u;
        CGFloat r = 0.6 + (state >> 8) % 100 / 100.0 * 1.3;
        CGFloat alpha = 0.35 + (state >> 16) % 100 / 100.0 * 0.65;
        LCNPDrawDisc(ctx, CGPointMake(x, y), r,
            [UIColor colorWithWhite:1.0 alpha:alpha]);
    }
}

/// 山脊剪影：分数坐标点列平滑连线，填到画布底。
static void LCNPDrawRidge(CGContextRef ctx, CGFloat w, CGFloat h,
                          const CGFloat *points, NSInteger count,
                          UIColor *color) {
    UIBezierPath *path = [UIBezierPath bezierPath];
    [path moveToPoint:CGPointMake(0, h)];
    [path addLineToPoint:CGPointMake(points[0] * w, points[1] * h)];
    for (NSInteger i = 1; i < count; i++) {
        CGPoint prev = CGPointMake(points[(i - 1) * 2] * w,
                                   points[(i - 1) * 2 + 1] * h);
        CGPoint cur = CGPointMake(points[i * 2] * w, points[i * 2 + 1] * h);
        CGPoint mid = CGPointMake((prev.x + cur.x) / 2, (prev.y + cur.y) / 2);
        [path addQuadCurveToPoint:mid controlPoint:prev];
        if (i == count - 1) [path addLineToPoint:cur];
    }
    [path addLineToPoint:CGPointMake(w, h)];
    [path closePath];
    CGContextSetFillColorWithColor(ctx, color.CGColor);
    [path fill];
}

/// 一排松树剪影（三角叠层+树干），沿基线分数高度排布。
static void LCNPDrawPines(CGContextRef ctx, CGFloat w, CGFloat h,
                          CGFloat baseY, CGFloat treeH, NSInteger count,
                          uint32_t seed, UIColor *color) {
    uint32_t state = seed;
    CGContextSetFillColorWithColor(ctx, color.CGColor);
    for (NSInteger i = 0; i < count; i++) {
        state = state * 1664525u + 1013904223u;
        CGFloat x = (i + 0.15 + (state >> 8) % 70 / 100.0) / count * w;
        state = state * 1664525u + 1013904223u;
        CGFloat th = treeH * h * (0.7 + (state >> 8) % 60 / 100.0);
        CGFloat tw = th * 0.42;
        CGFloat y = baseY * h;
        for (NSInteger tier = 0; tier < 3; tier++) {
            CGFloat ty = y - th * (0.25 + tier * 0.28);
            CGFloat half = tw / 2 * (1.0 - tier * 0.24);
            UIBezierPath *tri = [UIBezierPath bezierPath];
            [tri moveToPoint:CGPointMake(x, ty - th * 0.34)];
            [tri addLineToPoint:CGPointMake(x - half, ty)];
            [tri addLineToPoint:CGPointMake(x + half, ty)];
            [tri closePath];
            [tri fill];
        }
        CGContextFillRect(ctx, CGRectMake(x - th * 0.03, y - th * 0.28,
                                          th * 0.06, th * 0.28));
    }
}

static void LCNPDrawCloud(CGContextRef ctx, CGPoint center, CGFloat scale,
                          UIColor *color) {
    CGContextSetFillColorWithColor(ctx, color.CGColor);
    const CGFloat blobs[][3] = {{0, 0, 1.0}, {-0.9, 0.18, 0.68},
                                {0.9, 0.16, 0.72}, {0.35, -0.28, 0.62}};
    for (NSInteger i = 0; i < 4; i++) {
        CGFloat r = scale * blobs[i][2];
        CGContextFillEllipseInRect(ctx, CGRectMake(
            center.x + blobs[i][0] * scale - r,
            center.y + blobs[i][1] * scale - r * 0.55, r * 2, r * 1.1));
    }
}

/// 水面反光横纹（太阳/极光倒影）。
static void LCNPDrawReflection(CGContextRef ctx, CGFloat w, CGFloat h,
                               CGFloat centerX, CGFloat topY,
                               UIColor *color, uint32_t seed) {
    uint32_t state = seed;
    for (NSInteger i = 0; i < 26; i++) {
        CGFloat t = i / 26.0;
        CGFloat y = topY * h + t * (1.0 - topY) * h * 0.92;
        state = state * 1664525u + 1013904223u;
        CGFloat jitter = ((state >> 8) % 100 / 100.0 - 0.5) * w * 0.10;
        CGFloat len = w * (0.05 + t * 0.20) *
            (0.6 + (state >> 16) % 70 / 100.0);
        CGContextSetFillColorWithColor(ctx,
            [color colorWithAlphaComponent:0.34 * (1.0 - t * 0.65)].CGColor);
        CGFloat thickness = MAX(1.2, h * 0.004);
        UIBezierPath *streak = [UIBezierPath
            bezierPathWithRoundedRect:CGRectMake(
                centerX * w + jitter - len / 2, y, len, thickness)
                         cornerRadius:thickness / 2];
        [streak fill];
    }
}

/// 动漫风飞鸟：两道小弧。
static void LCNPDrawBirds(CGContextRef ctx, CGFloat w, CGFloat h,
                          UIColor *color) {
    const CGFloat birds[][3] = {{0.24, 0.24, 1.0}, {0.36, 0.19, 0.75},
                                {0.62, 0.30, 0.85}, {0.72, 0.24, 0.6}};
    CGContextSetStrokeColorWithColor(ctx, color.CGColor);
    CGContextSetLineCap(ctx, kCGLineCapRound);
    for (NSInteger i = 0; i < 4; i++) {
        CGFloat cx = birds[i][0] * w, cy = birds[i][1] * h;
        CGFloat s = w * 0.035 * birds[i][2];
        CGContextSetLineWidth(ctx, MAX(1.4, w * 0.005 * birds[i][2]));
        UIBezierPath *bird = [UIBezierPath bezierPath];
        [bird moveToPoint:CGPointMake(cx - s, cy)];
        [bird addQuadCurveToPoint:CGPointMake(cx, cy - s * 0.35)
                     controlPoint:CGPointMake(cx - s * 0.5, cy - s * 0.55)];
        [bird addQuadCurveToPoint:CGPointMake(cx + s, cy)
                     controlPoint:CGPointMake(cx + s * 0.5, cy - s * 0.55)];
        [bird stroke];
    }
}

static void LCNPDrawScenery(CGContextRef ctx, NSString *themeID,
                            NSArray<UIColor *> *sky, CGSize size) {
    CGFloat w = size.width, h = size.height;
    CGRect rect = CGRectMake(0, 0, w, h);
    LCNPDrawSkyGradient(ctx, rect, sky);
    if ([themeID isEqualToString:@"sunsetSea"]) {
        LCNPDrawGlow(ctx, CGPointMake(w * 0.5, h * 0.62), w * 0.55,
                     LCNPThemeColor(255, 170, 90));
        LCNPDrawDisc(ctx, CGPointMake(w * 0.5, h * 0.62), w * 0.11,
                     LCNPThemeColor(255, 224, 160));
        // 海面
        CGContextSetFillColorWithColor(ctx,
            [LCNPThemeColor(70, 52, 118) colorWithAlphaComponent:0.88].CGColor);
        CGContextFillRect(ctx, CGRectMake(0, h * 0.66, w, h * 0.34));
        LCNPDrawReflection(ctx, w, h, 0.5, 0.68,
                           LCNPThemeColor(255, 180, 100), 71);
        const CGFloat headland[] = {0, 0.60, 0.16, 0.63, 0.30, 0.68, 0.38, 0.72};
        LCNPDrawRidge(ctx, w, h, headland, 4, LCNPThemeColor(38, 28, 70));
        const CGFloat shore[] = {0.72, 0.94, 0.86, 0.90, 1.0, 0.88};
        LCNPDrawRidge(ctx, w, h, shore, 3, LCNPThemeColor(26, 20, 54));
    } else if ([themeID isEqualToString:@"starrySnowMountain"]) {
        LCNPDrawStars(ctx, w, h, 150, 12345, 0.62);
        LCNPDrawGlow(ctx, CGPointMake(w * 0.78, h * 0.16), w * 0.30,
                     LCNPThemeColor(200, 220, 255));
        LCNPDrawDisc(ctx, CGPointMake(w * 0.78, h * 0.16), w * 0.055,
                     LCNPThemeColor(238, 244, 255));
        const CGFloat far[] = {0, 0.58, 0.20, 0.40, 0.38, 0.55, 0.55, 0.36,
                               0.74, 0.52, 0.90, 0.42, 1.0, 0.54};
        LCNPDrawRidge(ctx, w, h, far, 7, LCNPThemeColor(52, 78, 128));
        // 雪顶
        const CGFloat peaks[][2] = {{0.20, 0.40}, {0.55, 0.36}, {0.90, 0.42}};
        for (NSInteger i = 0; i < 3; i++) {
            CGFloat px = peaks[i][0] * w, py = peaks[i][1] * h;
            UIBezierPath *cap = [UIBezierPath bezierPath];
            [cap moveToPoint:CGPointMake(px, py)];
            [cap addLineToPoint:CGPointMake(px - w * 0.055, py + h * 0.055)];
            [cap addLineToPoint:CGPointMake(px - w * 0.018, py + h * 0.038)];
            [cap addLineToPoint:CGPointMake(px + w * 0.012, py + h * 0.058)];
            [cap addLineToPoint:CGPointMake(px + w * 0.055, py + h * 0.052)];
            [cap closePath];
            CGContextSetFillColorWithColor(ctx,
                [UIColor colorWithWhite:0.96 alpha:0.95].CGColor);
            [cap fill];
        }
        const CGFloat near[] = {0, 0.80, 0.24, 0.66, 0.46, 0.78, 0.68, 0.64,
                                0.86, 0.76, 1.0, 0.70};
        LCNPDrawRidge(ctx, w, h, near, 6, LCNPThemeColor(14, 26, 58));
        LCNPDrawPines(ctx, w, h, 0.99, 0.10, 14, 999,
                      LCNPThemeColor(6, 14, 34));
    } else if ([themeID isEqualToString:@"forestDawn"]) {
        LCNPDrawGlow(ctx, CGPointMake(w * 0.30, h * 0.40), w * 0.55,
                     LCNPThemeColor(255, 226, 150));
        LCNPDrawDisc(ctx, CGPointMake(w * 0.30, h * 0.40), w * 0.07,
                     LCNPThemeColor(255, 244, 200));
        const CGFloat far[] = {0, 0.56, 0.28, 0.47, 0.55, 0.55, 0.80, 0.46,
                               1.0, 0.54};
        LCNPDrawRidge(ctx, w, h, far, 5,
            [LCNPThemeColor(44, 110, 104) colorWithAlphaComponent:0.75]);
        // 晨雾带
        CGContextSetFillColorWithColor(ctx,
            [UIColor colorWithWhite:1.0 alpha:0.20].CGColor);
        CGContextFillRect(ctx, CGRectMake(0, h * 0.56, w, h * 0.07));
        const CGFloat mid[] = {0, 0.70, 0.30, 0.60, 0.58, 0.69, 0.84, 0.60,
                               1.0, 0.67};
        LCNPDrawRidge(ctx, w, h, mid, 5, LCNPThemeColor(24, 78, 72));
        CGContextSetFillColorWithColor(ctx,
            [UIColor colorWithWhite:1.0 alpha:0.13].CGColor);
        CGContextFillRect(ctx, CGRectMake(0, h * 0.70, w, h * 0.06));
        const CGFloat near[] = {0, 0.88, 0.34, 0.78, 0.66, 0.87, 1.0, 0.80};
        LCNPDrawRidge(ctx, w, h, near, 4, LCNPThemeColor(10, 44, 44));
        LCNPDrawPines(ctx, w, h, 0.86, 0.13, 11, 4242,
                      LCNPThemeColor(8, 38, 38));
        LCNPDrawPines(ctx, w, h, 1.0, 0.16, 9, 777,
                      LCNPThemeColor(5, 28, 30));
    } else if ([themeID isEqualToString:@"auroraLake"]) {
        LCNPDrawStars(ctx, w, h, 170, 54321, 0.58);
        // 极光光带：三层半透明波浪带
        const CGFloat bands[][4] = {
            {0.16, 0.30, 0.10, 0.42}, {0.24, 0.38, 0.16, 0.34},
            {0.32, 0.46, 0.24, 0.26}};
        NSArray<UIColor *> *bandColors = @[
            LCNPThemeColor(70, 255, 180), LCNPThemeColor(60, 220, 220),
            LCNPThemeColor(150, 110, 255)];
        for (NSInteger i = 0; i < 3; i++) {
            UIBezierPath *band = [UIBezierPath bezierPath];
            [band moveToPoint:CGPointMake(-w * 0.05, h * bands[i][0])];
            [band addCurveToPoint:CGPointMake(w * 1.05, h * bands[i][1])
                    controlPoint1:CGPointMake(w * 0.32, h * bands[i][2])
                    controlPoint2:CGPointMake(w * 0.68, h * bands[i][3])];
            [band addLineToPoint:CGPointMake(w * 1.05, h * (bands[i][1] + 0.13))];
            [band addCurveToPoint:CGPointMake(-w * 0.05, h * (bands[i][0] + 0.13))
                    controlPoint1:CGPointMake(w * 0.68, h * (bands[i][3] + 0.13))
                    controlPoint2:CGPointMake(w * 0.32, h * (bands[i][2] + 0.13))];
            [band closePath];
            CGContextSetFillColorWithColor(ctx,
                [bandColors[i] colorWithAlphaComponent:0.20].CGColor);
            [band fill];
        }
        const CGFloat hills[] = {0, 0.62, 0.26, 0.54, 0.52, 0.61, 0.78, 0.53,
                                 1.0, 0.60};
        LCNPDrawRidge(ctx, w, h, hills, 5, LCNPThemeColor(10, 30, 54));
        // 湖面 + 极光倒影
        CGContextSetFillColorWithColor(ctx,
            [LCNPThemeColor(8, 34, 66) colorWithAlphaComponent:0.92].CGColor);
        CGContextFillRect(ctx, CGRectMake(0, h * 0.74, w, h * 0.26));
        LCNPDrawReflection(ctx, w, h, 0.5, 0.76,
                           LCNPThemeColor(80, 240, 190), 314);
        LCNPDrawPines(ctx, w, h, 0.76, 0.09, 13, 2024,
                      LCNPThemeColor(5, 20, 40));
    } else if ([themeID isEqualToString:@"beachDay"]) {
        LCNPDrawGlow(ctx, CGPointMake(w * 0.80, h * 0.15), w * 0.42,
                     LCNPThemeColor(255, 240, 180));
        LCNPDrawDisc(ctx, CGPointMake(w * 0.80, h * 0.15), w * 0.065,
                     LCNPThemeColor(255, 250, 214));
        LCNPDrawCloud(ctx, CGPointMake(w * 0.26, h * 0.16), w * 0.11,
                      [UIColor colorWithWhite:1.0 alpha:0.92]);
        LCNPDrawCloud(ctx, CGPointMake(w * 0.58, h * 0.30), w * 0.08,
                      [UIColor colorWithWhite:1.0 alpha:0.80]);
        LCNPDrawCloud(ctx, CGPointMake(w * 0.14, h * 0.38), w * 0.07,
                      [UIColor colorWithWhite:1.0 alpha:0.70]);
        // 海
        CGContextSetFillColorWithColor(ctx, LCNPThemeColor(24, 168, 196).CGColor);
        CGContextFillRect(ctx, CGRectMake(0, h * 0.56, w, h * 0.30));
        LCNPDrawReflection(ctx, w, h, 0.80, 0.58,
                           [UIColor whiteColor], 88);
        // 沙滩弧线 + 浪花边
        const CGFloat sand[] = {0, 0.90, 0.34, 0.82, 0.68, 0.86, 1.0, 0.80};
        LCNPDrawRidge(ctx, w, h, sand, 4, LCNPThemeColor(248, 226, 170));
        const CGFloat foam[] = {0, 0.885, 0.34, 0.805, 0.68, 0.845, 1.0, 0.785};
        LCNPDrawRidge(ctx, w, h, foam, 4,
            [UIColor colorWithWhite:1.0 alpha:0.55]);
        const CGFloat sandTop[] = {0, 0.905, 0.34, 0.825, 0.68, 0.865, 1.0, 0.805};
        LCNPDrawRidge(ctx, w, h, sandTop, 4, LCNPThemeColor(250, 232, 182));
    } else if ([themeID isEqualToString:@"sakuraBloom"]) {
        LCNPDrawGlow(ctx, CGPointMake(w * 0.78, h * 0.16), w * 0.42,
                     LCNPThemeColor(255, 226, 190));
        LCNPDrawDisc(ctx, CGPointMake(w * 0.78, h * 0.16), w * 0.058,
                     LCNPThemeColor(255, 248, 220));
        LCNPDrawCloud(ctx, CGPointMake(w * 0.24, h * 0.18), w * 0.10,
                      [UIColor colorWithWhite:1.0 alpha:0.82]);
        // 远山与草地
        const CGFloat far[] = {0, 0.68, 0.30, 0.54, 0.56, 0.66, 0.82, 0.56, 1.0, 0.66};
        LCNPDrawRidge(ctx, w, h, far, 5,
            [LCNPThemeColor(138, 154, 205) colorWithAlphaComponent:0.72]);
        const CGFloat ground[] = {0, 0.92, 0.36, 0.80, 0.72, 0.89, 1.0, 0.84};
        LCNPDrawRidge(ctx, w, h, ground, 4, LCNPThemeColor(104, 184, 132));
        // 两侧樱花树冠与树干
        const CGFloat trees[][3] = {{0.14, 0.66, 0.20}, {0.88, 0.62, 0.23}, {0.68, 0.78, 0.14}};
        for (NSInteger i = 0; i < 3; i++) {
            CGFloat tx = trees[i][0] * w, ty = trees[i][1] * h, tr = trees[i][2] * w;
            UIBezierPath *trunk = [UIBezierPath bezierPath];
            [trunk moveToPoint:CGPointMake(tx, h)];
            [trunk addQuadCurveToPoint:CGPointMake(tx, ty + tr * 0.35)
                         controlPoint:CGPointMake(tx + w * 0.025, h * 0.86)];
            trunk.lineWidth = MAX(5.0, w * 0.018);
            CGContextSetStrokeColorWithColor(ctx, LCNPThemeColor(92, 58, 62).CGColor);
            [trunk stroke];
            const CGFloat blobs[][3] = {{0,0,1},{-0.62,0.18,0.72},{0.62,0.16,0.76},{-0.28,-0.42,0.68},{0.34,-0.40,0.70}};
            for (NSInteger j = 0; j < 5; j++) {
                LCNPDrawDisc(ctx, CGPointMake(tx + blobs[j][0] * tr, ty + blobs[j][1] * tr),
                             tr * blobs[j][2],
                    [LCNPThemeColor(j % 2 ? 255 : 248, j % 2 ? 196 : 172, j % 2 ? 218 : 205)
                        colorWithAlphaComponent:0.94]);
            }
        }
        // 飘落花瓣
        uint32_t state = 24680;
        for (NSInteger i = 0; i < 64; i++) {
            state = state * 1664525u + 1013904223u;
            CGFloat x = (state >> 8) % 1000 / 1000.0 * w;
            state = state * 1664525u + 1013904223u;
            CGFloat y = (0.18 + (state >> 8) % 1000 / 1000.0 * 0.76) * h;
            state = state * 1664525u + 1013904223u;
            CGFloat r = MAX(1.6, w * (0.004 + (state >> 8) % 60 / 10000.0));
            LCNPDrawDisc(ctx, CGPointMake(x, y), r,
                [LCNPThemeColor(255, 174, 205) colorWithAlphaComponent:0.88]);
        }
    } else if ([themeID isEqualToString:@"tropicalIsland"]) {
        LCNPDrawGlow(ctx, CGPointMake(w * 0.18, h * 0.15), w * 0.42,
                     LCNPThemeColor(255, 240, 180));
        LCNPDrawDisc(ctx, CGPointMake(w * 0.18, h * 0.15), w * 0.062,
                     LCNPThemeColor(255, 250, 214));
        LCNPDrawCloud(ctx, CGPointMake(w * 0.72, h * 0.18), w * 0.11,
                      [UIColor colorWithWhite:1.0 alpha:0.92]);
        LCNPDrawCloud(ctx, CGPointMake(w * 0.42, h * 0.32), w * 0.075,
                      [UIColor colorWithWhite:1.0 alpha:0.78]);
        LCNPDrawBirds(ctx, w, h,
                      [LCNPThemeColor(28, 92, 128) colorWithAlphaComponent:0.75]);
        // 环礁海水
        CGContextSetFillColorWithColor(ctx, LCNPThemeColor(24, 178, 196).CGColor);
        CGContextFillRect(ctx, CGRectMake(0, h * 0.58, w, h * 0.42));
        CGContextSetFillColorWithColor(ctx,
            [LCNPThemeColor(112, 230, 220) colorWithAlphaComponent:0.72].CGColor);
        CGContextFillEllipseInRect(ctx, CGRectMake(-w * 0.12, h * 0.68, w * 1.24, h * 0.30));
        // 中央海岛：沙洲 + 绿丘
        CGContextSetFillColorWithColor(ctx, LCNPThemeColor(250, 228, 172).CGColor);
        CGContextFillEllipseInRect(ctx, CGRectMake(w * 0.13, h * 0.72, w * 0.74, h * 0.20));
        const CGFloat hill[] = {0.20, 0.82, 0.38, 0.62, 0.56, 0.58, 0.72, 0.68, 0.84, 0.82};
        // Ridge 填至画布底，海岛下半部由沙洲椭圆在上层视觉收束；先画绿丘再补沙边。
        LCNPDrawRidge(ctx, w, h, hill, 5, LCNPThemeColor(42, 164, 104));
        CGContextSetFillColorWithColor(ctx, LCNPThemeColor(252, 234, 184).CGColor);
        CGContextFillEllipseInRect(ctx, CGRectMake(w * 0.10, h * 0.82, w * 0.80, h * 0.15));
        // 棕榈树：弯干 + 羽叶
        const CGFloat palms[][3] = {{0.34, 0.84, 0.30}, {0.62, 0.86, 0.36}, {0.76, 0.88, 0.24}};
        for (NSInteger i = 0; i < 3; i++) {
            CGFloat bx = palms[i][0] * w, by = palms[i][1] * h;
            CGFloat topX = bx + w * 0.055, topY = by - palms[i][2] * h;
            UIBezierPath *trunk = [UIBezierPath bezierPath];
            [trunk moveToPoint:CGPointMake(bx, by)];
            [trunk addQuadCurveToPoint:CGPointMake(topX, topY)
                         controlPoint:CGPointMake(bx - w * 0.01, (by + topY) / 2)];
            trunk.lineWidth = MAX(4.0, w * 0.014);
            CGContextSetStrokeColorWithColor(ctx, LCNPThemeColor(116, 78, 52).CGColor);
            [trunk stroke];
            for (NSInteger j = 0; j < 7; j++) {
                CGFloat ang = (-165.0 + j * 27.0) * M_PI / 180.0;
                CGFloat len = w * (0.15 + (j % 3) * 0.018);
                UIBezierPath *leaf = [UIBezierPath bezierPath];
                [leaf moveToPoint:CGPointMake(topX, topY)];
                [leaf addQuadCurveToPoint:CGPointMake(topX + cos(ang) * len,
                                                      topY + sin(ang) * len * 0.72 + h * 0.035)
                             controlPoint:CGPointMake(topX + cos(ang) * len * 0.55,
                                                      topY + sin(ang) * len * 0.62 - h * 0.025)];
                leaf.lineWidth = MAX(3.0, w * 0.010);
                CGContextSetStrokeColorWithColor(ctx, LCNPThemeColor(24, 148, 92).CGColor);
                [leaf stroke];
            }
        }
    } else if ([themeID isEqualToString:@"mapleAutumn"]) {
        LCNPDrawGlow(ctx, CGPointMake(w * 0.24, h * 0.28), w * 0.52,
                     LCNPThemeColor(255, 184, 104));
        LCNPDrawDisc(ctx, CGPointMake(w * 0.24, h * 0.28), w * 0.075,
                     LCNPThemeColor(255, 238, 190));
        const CGFloat far[] = {0, 0.64, 0.28, 0.50, 0.54, 0.62, 0.80, 0.50, 1.0, 0.62};
        LCNPDrawRidge(ctx, w, h, far, 5,
            [LCNPThemeColor(126, 72, 96) colorWithAlphaComponent:0.82]);
        const CGFloat mid[] = {0, 0.80, 0.34, 0.66, 0.66, 0.78, 1.0, 0.70};
        LCNPDrawRidge(ctx, w, h, mid, 4, LCNPThemeColor(150, 66, 52));
        const CGFloat near[] = {0, 0.96, 0.42, 0.84, 0.78, 0.94, 1.0, 0.88};
        LCNPDrawRidge(ctx, w, h, near, 4, LCNPThemeColor(104, 42, 44));
        // 红枫树冠
        const CGFloat trees[][3] = {{0.16, 0.74, 0.19}, {0.86, 0.70, 0.22}, {0.62, 0.84, 0.14}};
        NSArray<UIColor *> *leafColors = @[LCNPThemeColor(214, 62, 48),
            LCNPThemeColor(238, 112, 42), LCNPThemeColor(252, 164, 58)];
        for (NSInteger i = 0; i < 3; i++) {
            CGFloat tx = trees[i][0] * w, ty = trees[i][1] * h, tr = trees[i][2] * w;
            UIBezierPath *trunk = [UIBezierPath bezierPath];
            [trunk moveToPoint:CGPointMake(tx, h)];
            [trunk addQuadCurveToPoint:CGPointMake(tx, ty + tr * 0.3)
                         controlPoint:CGPointMake(tx - w * 0.02, h * 0.90)];
            trunk.lineWidth = MAX(5.0, w * 0.017);
            CGContextSetStrokeColorWithColor(ctx, LCNPThemeColor(70, 38, 40).CGColor);
            [trunk stroke];
            const CGFloat blobs[][3] = {{0,0,1},{-0.64,0.18,0.72},{0.64,0.16,0.76},{-0.28,-0.44,0.68},{0.36,-0.42,0.70}};
            for (NSInteger j = 0; j < 5; j++) {
                LCNPDrawDisc(ctx, CGPointMake(tx + blobs[j][0] * tr, ty + blobs[j][1] * tr),
                             tr * blobs[j][2],
                    [leafColors[(i + j) % 3] colorWithAlphaComponent:0.95]);
            }
        }
        // 飘落枫叶点
        uint32_t state = 97531;
        for (NSInteger i = 0; i < 58; i++) {
            state = state * 1664525u + 1013904223u;
            CGFloat x = (state >> 8) % 1000 / 1000.0 * w;
            state = state * 1664525u + 1013904223u;
            CGFloat y = (0.30 + (state >> 8) % 1000 / 1000.0 * 0.66) * h;
            state = state * 1664525u + 1013904223u;
            CGFloat r = MAX(1.6, w * (0.004 + (state >> 8) % 55 / 10000.0));
            LCNPDrawDisc(ctx, CGPointMake(x, y), r,
                [leafColors[i % 3] colorWithAlphaComponent:0.88]);
        }
    } else if ([themeID isEqualToString:@"desertDunes"]) {
        LCNPDrawGlow(ctx, CGPointMake(w * 0.72, h * 0.30), w * 0.50,
                     LCNPThemeColor(255, 190, 110));
        LCNPDrawDisc(ctx, CGPointMake(w * 0.72, h * 0.30), w * 0.085,
                     LCNPThemeColor(255, 238, 196));
        const CGFloat far[] = {0, 0.62, 0.34, 0.52, 0.66, 0.62, 1.0, 0.54};
        LCNPDrawRidge(ctx, w, h, far, 4, LCNPThemeColor(214, 140, 92));
        const CGFloat mid[] = {0, 0.78, 0.38, 0.66, 0.74, 0.78, 1.0, 0.70};
        LCNPDrawRidge(ctx, w, h, mid, 4, LCNPThemeColor(196, 112, 70));
        const CGFloat near[] = {0, 0.94, 0.42, 0.82, 0.80, 0.94, 1.0, 0.88};
        LCNPDrawRidge(ctx, w, h, near, 4, LCNPThemeColor(164, 84, 56));
        // 仙人掌剪影
        const CGFloat cactus[][2] = {{0.18, 0.92}, {0.86, 0.96}};
        for (NSInteger i = 0; i < 2; i++) {
            CGFloat cx = cactus[i][0] * w, by = cactus[i][1] * h;
            CGFloat ch = h * (i == 0 ? 0.20 : 0.15);
            UIBezierPath *body = [UIBezierPath bezierPath];
            [body moveToPoint:CGPointMake(cx, by)];
            [body addLineToPoint:CGPointMake(cx, by - ch)];
            [body moveToPoint:CGPointMake(cx, by - ch * 0.55)];
            [body addLineToPoint:CGPointMake(cx - w * 0.055, by - ch * 0.55)];
            [body addLineToPoint:CGPointMake(cx - w * 0.055, by - ch * 0.78)];
            [body moveToPoint:CGPointMake(cx, by - ch * 0.42)];
            [body addLineToPoint:CGPointMake(cx + w * 0.055, by - ch * 0.42)];
            [body addLineToPoint:CGPointMake(cx + w * 0.055, by - ch * 0.66)];
            body.lineWidth = MAX(6.0, w * 0.022);
            body.lineCapStyle = kCGLineCapRound;
            CGContextSetStrokeColorWithColor(ctx, LCNPThemeColor(52, 72, 54).CGColor);
            [body stroke];
        }
    } else if ([themeID isEqualToString:@"cityNight"]) {
        LCNPDrawStars(ctx, w, h, 110, 13579, 0.50);
        LCNPDrawGlow(ctx, CGPointMake(w * 0.80, h * 0.14), w * 0.30,
                     LCNPThemeColor(200, 220, 255));
        LCNPDrawDisc(ctx, CGPointMake(w * 0.80, h * 0.14), w * 0.05,
                     LCNPThemeColor(240, 246, 255));
        // 两层楼宇剪影 + 窗光
        uint32_t state = 24681;
        for (NSInteger layer = 0; layer < 2; layer++) {
            CGFloat baseY = layer == 0 ? 0.86 : 1.0;
            CGFloat x = -w * 0.02;
            while (x < w) {
                state = state * 1664525u + 1013904223u;
                CGFloat bw = w * (0.10 + (state >> 8) % 90 / 1000.0);
                state = state * 1664525u + 1013904223u;
                CGFloat bh = h * ((layer == 0 ? 0.22 : 0.34) +
                                  (state >> 8) % 160 / 1000.0);
                CGContextSetFillColorWithColor(ctx,
                    (layer == 0 ? LCNPThemeColor(30, 40, 86)
                                : LCNPThemeColor(12, 16, 44)).CGColor);
                CGContextFillRect(ctx, CGRectMake(x, baseY * h - bh, bw, bh));
                for (NSInteger wy = 0; wy < 7; wy++) {
                    for (NSInteger wx = 0; wx < 3; wx++) {
                        state = state * 1664525u + 1013904223u;
                        if ((state >> 8) % 100 < 42) continue;
                        CGContextSetFillColorWithColor(ctx,
                            [LCNPThemeColor(255, 214, 130)
                                colorWithAlphaComponent:0.92].CGColor);
                        CGContextFillRect(ctx, CGRectMake(
                            x + bw * (0.16 + wx * 0.28),
                            baseY * h - bh + bh * (0.08 + wy * 0.125),
                            bw * 0.13, bh * 0.055));
                    }
                }
                x += bw + w * 0.012;
            }
        }
    } else if ([themeID isEqualToString:@"galaxyNebula"]) {
        LCNPDrawGlow(ctx, CGPointMake(w * 0.30, h * 0.34), w * 0.72,
                     LCNPThemeColor(190, 90, 220));
        LCNPDrawGlow(ctx, CGPointMake(w * 0.74, h * 0.52), w * 0.66,
                     LCNPThemeColor(80, 140, 255));
        LCNPDrawGlow(ctx, CGPointMake(w * 0.52, h * 0.20), w * 0.50,
                     LCNPThemeColor(255, 120, 190));
        LCNPDrawStars(ctx, w, h, 240, 98765, 0.86);
        const CGFloat hills[] = {0, 0.88, 0.30, 0.78, 0.60, 0.87, 0.84, 0.79, 1.0, 0.86};
        LCNPDrawRidge(ctx, w, h, hills, 5, LCNPThemeColor(14, 10, 40));
        LCNPDrawPines(ctx, w, h, 1.0, 0.11, 12, 1357, LCNPThemeColor(8, 6, 28));
    } else if ([themeID isEqualToString:@"bambooMist"]) {
        LCNPDrawGlow(ctx, CGPointMake(w * 0.76, h * 0.18), w * 0.44,
                     LCNPThemeColor(240, 250, 210));
        const CGFloat far[] = {0, 0.66, 0.34, 0.54, 0.68, 0.64, 1.0, 0.56};
        LCNPDrawRidge(ctx, w, h, far, 4,
            [LCNPThemeColor(70, 140, 124) colorWithAlphaComponent:0.66]);
        CGContextSetFillColorWithColor(ctx,
            [UIColor colorWithWhite:1.0 alpha:0.24].CGColor);
        CGContextFillRect(ctx, CGRectMake(0, h * 0.58, w, h * 0.09));
        // 竹竿 + 竹节 + 叶
        uint32_t state = 11223;
        for (NSInteger i = 0; i < 11; i++) {
            state = state * 1664525u + 1013904223u;
            CGFloat x = (i + 0.25 + (state >> 8) % 55 / 100.0) / 11.0 * w;
            CGFloat top = h * (0.10 + (state >> 16) % 16 / 100.0);
            CGFloat lw = MAX(4.0, w * (0.010 + (i % 3) * 0.003));
            UIBezierPath *stalk = [UIBezierPath bezierPath];
            [stalk moveToPoint:CGPointMake(x, h)];
            [stalk addLineToPoint:CGPointMake(x + w * 0.012, top)];
            stalk.lineWidth = lw;
            CGContextSetStrokeColorWithColor(ctx,
                (i % 2 ? LCNPThemeColor(34, 118, 88)
                       : LCNPThemeColor(22, 92, 72)).CGColor);
            [stalk stroke];
            for (NSInteger j = 0; j < 5; j++) {
                CGFloat y = top + (h - top) * (j + 1) / 6.0;
                CGContextSetFillColorWithColor(ctx,
                    [UIColor colorWithWhite:1.0 alpha:0.28].CGColor);
                CGContextFillRect(ctx, CGRectMake(x - lw * 0.6, y, lw * 1.2, 2.0));
                UIBezierPath *leaf = [UIBezierPath bezierPath];
                [leaf moveToPoint:CGPointMake(x, y)];
                CGFloat dir = (i + j) % 2 ? 1 : -1;
                [leaf addQuadCurveToPoint:CGPointMake(x + dir * w * 0.11, y - h * 0.015)
                             controlPoint:CGPointMake(x + dir * w * 0.06, y - h * 0.05)];
                leaf.lineWidth = MAX(2.4, w * 0.007);
                CGContextSetStrokeColorWithColor(ctx, LCNPThemeColor(46, 146, 102).CGColor);
                [leaf stroke];
            }
        }
        CGContextSetFillColorWithColor(ctx,
            [UIColor colorWithWhite:1.0 alpha:0.16].CGColor);
        CGContextFillRect(ctx, CGRectMake(0, h * 0.82, w, h * 0.10));
    } else if ([themeID isEqualToString:@"lavenderField"]) {
        LCNPDrawGlow(ctx, CGPointMake(w * 0.50, h * 0.34), w * 0.52,
                     LCNPThemeColor(255, 216, 170));
        LCNPDrawDisc(ctx, CGPointMake(w * 0.50, h * 0.34), w * 0.07,
                     LCNPThemeColor(255, 244, 205));
        LCNPDrawCloud(ctx, CGPointMake(w * 0.22, h * 0.16), w * 0.10,
                      [UIColor colorWithWhite:1.0 alpha:0.85]);
        LCNPDrawCloud(ctx, CGPointMake(w * 0.80, h * 0.22), w * 0.08,
                      [UIColor colorWithWhite:1.0 alpha:0.75]);
        const CGFloat hills[] = {0, 0.58, 0.34, 0.50, 0.68, 0.57, 1.0, 0.52};
        LCNPDrawRidge(ctx, w, h, hills, 4, LCNPThemeColor(104, 160, 120));
        // 花田透视行
        CGContextSetFillColorWithColor(ctx, LCNPThemeColor(128, 96, 200).CGColor);
        CGContextFillRect(ctx, CGRectMake(0, h * 0.62, w, h * 0.38));
        for (NSInteger i = -4; i <= 4; i++) {
            UIBezierPath *row = [UIBezierPath bezierPath];
            [row moveToPoint:CGPointMake(w * 0.5 + i * w * 0.035, h * 0.62)];
            [row addLineToPoint:CGPointMake(w * 0.5 + i * w * 0.17, h)];
            row.lineWidth = MAX(3.0, w * 0.012);
            CGContextSetStrokeColorWithColor(ctx,
                [LCNPThemeColor(176, 140, 240) colorWithAlphaComponent:0.85].CGColor);
            [row stroke];
        }
        uint32_t state = 33445;
        for (NSInteger i = 0; i < 130; i++) {
            state = state * 1664525u + 1013904223u;
            CGFloat x = (state >> 8) % 1000 / 1000.0 * w;
            state = state * 1664525u + 1013904223u;
            CGFloat y = (0.64 + (state >> 8) % 1000 / 1000.0 * 0.34) * h;
            LCNPDrawDisc(ctx, CGPointMake(x, y), MAX(1.6, w * 0.005),
                [LCNPThemeColor(210, 180, 255) colorWithAlphaComponent:0.9]);
        }
    } else if ([themeID isEqualToString:@"snowForest"]) {
        LCNPDrawGlow(ctx, CGPointMake(w * 0.24, h * 0.16), w * 0.44,
                     LCNPThemeColor(255, 240, 200));
        LCNPDrawDisc(ctx, CGPointMake(w * 0.24, h * 0.16), w * 0.06,
                     LCNPThemeColor(255, 250, 225));
        const CGFloat far[] = {0, 0.62, 0.30, 0.50, 0.58, 0.60, 0.84, 0.52, 1.0, 0.60};
        LCNPDrawRidge(ctx, w, h, far, 5, LCNPThemeColor(150, 182, 222));
        const CGFloat ground[] = {0, 0.84, 0.36, 0.76, 0.72, 0.84, 1.0, 0.78};
        LCNPDrawRidge(ctx, w, h, ground, 4, LCNPThemeColor(240, 247, 255));
        LCNPDrawPines(ctx, w, h, 0.88, 0.17, 9, 2468, LCNPThemeColor(36, 76, 92));
        LCNPDrawPines(ctx, w, h, 1.0, 0.20, 7, 8642, LCNPThemeColor(24, 58, 76));
        // 雪花
        uint32_t state = 55555;
        for (NSInteger i = 0; i < 150; i++) {
            state = state * 1664525u + 1013904223u;
            CGFloat x = (state >> 8) % 1000 / 1000.0 * w;
            state = state * 1664525u + 1013904223u;
            CGFloat y = (state >> 8) % 1000 / 1000.0 * h;
            state = state * 1664525u + 1013904223u;
            CGFloat r = 1.0 + (state >> 8) % 100 / 100.0 * 2.4;
            LCNPDrawDisc(ctx, CGPointMake(x, y), r,
                [UIColor colorWithWhite:1.0 alpha:0.85]);
        }
    } else if ([themeID isEqualToString:@"volcanoDusk"]) {
        LCNPDrawStars(ctx, w, h, 70, 77777, 0.36);
        LCNPDrawGlow(ctx, CGPointMake(w * 0.50, h * 0.46), w * 0.46,
                     LCNPThemeColor(255, 120, 60));
        // 火山锥
        UIBezierPath *cone = [UIBezierPath bezierPath];
        [cone moveToPoint:CGPointMake(-w * 0.05, h)];
        [cone addLineToPoint:CGPointMake(w * 0.40, h * 0.44)];
        [cone addLineToPoint:CGPointMake(w * 0.60, h * 0.44)];
        [cone addLineToPoint:CGPointMake(w * 1.05, h)];
        [cone closePath];
        CGContextSetFillColorWithColor(ctx, LCNPThemeColor(52, 34, 58).CGColor);
        [cone fill];
        // 熔岩口与流淌
        CGContextSetFillColorWithColor(ctx, LCNPThemeColor(255, 140, 60).CGColor);
        CGContextFillEllipseInRect(ctx, CGRectMake(w * 0.40, h * 0.425, w * 0.20, h * 0.032));
        const CGFloat lavaX[] = {0.46, 0.52, 0.57};
        for (NSInteger i = 0; i < 3; i++) {
            UIBezierPath *flow = [UIBezierPath bezierPath];
            [flow moveToPoint:CGPointMake(w * lavaX[i], h * 0.45)];
            [flow addQuadCurveToPoint:CGPointMake(w * (lavaX[i] + (i - 1) * 0.07), h * 0.86)
                         controlPoint:CGPointMake(w * (lavaX[i] + 0.02), h * 0.66)];
            flow.lineWidth = MAX(3.0, w * 0.010);
            flow.lineCapStyle = kCGLineCapRound;
            CGContextSetStrokeColorWithColor(ctx,
                [LCNPThemeColor(255, 150, 70) colorWithAlphaComponent:0.95].CGColor);
            [flow stroke];
        }
        LCNPDrawCloud(ctx, CGPointMake(w * 0.50, h * 0.32), w * 0.13,
                      [LCNPThemeColor(120, 100, 130) colorWithAlphaComponent:0.75]);
        LCNPDrawCloud(ctx, CGPointMake(w * 0.62, h * 0.24), w * 0.10,
                      [LCNPThemeColor(150, 126, 152) colorWithAlphaComponent:0.65]);
        LCNPDrawPines(ctx, w, h, 1.0, 0.10, 11, 9999, LCNPThemeColor(24, 16, 36));
    } else if ([themeID isEqualToString:@"canyonRiver"]) {
        LCNPDrawGlow(ctx, CGPointMake(w * 0.78, h * 0.14), w * 0.42,
                     LCNPThemeColor(255, 236, 180));
        LCNPDrawDisc(ctx, CGPointMake(w * 0.78, h * 0.14), w * 0.06,
                     LCNPThemeColor(255, 250, 220));
        // 两侧峡谷层岩
        const CGFloat left[] = {0, 0.40, 0.30, 0.46, 0.36, 0.66, 0.30, 1.0};
        LCNPDrawRidge(ctx, w, h, left, 4, LCNPThemeColor(196, 106, 72));
        const CGFloat right[] = {0.70, 1.0, 0.66, 0.64, 0.72, 0.44, 1.0, 0.38};
        LCNPDrawRidge(ctx, w, h, right, 4, LCNPThemeColor(176, 92, 64));
        const CGFloat leftNear[] = {0, 0.62, 0.20, 0.68, 0.24, 1.0};
        LCNPDrawRidge(ctx, w, h, leftNear, 3, LCNPThemeColor(150, 74, 54));
        const CGFloat rightNear[] = {0.80, 1.0, 0.82, 0.66, 1.0, 0.60};
        LCNPDrawRidge(ctx, w, h, rightNear, 3, LCNPThemeColor(138, 66, 50));
        // 中央河流
        UIBezierPath *river = [UIBezierPath bezierPath];
        [river moveToPoint:CGPointMake(w * 0.44, h * 0.52)];
        [river addQuadCurveToPoint:CGPointMake(w * 0.30, h)
                      controlPoint:CGPointMake(w * 0.40, h * 0.76)];
        [river addLineToPoint:CGPointMake(w * 0.72, h)];
        [river addQuadCurveToPoint:CGPointMake(w * 0.58, h * 0.52)
                      controlPoint:CGPointMake(w * 0.62, h * 0.76)];
        [river closePath];
        CGContextSetFillColorWithColor(ctx, LCNPThemeColor(64, 178, 206).CGColor);
        [river fill];
        LCNPDrawReflection(ctx, w, h, 0.51, 0.56, [UIColor whiteColor], 606);
    } else if ([themeID isEqualToString:@"moonSea"]) {
        LCNPDrawStars(ctx, w, h, 160, 31415, 0.56);
        LCNPDrawGlow(ctx, CGPointMake(w * 0.50, h * 0.30), w * 0.56,
                     LCNPThemeColor(210, 228, 255));
        LCNPDrawDisc(ctx, CGPointMake(w * 0.50, h * 0.30), w * 0.115,
                     LCNPThemeColor(242, 247, 255));
        LCNPDrawDisc(ctx, CGPointMake(w * 0.465, h * 0.275), w * 0.020,
                     [LCNPThemeColor(206, 220, 240) colorWithAlphaComponent:0.8]);
        LCNPDrawDisc(ctx, CGPointMake(w * 0.54, h * 0.335), w * 0.015,
                     [LCNPThemeColor(206, 220, 240) colorWithAlphaComponent:0.8]);
        CGContextSetFillColorWithColor(ctx, LCNPThemeColor(16, 52, 102).CGColor);
        CGContextFillRect(ctx, CGRectMake(0, h * 0.62, w, h * 0.38));
        LCNPDrawReflection(ctx, w, h, 0.50, 0.64,
                           LCNPThemeColor(220, 236, 255), 2718);
        const CGFloat shore[] = {0, 0.96, 0.30, 0.90, 0.62, 0.96, 1.0, 0.92};
        LCNPDrawRidge(ctx, w, h, shore, 4, LCNPThemeColor(8, 22, 52));
    } else if ([themeID isEqualToString:@"rainbowValley"]) {
        LCNPDrawCloud(ctx, CGPointMake(w * 0.20, h * 0.14), w * 0.10,
                      [UIColor colorWithWhite:1.0 alpha:0.92]);
        LCNPDrawCloud(ctx, CGPointMake(w * 0.82, h * 0.18), w * 0.09,
                      [UIColor colorWithWhite:1.0 alpha:0.88]);
        NSArray<UIColor *> *rainbow = @[LCNPThemeColor(244, 84, 84),
            LCNPThemeColor(250, 156, 64), LCNPThemeColor(252, 216, 84),
            LCNPThemeColor(92, 204, 120), LCNPThemeColor(72, 160, 240),
            LCNPThemeColor(150, 110, 230)];
        for (NSInteger i = 0; i < 6; i++) {
            UIBezierPath *arc = [UIBezierPath bezierPathWithArcCenter:
                CGPointMake(w * 0.5, h * 0.72)
                radius:w * (0.52 - i * 0.045)
                startAngle:M_PI endAngle:0 clockwise:YES];
            arc.lineWidth = w * 0.042;
            CGContextSetStrokeColorWithColor(ctx,
                [rainbow[i] colorWithAlphaComponent:0.88].CGColor);
            [arc stroke];
        }
        const CGFloat hills[] = {0, 0.80, 0.32, 0.68, 0.64, 0.79, 1.0, 0.70};
        LCNPDrawRidge(ctx, w, h, hills, 4, LCNPThemeColor(84, 188, 110));
        const CGFloat near[] = {0, 0.96, 0.40, 0.86, 0.76, 0.95, 1.0, 0.90};
        LCNPDrawRidge(ctx, w, h, near, 4, LCNPThemeColor(52, 156, 88));
        LCNPDrawPines(ctx, w, h, 0.94, 0.12, 8, 1212, LCNPThemeColor(30, 110, 66));
    } else if ([themeID isEqualToString:@"neonGrid"]) {
        LCNPDrawStars(ctx, w, h, 90, 42424, 0.44);
        LCNPDrawGlow(ctx, CGPointMake(w * 0.50, h * 0.52), w * 0.62,
                     LCNPThemeColor(255, 90, 170));
        LCNPDrawDisc(ctx, CGPointMake(w * 0.50, h * 0.52), w * 0.20,
                     LCNPThemeColor(255, 150, 110));
        // 落日横纹切割
        for (NSInteger i = 0; i < 5; i++) {
            CGFloat y = h * (0.52 + i * 0.035);
            CGContextSetFillColorWithColor(ctx,
                [LCNPThemeColor(30, 12, 66) colorWithAlphaComponent:0.9].CGColor);
            CGContextFillRect(ctx, CGRectMake(w * 0.28, y, w * 0.44,
                                              MAX(2.0, h * 0.006 + i * 1.6)));
        }
        const CGFloat hills[] = {0, 0.66, 0.28, 0.58, 0.54, 0.65, 0.80, 0.57, 1.0, 0.64};
        LCNPDrawRidge(ctx, w, h, hills, 5, LCNPThemeColor(24, 12, 56));
        // 透视网格地面
        CGContextSetFillColorWithColor(ctx, LCNPThemeColor(16, 8, 44).CGColor);
        CGContextFillRect(ctx, CGRectMake(0, h * 0.70, w, h * 0.30));
        for (NSInteger i = -6; i <= 6; i++) {
            UIBezierPath *line = [UIBezierPath bezierPath];
            [line moveToPoint:CGPointMake(w * 0.5 + i * w * 0.045, h * 0.70)];
            [line addLineToPoint:CGPointMake(w * 0.5 + i * w * 0.20, h)];
            line.lineWidth = MAX(1.4, w * 0.004);
            CGContextSetStrokeColorWithColor(ctx,
                [LCNPThemeColor(255, 80, 200) colorWithAlphaComponent:0.85].CGColor);
            [line stroke];
        }
        for (NSInteger i = 0; i < 6; i++) {
            CGFloat t = i / 6.0;
            CGFloat y = h * (0.70 + t * t * 0.30);
            UIBezierPath *line = [UIBezierPath bezierPath];
            [line moveToPoint:CGPointMake(0, y)];
            [line addLineToPoint:CGPointMake(w, y)];
            line.lineWidth = MAX(1.4, w * 0.004);
            CGContextSetStrokeColorWithColor(ctx,
                [LCNPThemeColor(80, 220, 255) colorWithAlphaComponent:0.80].CGColor);
            [line stroke];
        }
    } else if ([themeID isEqualToString:@"abstractGeo"]) {
        LCNPDrawGlow(ctx, CGPointMake(w * 0.20, h * 0.18), w * 0.66,
                     LCNPThemeColor(120, 170, 255));
        LCNPDrawGlow(ctx, CGPointMake(w * 0.88, h * 0.84), w * 0.62,
                     LCNPThemeColor(255, 150, 190));
        const CGFloat circles[][3] = {{0.26, 0.30, 0.20}, {0.78, 0.24, 0.13},
                                      {0.66, 0.62, 0.24}, {0.22, 0.78, 0.15}};
        NSArray<UIColor *> *fills = @[LCNPThemeColor(255, 190, 90),
            LCNPThemeColor(90, 220, 210), LCNPThemeColor(170, 130, 255),
            LCNPThemeColor(255, 120, 150)];
        for (NSInteger i = 0; i < 4; i++) {
            LCNPDrawDisc(ctx, CGPointMake(w * circles[i][0], h * circles[i][1]),
                         w * circles[i][2],
                         [fills[i] colorWithAlphaComponent:0.55]);
            UIBezierPath *ring = [UIBezierPath bezierPathWithArcCenter:
                CGPointMake(w * circles[i][0], h * circles[i][1])
                radius:w * circles[i][2] * 1.28 startAngle:0
                endAngle:M_PI * 2 clockwise:YES];
            ring.lineWidth = MAX(2.0, w * 0.006);
            CGContextSetStrokeColorWithColor(ctx,
                [UIColor colorWithWhite:1.0 alpha:0.55].CGColor);
            [ring stroke];
        }
        UIBezierPath *tri = [UIBezierPath bezierPath];
        [tri moveToPoint:CGPointMake(w * 0.50, h * 0.44)];
        [tri addLineToPoint:CGPointMake(w * 0.30, h * 0.74)];
        [tri addLineToPoint:CGPointMake(w * 0.72, h * 0.74)];
        [tri closePath];
        CGContextSetFillColorWithColor(ctx,
            [UIColor colorWithWhite:1.0 alpha:0.20].CGColor);
        [tri fill];
        CGContextSetStrokeColorWithColor(ctx,
            [UIColor colorWithWhite:1.0 alpha:0.65].CGColor);
        tri.lineWidth = MAX(2.0, w * 0.006);
        [tri stroke];
    } else if ([themeID isEqualToString:@"oceanWave"]) {
        LCNPDrawGlow(ctx, CGPointMake(w * 0.82, h * 0.14), w * 0.40,
                     LCNPThemeColor(255, 240, 190));
        LCNPDrawDisc(ctx, CGPointMake(w * 0.82, h * 0.14), w * 0.058,
                     LCNPThemeColor(255, 250, 220));
        LCNPDrawBirds(ctx, w, h,
                      [LCNPThemeColor(30, 90, 140) colorWithAlphaComponent:0.7]);
        // 层叠浪弧
        NSArray<UIColor *> *waves = @[LCNPThemeColor(36, 140, 210),
            LCNPThemeColor(28, 118, 196), LCNPThemeColor(20, 96, 176),
            LCNPThemeColor(14, 74, 152)];
        for (NSInteger i = 0; i < 4; i++) {
            CGFloat top = 0.46 + i * 0.14;
            const CGFloat pts[] = {0, top + 0.10, 0.26, top - 0.06,
                                   0.52, top + 0.08, 0.78, top - 0.04, 1.0, top + 0.08};
            LCNPDrawRidge(ctx, w, h, pts, 5, waves[i]);
            // 浪尖泡沫
            uint32_t state = 8000 + i * 111;
            for (NSInteger j = 0; j < 26; j++) {
                state = state * 1664525u + 1013904223u;
                CGFloat x = (state >> 8) % 1000 / 1000.0 * w;
                CGFloat y = h * (top + 0.01 + (state >> 16) % 50 / 1000.0);
                LCNPDrawDisc(ctx, CGPointMake(x, y), MAX(1.6, w * 0.006),
                    [UIColor colorWithWhite:1.0 alpha:0.85]);
            }
        }
        // 卷浪
        UIBezierPath *curl = [UIBezierPath bezierPathWithArcCenter:
            CGPointMake(w * 0.30, h * 0.44) radius:w * 0.20
            startAngle:M_PI * 0.9 endAngle:M_PI * 2.15 clockwise:YES];
        curl.lineWidth = w * 0.075;
        curl.lineCapStyle = kCGLineCapRound;
        CGContextSetStrokeColorWithColor(ctx, LCNPThemeColor(52, 170, 228).CGColor);
        [curl stroke];
        UIBezierPath *foam = [UIBezierPath bezierPathWithArcCenter:
            CGPointMake(w * 0.30, h * 0.44) radius:w * 0.245
            startAngle:M_PI * 1.05 endAngle:M_PI * 2.05 clockwise:YES];
        foam.lineWidth = w * 0.030;
        foam.lineCapStyle = kCGLineCapRound;
        CGContextSetStrokeColorWithColor(ctx,
            [UIColor colorWithWhite:1.0 alpha:0.92].CGColor);
        [foam stroke];
    } else if ([themeID isEqualToString:@"waterfallCliff"]) {
        LCNPDrawGlow(ctx, CGPointMake(w * 0.50, h * 0.16), w * 0.48,
                     LCNPThemeColor(240, 250, 220));
        const CGFloat left[] = {0, 0.34, 0.34, 0.40, 0.38, 1.0};
        LCNPDrawRidge(ctx, w, h, left, 3, LCNPThemeColor(44, 110, 96));
        const CGFloat right[] = {0.62, 1.0, 0.64, 0.40, 1.0, 0.34};
        LCNPDrawRidge(ctx, w, h, right, 3, LCNPThemeColor(36, 96, 86));
        // 瀑布水幕
        CGContextSetFillColorWithColor(ctx,
            [LCNPThemeColor(210, 242, 250) colorWithAlphaComponent:0.92].CGColor);
        CGContextFillRect(ctx, CGRectMake(w * 0.40, h * 0.38, w * 0.20, h * 0.46));
        uint32_t state = 60606;
        for (NSInteger i = 0; i < 22; i++) {
            state = state * 1664525u + 1013904223u;
            CGFloat x = w * (0.41 + (state >> 8) % 180 / 1000.0);
            UIBezierPath *streak = [UIBezierPath bezierPath];
            [streak moveToPoint:CGPointMake(x, h * 0.40)];
            [streak addLineToPoint:CGPointMake(x, h * 0.82)];
            streak.lineWidth = MAX(1.6, w * 0.005);
            CGContextSetStrokeColorWithColor(ctx,
                [UIColor colorWithWhite:1.0 alpha:0.75].CGColor);
            [streak stroke];
        }
        // 潭面与水雾
        CGContextSetFillColorWithColor(ctx, LCNPThemeColor(52, 170, 190).CGColor);
        CGContextFillEllipseInRect(ctx, CGRectMake(-w * 0.10, h * 0.80, w * 1.20, h * 0.26));
        LCNPDrawCloud(ctx, CGPointMake(w * 0.50, h * 0.84), w * 0.16,
                      [UIColor colorWithWhite:1.0 alpha:0.55]);
        LCNPDrawPines(ctx, w, h, 0.42, 0.09, 6, 3131, LCNPThemeColor(24, 76, 66));
    } else if ([themeID isEqualToString:@"sunflowerField"]) {
        LCNPDrawGlow(ctx, CGPointMake(w * 0.50, h * 0.26), w * 0.54,
                     LCNPThemeColor(255, 238, 170));
        LCNPDrawDisc(ctx, CGPointMake(w * 0.50, h * 0.26), w * 0.075,
                     LCNPThemeColor(255, 250, 215));
        LCNPDrawCloud(ctx, CGPointMake(w * 0.20, h * 0.14), w * 0.10,
                      [UIColor colorWithWhite:1.0 alpha:0.92]);
        LCNPDrawCloud(ctx, CGPointMake(w * 0.82, h * 0.18), w * 0.08,
                      [UIColor colorWithWhite:1.0 alpha:0.85]);
        const CGFloat hills[] = {0, 0.60, 0.34, 0.52, 0.68, 0.59, 1.0, 0.54};
        LCNPDrawRidge(ctx, w, h, hills, 4, LCNPThemeColor(110, 190, 110));
        CGContextSetFillColorWithColor(ctx, LCNPThemeColor(88, 168, 84).CGColor);
        CGContextFillRect(ctx, CGRectMake(0, h * 0.64, w, h * 0.36));
        // 向日葵：茎 + 花瓣盘 + 花心，近大远小
        uint32_t state = 71717;
        for (NSInteger i = 0; i < 42; i++) {
            state = state * 1664525u + 1013904223u;
            CGFloat x = (state >> 8) % 1000 / 1000.0 * w;
            state = state * 1664525u + 1013904223u;
            CGFloat t = (state >> 8) % 1000 / 1000.0;
            CGFloat y = (0.68 + t * 0.28) * h;
            CGFloat r = w * (0.016 + t * 0.030);
            UIBezierPath *stem = [UIBezierPath bezierPath];
            [stem moveToPoint:CGPointMake(x, y + r * 2.4)];
            [stem addLineToPoint:CGPointMake(x, y)];
            stem.lineWidth = MAX(2.0, r * 0.22);
            CGContextSetStrokeColorWithColor(ctx, LCNPThemeColor(44, 130, 62).CGColor);
            [stem stroke];
            LCNPDrawDisc(ctx, CGPointMake(x, y), r, LCNPThemeColor(252, 196, 44));
            LCNPDrawDisc(ctx, CGPointMake(x, y), r * 0.52, LCNPThemeColor(120, 76, 36));
        }
    } else { // minimalGradient：只留渐变 + 两团柔光，无图形元素。
        LCNPDrawGlow(ctx, CGPointMake(w * 0.18, h * 0.16), w * 0.75,
                     LCNPThemeColor(110, 160, 255));
        LCNPDrawGlow(ctx, CGPointMake(w * 0.88, h * 0.86), w * 0.70,
                     LCNPThemeColor(70, 210, 200));
    }
}

static NSString *LCNPWallpaperThemeCache = nil;
static BOOL LCNPWallpaperThemeCacheLoaded = NO;

+ (NSDictionary *)wallpaperThemeForID:(NSString *)themeID {
    if (themeID.length == 0) return nil;
    themeID = LCNPMappedWallpaperThemeID(themeID);
    for (NSDictionary *theme in [self allWallpaperThemes]) {
        if ([theme[@"id"] isEqualToString:themeID]) return theme;
    }
    return nil;
}

+ (NSString *)selectedWallpaperThemeID {
    @synchronized ([LCNPSettings class]) {
        if (LCNPWallpaperThemeCacheLoaded) {
            return LCNPWallpaperThemeCache;
        }
    }
    NSString *found = nil;
    @try {
        NSString *key = [LCNPDefaultsPrefix
            stringByAppendingString:@"wallpaper.themeID"];
        for (NSUserDefaults *defaults in
             @[[LCNPEnv pluginDefaults],
               [NSUserDefaults standardUserDefaults]]) {
            id value = [defaults objectForKey:key];
            if ([value isKindOfClass:[NSString class]] &&
                [self wallpaperThemeForID:(NSString *)value] != nil) {
                found = LCNPMappedWallpaperThemeID((NSString *)value);
                break;
            }
        }
    } @catch (NSException *exception) {}
    @synchronized ([LCNPSettings class]) {
        LCNPWallpaperThemeCache = [found copy];
        LCNPWallpaperThemeCacheLoaded = YES;
    }
    return found;
}

+ (void)setSelectedWallpaperThemeID:(NSString *)themeID {
    NSString *mapped = LCNPMappedWallpaperThemeID(themeID);
    NSString *valid = [self wallpaperThemeForID:mapped] != nil
        ? mapped : nil;
    @synchronized ([LCNPSettings class]) {
        LCNPWallpaperThemeCache = [valid copy];
        LCNPWallpaperThemeCacheLoaded = YES;
    }
    @try {
        NSString *key = [LCNPDefaultsPrefix
            stringByAppendingString:@"wallpaper.themeID"];
        // 双写：appGroup 与 standard 都存，任一读路径都拿到新值。
        for (NSUserDefaults *defaults in
             @[[LCNPEnv pluginDefaults],
               [NSUserDefaults standardUserDefaults]]) {
            if (valid.length > 0) {
                [defaults setObject:valid forKey:key];
            } else {
                [defaults removeObjectForKey:key];
            }
            [defaults synchronize];
        }
    } @catch (NSException *exception) {}
}

+ (NSString *)selectedWallpaperThemeName {
    return [self wallpaperThemeForID:[self selectedWallpaperThemeID]][@"name"];
}

+ (NSArray<UIColor *> *)selectedWallpaperThemeColors {
    return [self wallpaperThemeForID:[self selectedWallpaperThemeID]][@"colors"];
}

+ (UIColor *)selectedWallpaperThemeAccentColor {
    NSArray<UIColor *> *colors = [self selectedWallpaperThemeColors];
    if (colors.count == 0) return nil;
    // 渐变三色取中间色作代表：最接近主题整体色调。
    return colors[colors.count / 2];
}

/// 程序绘制的风景主题图（按 id+尺寸缓存，预览与桌面共用）。
+ (UIImage *)wallpaperThemeImageForID:(NSString *)themeID size:(CGSize)size {
    NSDictionary *theme = [self wallpaperThemeForID:themeID];
    if (theme == nil || size.width < 8 || size.height < 8) return nil;
    static NSMutableDictionary<NSString *, UIImage *> *cache = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ cache = [NSMutableDictionary dictionary]; });
    NSString *key = [NSString stringWithFormat:@"%@-%.0fx%.0f",
                     theme[@"id"], size.width, size.height];
    @synchronized (cache) {
        UIImage *cached = cache[key];
        if (cached != nil) return cached;
    }
    UIGraphicsImageRendererFormat *format =
        [UIGraphicsImageRendererFormat defaultFormat];
    format.scale = MIN(2.0, [UIScreen mainScreen].scale);
    format.opaque = YES;
    UIGraphicsImageRenderer *renderer =
        [[UIGraphicsImageRenderer alloc] initWithSize:size format:format];
    NSString *sceneID = theme[@"scene"] ?: theme[@"id"];
    NSArray<UIColor *> *sky = theme[@"colors"];
    UIImage *image = [renderer imageWithActions:
        ^(UIGraphicsImageRendererContext *ctx) {
            LCNPDrawScenery(ctx.CGContext, sceneID, sky, size);
        }];
    if (image != nil) {
        @synchronized (cache) {
            if (cache.count >= 24) [cache removeAllObjects];
            cache[key] = image;
        }
    }
    return image;
}

+ (UIImage *)selectedWallpaperThemeImageWithSize:(CGSize)size {
    return [self wallpaperThemeImageForID:[self selectedWallpaperThemeID]
                                     size:size];
}

+ (NSURL *)customWallpaperFileURL {
    @try {
        // 优先应用组容器：宿主与经典客体看到同一份；取不到退回 Documents。
        NSString *groupID = LCNPStringFromObject(
            LCNPCallObjectClassMethod(@"LCSharedUtils", @"appGroupID"));
        NSURL *base = nil;
        if (groupID.length > 0) {
            base = [[NSFileManager defaultManager]
                containerURLForSecurityApplicationGroupIdentifier:groupID];
        }
        if (base == nil) {
            base = [[[NSFileManager defaultManager]
                URLsForDirectory:NSDocumentDirectory
                       inDomains:NSUserDomainMask] firstObject];
        }
        if (base == nil) return nil;
        NSURL *directory = [base URLByAppendingPathComponent:@"LC-iOSNative"
                                                 isDirectory:YES];
        [[NSFileManager defaultManager] createDirectoryAtURL:directory
                                 withIntermediateDirectories:YES
                                                  attributes:nil
                                                       error:NULL];
        return [directory URLByAppendingPathComponent:@"wallpaper.jpg"];
    } @catch (NSException *exception) {
        return nil;
    }
}
+ (NSURL *)customWallpaperGIFFileURL {
    NSURL *jpg = [self customWallpaperFileURL];
    if (jpg == nil) return nil;
    return [[jpg URLByDeletingPathExtension]
        URLByAppendingPathExtension:@"gif"];
}

+ (BOOL)isGIFData:(NSData *)data {
    if (data.length < 6) return NO;
    const unsigned char *bytes = data.bytes;
    return memcmp(bytes, "GIF87a", 6) == 0 ||
        memcmp(bytes, "GIF89a", 6) == 0;
}

+ (BOOL)isAnimatedGIFData:(NSData *)data {
    @try {
        if (![self isGIFData:data]) return NO;
        CGImageSourceRef source = CGImageSourceCreateWithData(
            (__bridge CFDataRef)data, NULL);
        if (source == NULL) return NO;
        size_t count = CGImageSourceGetCount(source);
        CFRelease(source);
        return count > 1;
    } @catch (NSException *exception) { return NO; }
}

+ (UIImage *)wallpaperImageFromData:(NSData *)data
                        maxLongEdge:(CGFloat)maxLongEdge {
    @try {
        if (data.length == 0) return nil;
        CGFloat cap = maxLongEdge > 0 ? maxLongEdge : 1600.0;
        if (![self isAnimatedGIFData:data]) {
            UIImage *image = [UIImage imageWithData:data];
            if (image == nil || image.size.width <= 0 ||
                image.size.height <= 0) return nil;
            CGFloat longest = MAX(image.size.width, image.size.height);
            if (longest <= cap) return image;
            CGFloat scale = cap / longest;
            CGSize size = CGSizeMake(MAX(1.0, floor(image.size.width * scale)),
                                     MAX(1.0, floor(image.size.height * scale)));
            UIGraphicsImageRendererFormat *format =
                [UIGraphicsImageRendererFormat defaultFormat];
            format.scale = 1.0;
            format.opaque = YES;
            UIGraphicsImageRenderer *renderer =
                [[UIGraphicsImageRenderer alloc] initWithSize:size
                                                       format:format];
            return [renderer imageWithActions:
                ^(UIGraphicsImageRendererContext *ctx) {
                    [image drawInRect:CGRectMake(0, 0, size.width, size.height)];
                }];
        }
        // 动态 GIF：逐帧解码成动画图。帧数与长边双封顶，
        // 动画图全部帧常驻内存，不封顶大 GIF 会爆内存被系统杀。
        CGImageSourceRef source = CGImageSourceCreateWithData(
            (__bridge CFDataRef)data, NULL);
        if (source == NULL) return nil;
        size_t count = CGImageSourceGetCount(source);
        const size_t maxFrames = 90;
        size_t step = count > maxFrames
            ? (count + maxFrames - 1) / maxFrames : 1;
        CGFloat gifCap = MIN(cap, 1200.0);
        NSDictionary *thumbOptions = @{
            (id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
            (id)kCGImageSourceCreateThumbnailWithTransform: @YES,
            (id)kCGImageSourceThumbnailMaxPixelSize: @(gifCap),
        };
        NSMutableArray<UIImage *> *frames = [NSMutableArray array];
        NSTimeInterval duration = 0;
        for (size_t i = 0; i < count; i++) {
            NSDictionary *props = (__bridge_transfer NSDictionary *)
                CGImageSourceCopyPropertiesAtIndex(source, i, NULL);
            NSDictionary *gifProps =
                props[(id)kCGImagePropertyGIFDictionary];
            NSNumber *delay = gifProps[
                (id)kCGImagePropertyGIFUnclampedDelayTime];
            if (delay == nil) {
                delay = gifProps[(id)kCGImagePropertyGIFDelayTime];
            }
            NSTimeInterval frameDelay = delay.doubleValue;
            if (frameDelay <= 0) frameDelay = 0.1;
            duration += frameDelay;
            if (i % step != 0) continue;
            CGImageRef cgImage = CGImageSourceCreateThumbnailAtIndex(
                source, i, (__bridge CFDictionaryRef)thumbOptions);
            if (cgImage == NULL) continue;
            [frames addObject:[UIImage imageWithCGImage:cgImage]];
            CGImageRelease(cgImage);
        }
        CFRelease(source);
        if (frames.count == 0) return nil;
        if (frames.count == 1) return frames.firstObject;
        if (duration < frames.count * 0.02) {
            duration = frames.count * 0.02;
        }
        return [UIImage animatedImageWithImages:frames duration:duration];
    } @catch (NSException *exception) { return nil; }
}

+ (BOOL)hasCustomWallpaper {
    @try {
        for (NSURL *fileURL in @[[self customWallpaperGIFFileURL] ?: [NSNull null],
                                 [self customWallpaperFileURL] ?: [NSNull null]]) {
            if (![fileURL isKindOfClass:[NSURL class]]) continue;
            NSDictionary *attributes = [[NSFileManager defaultManager]
                attributesOfItemAtPath:fileURL.path error:NULL];
            if ([attributes[NSFileSize] unsignedLongLongValue] > 0) {
                return YES;
            }
        }
        // 旧版塞在 defaults 里的图片也算已设置（迁移在读图时做）。
        id legacy = [[LCNPEnv pluginDefaults] objectForKey:
            [LCNPDefaultsPrefix
                stringByAppendingString:@"wallpaper.imageData"]];
        return [legacy isKindOfClass:[NSData class]] &&
            [(NSData *)legacy length] > 0;
    } @catch (NSException *exception) {
        return NO;
    }
}
+ (NSData *)customWallpaperData {
    @try {
        // GIF 与静态图只应有一份；两份都在时取较新的一份。
        NSURL *bestURL = nil;
        NSDate *bestDate = nil;
        for (NSURL *fileURL in @[[self customWallpaperGIFFileURL] ?: [NSNull null],
                                 [self customWallpaperFileURL] ?: [NSNull null]]) {
            if (![fileURL isKindOfClass:[NSURL class]]) continue;
            NSDictionary *attributes = [[NSFileManager defaultManager]
                attributesOfItemAtPath:fileURL.path error:NULL];
            if ([attributes[NSFileSize] unsignedLongLongValue] == 0) continue;
            NSDate *modified = attributes[NSFileModificationDate];
            if (bestURL == nil || [modified compare:bestDate] == NSOrderedDescending) {
                bestURL = fileURL;
                bestDate = modified;
            }
        }
        NSData *data = bestURL != nil
            ? [NSData dataWithContentsOfURL:bestURL] : nil;
        if ([data isKindOfClass:[NSData class]] && data.length > 0) {
            return data;
        }
        // 旧版把图片塞在 defaults：读到就迁到文件并清掉旧键。
        // 大图塞 defaults 时 synchronize 可能静默失败，是背景选了不生效的根因之一。
        NSUserDefaults *defaults = [LCNPEnv pluginDefaults];
        NSString *key = [LCNPDefaultsPrefix
            stringByAppendingString:@"wallpaper.imageData"];
        id legacy = [defaults objectForKey:key];
        if ([legacy isKindOfClass:[NSData class]] &&
            [(NSData *)legacy length] > 0) {
            if ([self setCustomWallpaperData:(NSData *)legacy]) {
                [defaults removeObjectForKey:key];
                [defaults synchronize];
            }
            return (NSData *)legacy;
        }
        return nil;
    } @catch (NSException *exception) { return nil; }
}
+ (BOOL)setCustomWallpaperData:(NSData *)data {
    @try {
        NSURL *jpgURL = [self customWallpaperFileURL];
        NSURL *gifURL = [self customWallpaperGIFFileURL];
        if (jpgURL == nil || gifURL == nil) return NO;
        NSFileManager *fileManager = [NSFileManager defaultManager];
        if (data.length == 0) {
            // 旧版 defaults 里的图片一并清掉，否则文件删了旧图
            // 又被 customWallpaperData 读回来、恢复默认像没生效。
            NSUserDefaults *defaults = [LCNPEnv pluginDefaults];
            [defaults removeObjectForKey:[LCNPDefaultsPrefix
                stringByAppendingString:@"wallpaper.imageData"]];
            [defaults synchronize];
            for (NSURL *fileURL in @[jpgURL, gifURL]) {
                if ([fileManager fileExistsAtPath:fileURL.path] &&
                    ![fileManager removeItemAtURL:fileURL error:NULL]) {
                    return NO;
                }
            }
            return ![fileManager fileExistsAtPath:jpgURL.path] &&
                ![fileManager fileExistsAtPath:gifURL.path];
        }
        BOOL isGIF = [self isGIFData:data];
        NSURL *targetURL = isGIF ? gifURL : jpgURL;
        NSURL *otherURL = isGIF ? jpgURL : gifURL;
        NSError *error = nil;
        if (![data writeToURL:targetURL
                      options:NSDataWritingAtomic
                        error:&error]) {
            return NO;
        }
        // 回读校验长度，写坏了当场报失败，不假装已设置。
        NSData *verify = [NSData dataWithContentsOfURL:targetURL];
        if (verify.length != data.length) return NO;
        // 新图落盘后再删另一格式，桌面只认一份。
        if ([fileManager fileExistsAtPath:otherURL.path]) {
            [fileManager removeItemAtURL:otherURL error:NULL];
        }
        return YES;
    } @catch (NSException *exception) { return NO; }
}

@end

#pragma mark - 通用小工具

static UITableViewCell *LCNPCell(UITableView *tableView, NSString *identifier,
                                 UITableViewCellStyle style) {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:identifier];
    if (cell == nil) {
        cell = [[UITableViewCell alloc] initWithStyle:style
                                      reuseIdentifier:identifier];
    }
    cell.textLabel.font = [UIFont systemFontOfSize:16.0];
    cell.detailTextLabel.font = [UIFont systemFontOfSize:13.0];
    cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];
    cell.detailTextLabel.numberOfLines = 2;
    return cell;
}

/// 提示弹窗排队：已有弹窗/菜单/选择器在呈现时不再静默丢弃，
/// 入队等呈现空闲再弹（失败提示不无声消失）。同题同文去重，
/// 队列封顶 8 条防异常连环弹窗堆积；呈现者已不在窗口时
/// 改从当前窗口最上层呈现，不让队首永久堵住后面。
static NSMutableArray<NSDictionary *> *LCNPAlertQueue(void) {
    static NSMutableArray<NSDictionary *> *queue = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ queue = [NSMutableArray array]; });
    return queue;
}
static BOOL LCNPAlertIsShowing(void) {
    for (UIWindow *window in [UIApplication sharedApplication].windows) {
        UIViewController *vc = window.rootViewController;
        while (vc.presentedViewController != nil) {
            vc = vc.presentedViewController;
            if ([vc isKindOfClass:[UIAlertController class]]) return YES;
        }
    }
    return NO;
}
static void LCNPShowAlert(UIViewController *presenter, NSString *title,
                          NSString *message);
static void LCNPAlertQueueDrain(void) {
    NSMutableArray<NSDictionary *> *queue = LCNPAlertQueue();
    if (queue.count == 0) return;
    NSDictionary *entry = queue.firstObject;
    UIViewController *presenter = entry[@"presenter"];
    if (presenter == nil) {
        [queue removeObjectAtIndex:0];
        LCNPAlertQueueDrain();
        return;
    }
    if (LCNPAlertIsShowing() ||
        presenter.presentedViewController != nil) {
        static BOOL retryScheduled = NO;
        if (!retryScheduled) {
            retryScheduled = YES;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                (int64_t)(0.6 * NSEC_PER_SEC)),
                dispatch_get_main_queue(), ^{
                retryScheduled = NO;
                LCNPAlertQueueDrain();
            });
        }
        return;
    }
    UIViewController *effective = presenter;
    if (presenter.view.window == nil) {
        // 呈现者不在屏上：找可见窗口最上层代为呈现。
        effective = nil;
        for (UIWindow *window in
             [UIApplication sharedApplication].windows) {
            if (window.hidden || window.rootViewController == nil) {
                continue;
            }
            UIViewController *top = window.rootViewController;
            while (top.presentedViewController != nil) {
                top = top.presentedViewController;
            }
            effective = top;
            if (window.isKeyWindow) break;
        }
        if (effective == nil) {
            [queue removeObjectAtIndex:0];
            LCNPAlertQueueDrain();
            return;
        }
    }
    [queue removeObjectAtIndex:0];
    UIAlertController *alert =
        [UIAlertController alertControllerWithTitle:entry[@"title"]
                                            message:entry[@"message"]
                                     preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好"
        style:UIAlertActionStyleDefault
        handler:^(UIAlertAction *action) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                (int64_t)(0.35 * NSEC_PER_SEC)),
                dispatch_get_main_queue(), ^{
                LCNPAlertQueueDrain();
            });
        }]];
    [effective presentViewController:alert animated:YES completion:nil];
}
static void LCNPShowAlert(UIViewController *presenter, NSString *title,
                          NSString *message) {
    if (presenter == nil) return;
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            LCNPShowAlert(presenter, title, message);
        });
        return;
    }
    NSMutableArray<NSDictionary *> *queue = LCNPAlertQueue();
    for (NSDictionary *entry in queue) {
        if ([entry[@"title"] isEqualToString:title ?: @""] &&
            [entry[@"message"] isEqualToString:message ?: @""]) {
            return;
        }
    }
    if (queue.count >= 8) [queue removeObjectAtIndex:0];
    [queue addObject:@{@"presenter": presenter,
                       @"title": title ?: @"",
                       @"message": message ?: @""}];
    LCNPAlertQueueDrain();
}

#pragma mark - iOS 原生风通用件（大标题 / 彩色图标方块 / 列表配置）

/// iOS 设置式彩色图标方块：29pt 圆角方底 + 白色 SF Symbol，带缓存。
static UIImage *LCNPSymbolSquareImage(NSString *symbol, UIColor *color) {
    static NSMutableDictionary<NSString *, UIImage *> *cache = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        cache = [NSMutableDictionary dictionary];
    });
    NSString *key = [NSString stringWithFormat:@"%@|%@", symbol,
                     color.description ?: @""];
    @synchronized (cache) {
        UIImage *cached = cache[key];
        if (cached != nil) {
            return cached;
        }
    }
    CGSize size = CGSizeMake(29.0, 29.0);
    UIGraphicsImageRenderer *renderer =
        [[UIGraphicsImageRenderer alloc] initWithSize:size];
    UIImage *image = [renderer imageWithActions:
        ^(UIGraphicsImageRendererContext *context) {
        UIBezierPath *path = [UIBezierPath bezierPathWithRoundedRect:
            CGRectMake(0.0, 0.0, size.width, size.height) cornerRadius:6.5];
        [(color ?: [UIColor systemBlueColor]) setFill];
        [path fill];
        UIImageSymbolConfiguration *configuration =
            [UIImageSymbolConfiguration
                configurationWithPointSize:16.0
                                    weight:UIImageSymbolWeightMedium];
        UIImage *symbolImage = [[UIImage systemImageNamed:symbol
                                        withConfiguration:configuration]
            imageWithTintColor:[UIColor whiteColor]
                 renderingMode:UIImageRenderingModeAlwaysOriginal];
        if (symbolImage != nil) {
            CGSize symbolSize = symbolImage.size;
            [symbolImage drawInRect:CGRectMake(
                (size.width - symbolSize.width) / 2.0,
                (size.height - symbolSize.height) / 2.0,
                symbolSize.width, symbolSize.height)];
        }

    }];
    if (image != nil) {
        @synchronized (cache) {
            if (cache.count >= 128) [cache removeAllObjects];
            cache[key] = image;
        }
    }
    return image;
}

/// 用系统列表配置排版一行（图标 29pt、标题 17、副标题 15 次级色），
/// 间距/字号/分隔线都走系统默认，不自创配色。
static void LCNPConfigureNativeCell(UITableViewCell *cell, UIImage *image,
                                    NSString *title, NSString *subtitle) {
    @try {
        UIListContentConfiguration *configuration =
            [cell defaultContentConfiguration];
        configuration.image = image;
        configuration.imageProperties.maximumSize = CGSizeMake(29.0, 29.0);
        configuration.imageProperties.reservedLayoutSize =
            CGSizeMake(29.0, 29.0);
        configuration.imageProperties.cornerRadius = 6.5;
        configuration.imageToTextPadding = 12.0;
        configuration.text = title;
        configuration.textProperties.font = [UIFont systemFontOfSize:17.0];
        configuration.textProperties.color = [UIColor labelColor];
        configuration.secondaryText = subtitle.length > 0 ? subtitle : nil;
        configuration.secondaryTextProperties.font =
            [UIFont systemFontOfSize:15.0];
        configuration.secondaryTextProperties.color =
            [UIColor secondaryLabelColor];
        configuration.secondaryTextProperties.numberOfLines = 2;
        configuration.directionalLayoutMargins =
            NSDirectionalEdgeInsetsMake(10.0, 16.0, 10.0, 16.0);
        cell.contentConfiguration = configuration;
        // 设置卡片走清透玻璃口径：高透明底 + 细亮边，不用灰蒙蒙实底；
        // 分组圆角/分隔线仍由系统 insetGrouped 负责，保证可读。
        cell.backgroundColor = [UIColor colorWithDynamicProvider:
            ^UIColor *(UITraitCollection *traits) {
            return traits.userInterfaceStyle == UIUserInterfaceStyleDark
                ? [UIColor colorWithWhite:1.0 alpha:0.10]
                : [UIColor colorWithWhite:1.0 alpha:0.30];
        }];
    } @catch (NSException *exception) {
        cell.textLabel.text = title;
        cell.detailTextLabel.text = subtitle;
        cell.imageView.image = image;
    }
}

/// 大标题页眉（页面是子 VC、没有导航栏，用 tableHeaderView 还原 iOS 大标题排版）。
/// 三页统一的原生列表外观：系统分组背景、内嵌分组、分隔线对齐文字。
static void LCNPApplyNativeTableStyle(UITableViewController *controller,
                                      NSString *title) {
    controller.title = title;
    controller.tableView.backgroundColor =
        [UIColor systemGroupedBackgroundColor];
    controller.tableView.separatorInset = UIEdgeInsetsMake(0.0, 57.0, 0.0, 0.0);
    controller.tableView.rowHeight = UITableViewAutomaticDimension;
    controller.tableView.estimatedRowHeight = 52.0;
    // 导航栈原生标题：设置根页大标题，源/模块子页小标题+系统返回。
    controller.tableView.tableHeaderView = nil;
    controller.navigationItem.largeTitleDisplayMode =
        ([title isEqualToString:@"设置"] || ([title isEqualToString:@"源"] || [title isEqualToString:@"源页"]) || [title isEqualToString:@"模块"])
            ? UINavigationItemLargeTitleDisplayModeAlways
            : UINavigationItemLargeTitleDisplayModeNever;
    controller.tableView.sectionHeaderTopPadding = 18.0;
}

#pragma mark - 插件更新下载（进度）

/// 更新进度内容：文字与转圈同排，转圈紧跟在百分比后面，
/// 不再把转圈叠在弹窗底部压住进度文字。
@interface LCNPUpdateProgressViewController : UIViewController
@property (nonatomic, copy) NSString *text;
@property (nonatomic, strong) UILabel *label;
- (instancetype)initWithText:(NSString *)text;
@end

@implementation LCNPUpdateProgressViewController
- (instancetype)initWithText:(NSString *)text {
    self = [super initWithNibName:nil bundle:nil];
    if (self) {
        _text = [text copy];
        self.preferredContentSize = CGSizeMake(260.0, 48.0);
    }
    return self;
}
- (void)setText:(NSString *)text {
    _text = [text copy];
    self.label.text = text;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor clearColor];
    UILabel *label = [[UILabel alloc] init];
    label.text = self.text;
    label.font = [UIFont systemFontOfSize:15.0];
    label.textColor = [UIColor secondaryLabelColor];
    label.numberOfLines = 0;
    label.translatesAutoresizingMaskIntoConstraints = NO;
    [label setContentHuggingPriority:UILayoutPriorityRequired
                             forAxis:UILayoutConstraintAxisHorizontal];
    [label setContentCompressionResistancePriority:UILayoutPriorityDefaultLow
                                          forAxis:UILayoutConstraintAxisHorizontal];
    UIActivityIndicatorView *spinner = [[UIActivityIndicatorView alloc]
        initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    spinner.translatesAutoresizingMaskIntoConstraints = NO;
    [spinner setContentHuggingPriority:UILayoutPriorityRequired
                               forAxis:UILayoutConstraintAxisHorizontal];
    [spinner startAnimating];
    [self.view addSubview:label];
    [self.view addSubview:spinner];
    [NSLayoutConstraint activateConstraints:@[
        [label.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [label.topAnchor constraintEqualToAnchor:self.view.topAnchor
                                        constant:4.0],
        [label.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor
                                           constant:-4.0],
        [spinner.leadingAnchor constraintEqualToAnchor:label.trailingAnchor
                                              constant:8.0],
        [spinner.trailingAnchor
            constraintLessThanOrEqualToAnchor:self.view.trailingAnchor],
        [spinner.centerYAnchor constraintEqualToAnchor:label.centerYAnchor],
    ]];
    self.label = label;
}
@end

@interface LCNPUpdateDownloadDelegate : NSObject <NSURLSessionDownloadDelegate>
@property (nonatomic, copy) void (^progress)(int64_t received, int64_t expected);
@property (nonatomic, copy) void (^completion)(NSData *_Nullable data,
    NSInteger status, NSError *_Nullable error);
@end

@implementation LCNPUpdateDownloadDelegate
- (void)URLSession:(NSURLSession *)session
      downloadTask:(NSURLSessionDownloadTask *)downloadTask
      didWriteData:(int64_t)bytesWritten
 totalBytesWritten:(int64_t)totalBytesWritten
totalBytesExpectedToWrite:(int64_t)totalBytesExpectedToWrite {
    if (self.progress != nil) {
        dispatch_async(dispatch_get_main_queue(), ^{
            self.progress(totalBytesWritten, totalBytesExpectedToWrite);
        });
    }
}
- (void)URLSession:(NSURLSession *)session
      downloadTask:(NSURLSessionDownloadTask *)downloadTask
didFinishDownloadingToURL:(NSURL *)location {
    NSData *data = [NSData dataWithContentsOfURL:location];
    NSInteger status = [downloadTask.response
        isKindOfClass:[NSHTTPURLResponse class]]
        ? ((NSHTTPURLResponse *)downloadTask.response).statusCode : 0;
    if (self.completion != nil) self.completion(data, status, nil);
}
- (void)URLSession:(NSURLSession *)session
              task:(NSURLSessionTask *)task
didCompleteWithError:(NSError *)error {
    if (error != nil && self.completion != nil) {
        NSInteger status = [task.response
            isKindOfClass:[NSHTTPURLResponse class]]
            ? ((NSHTTPURLResponse *)task.response).statusCode : 0;
        self.completion(nil, status, error);
    }
}
@end

#pragma mark - 设置页

/// 壁纸与背景页：内置壁纸网格 + 自定义图片 + 恢复默认。
@interface LCNPWallpaperThemeViewController : UITableViewController
@end

/// 高级设置子页：宿主原生项（免 JIT 模式/多任务/杂项/JIT/存储）
/// 集中放这里，不直接平铺在设置主页。继承设置页复用同一套
/// 行定义与处理逻辑，数据与宿主同一套，不另建存储。
@interface LCNPNativeSettingsViewController : LCNPSettingsViewController
@end


#pragma mark - 多任务管理

/// 多任务管理子页：切换卡样式选择、运行中应用列表（单关）、
/// 一键退出全部。与悬浮球长按关闭全部、竖列红叉、切换卡上滑
/// 关闭共用同一套运行应用数据与关闭逻辑，不另建状态。
@interface LCNPMultitaskManageViewController : UITableViewController
@property (nonatomic, strong) NSArray<LCNPAppModel *> *runningApps;
@property (nonatomic, strong) NSTimer *refreshTimer;
@end

/// 数据管理子页：清理未用数据文件夹（与宿主同一套数据目录），
/// 应用组位置说明。不再弹回 LC 原生设置。
@interface LCNPJITLessDiagnoseViewController : UITableViewController
@property (nonatomic, strong) NSMutableArray<NSArray *> *infoRows;
@property (nonatomic, strong) NSMutableArray<NSArray *> *certRows;
@property (nonatomic, assign) BOOL testing;
@end

@interface LCNPDataManageViewController : UITableViewController
@property (nonatomic, strong) NSArray<NSDictionary *> *unusedFolders;
@property (nonatomic, assign) BOOL loading;
@property (nonatomic, assign) BOOL busy;
@end

@implementation LCNPMultitaskManageViewController

- (instancetype)init {
    return [super initWithStyle:UITableViewStyleInsetGrouped];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"多任务管理";
    [self reloadRunningApps];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self reloadRunningApps];
    // 停留页面期间应用退出/启动也要反映：可见时 3 秒刷一次。
    [self.refreshTimer invalidate];
    __weak typeof(self) weakSelf = self;
    self.refreshTimer = [NSTimer
        scheduledTimerWithTimeInterval:3.0 repeats:YES
        block:^(NSTimer *timer) { [weakSelf reloadRunningApps]; }];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self.refreshTimer invalidate];
    self.refreshTimer = nil;
}

- (void)reloadRunningApps {
    self.runningApps =
        [[LCNPGuestManager sharedManager] floatingDockRunningApps] ?: @[];
    [self.tableView reloadData];
}

- (NSInteger)currentCardStyle {
    @try {
        NSArray<NSUserDefaults *> *allDefaults =
            @[[LCNPEnv pluginDefaults],
              [NSUserDefaults standardUserDefaults]];
        for (NSUserDefaults *defaults in allDefaults) {
            id value = [defaults objectForKey:@"LCNP.switcher.cardStyle"];
            if ([value isKindOfClass:[NSNumber class]]) {
                NSInteger style = [value integerValue];
                if (style == 2) {
                    // 波浪堆叠已去掉：旧存值迁移回原生堆叠。
                    for (NSUserDefaults *each in allDefaults) {
                        [each setInteger:0
                                  forKey:@"LCNP.switcher.cardStyle"];
                        [each synchronize];
                    }
                    return 0;
                }
                return (style == 1) ? 1 : 0;
            }
        }
    } @catch (NSException *exception) {}
    return 0;
}

- (NSString *)nameForCardStyle:(NSInteger)style {
    if (style == 1) return @"平铺展开";
    return @"原生堆叠";
}

- (void)setCardStyle:(NSInteger)style {
    @try {
        for (NSUserDefaults *defaults in
             @[[LCNPEnv pluginDefaults],
               [NSUserDefaults standardUserDefaults]]) {
            [defaults setInteger:style forKey:@"LCNP.switcher.cardStyle"];
            [defaults synchronize];
        }
    } @catch (NSException *exception) {}
    [self.tableView reloadData];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 3;
}

- (NSString *)tableView:(UITableView *)tableView
titleForHeaderInSection:(NSInteger)section {
    if (section == 0) return @"切换卡样式";
    if (section == 1) return @"运行中应用";
    return nil;
}

- (NSString *)tableView:(UITableView *)tableView
titleForFooterInSection:(NSInteger)section {
    if (section == 0) {
        return @"双击悬浮球打开切换卡时生效，两套点卡展开、上滑关闭一致。";
    }
    if (section == 1 && self.runningApps.count == 0) {
        return @"没有运行中的应用。";
    }
    return nil;
}

- (NSInteger)tableView:(UITableView *)tableView
 numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return 1;
    if (section == 1) return MAX(1, (NSInteger)self.runningApps.count);
    return 1;
}

- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = LCNPCell(tableView, @"LCNPMultitaskCell",
                                     UITableViewCellStyleSubtitle);
    cell.accessoryView = nil;
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    [[cell.contentView viewWithTag:9200] removeFromSuperview];
    if (indexPath.section == 0) {
        LCNPConfigureNativeCell(cell,
            LCNPSymbolSquareImage(@"rectangle.stack.fill",
                [UIColor systemIndigoColor]),
            @"切换卡样式", [self nameForCardStyle:[self currentCardStyle]]);
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        return cell;
    }
    if (indexPath.section == 1) {
        if (self.runningApps.count == 0) {
            LCNPConfigureNativeCell(cell,
                LCNPSymbolSquareImage(@"moon.zzz.fill",
                    [UIColor systemGrayColor]),
                @"暂无运行中的应用", nil);
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            return cell;
        }
        LCNPAppModel *app = self.runningApps[indexPath.row];
        UIImage *icon = [app cachedIconImage] ?: [app iconImage]
            ?: [app placeholderIconImage];
        LCNPConfigureNativeCell(cell, icon,
            app.effectiveDisplayName ?: @"应用", @"运行中");
        UIButton *closeButton = [UIButton buttonWithType:UIButtonTypeSystem];
        UIImageSymbolConfiguration *config = [UIImageSymbolConfiguration
            configurationWithPointSize:20.0
                                weight:UIImageSymbolWeightRegular];
        [closeButton setImage:
            [UIImage systemImageNamed:@"xmark.circle.fill"
                    withConfiguration:config]
                     forState:UIControlStateNormal];
        closeButton.tintColor = [UIColor systemRedColor];
        closeButton.frame = CGRectMake(0, 0, 36.0, 36.0);
        closeButton.tag = indexPath.row;
        closeButton.accessibilityLabel = [NSString stringWithFormat:
            @"关闭%@", app.effectiveDisplayName ?: @"应用"];
        [closeButton addTarget:self action:@selector(handleCloseApp:)
              forControlEvents:UIControlEventTouchUpInside];
        cell.accessoryView = closeButton;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        return cell;
    }
    LCNPConfigureNativeCell(cell,
        LCNPSymbolSquareImage(@"xmark.circle.fill",
            [UIColor systemRedColor]),
        @"一键退出全部", @"关闭全部运行中的应用并回桌面");
    if (self.runningApps.count == 0) {
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    }
    return cell;
}

- (void)handleCloseApp:(UIButton *)sender {
    if (sender.tag < 0 ||
        sender.tag >= (NSInteger)self.runningApps.count) {
        return;
    }
    LCNPAppModel *app = self.runningApps[sender.tag];
    __weak typeof(self) weakSelf = self;
    [[LCNPGuestManager sharedManager] closeFloatingDockApp:app
        completion:^{
            [weakSelf reloadRunningApps];
        }];
}

- (void)tableView:(UITableView *)tableView
didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section == 0) {
        UIAlertController *sheet = [UIAlertController
            alertControllerWithTitle:@"切换卡样式" message:nil
                      preferredStyle:UIAlertControllerStyleActionSheet];
        __weak typeof(self) weakSelf = self;
        for (NSNumber *value in @[@0, @1]) {
            NSInteger style = value.integerValue;
            NSString *title = [self nameForCardStyle:style];
            if ([self currentCardStyle] == style) {
                title = [@"✓ " stringByAppendingString:title];
            }
            [sheet addAction:[UIAlertAction actionWithTitle:title
                style:UIAlertActionStyleDefault
                handler:^(UIAlertAction *action) {
                    [weakSelf setCardStyle:style];
                }]];
        }
        [sheet addAction:[UIAlertAction actionWithTitle:@"取消"
            style:UIAlertActionStyleCancel handler:nil]];
        sheet.popoverPresentationController.sourceView = tableView;
        sheet.popoverPresentationController.sourceRect =
            [tableView rectForRowAtIndexPath:indexPath];
        [self presentViewController:sheet animated:YES completion:nil];
        return;
    }
    if (indexPath.section == 2 && self.runningApps.count > 0) {
        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:@"一键退出全部"
                message:@"关闭全部运行中的应用并回桌面？"
                preferredStyle:UIAlertControllerStyleAlert];
        __weak typeof(self) weakSelf = self;
        [alert addAction:[UIAlertAction actionWithTitle:@"取消"
            style:UIAlertActionStyleCancel handler:nil]];
        [alert addAction:[UIAlertAction actionWithTitle:@"退出全部"
            style:UIAlertActionStyleDestructive
            handler:^(UIAlertAction *action) {
                [[LCNPGuestManager sharedManager]
                    closeAllGuestsAndReturnDesktop];
                [weakSelf reloadRunningApps];
                // 客体未必已关完：延迟复查两次，列表跟上真实状态。
                for (NSNumber *delay in @[@1.0, @2.5]) {
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                        (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                        dispatch_get_main_queue(), ^{
                        [weakSelf reloadRunningApps];
                    });
                }
            }]];
        [self presentViewController:alert animated:YES completion:nil];
    }
}

@end



#pragma mark - GitHub 代理（加速列表/测速/手动选）

/// 当前代理副标题：域名 · 实测速度/延迟（未测速只显域名）。
static NSString *LCNPGitHubProxyCurrentDetail(void) {
    if (!LCNPGitHubProxyEnabled()) return @"已关闭，GitHub 下载直连";
    NSString *current = LCNPGitHubProxyCurrentBase();
    for (NSDictionary *entry in LCNPGitHubProxyList()) {
        if (![entry[@"base"] isEqualToString:current]) continue;
        if ([entry[@"hasMeasured"] boolValue] &&
            [entry[@"measuredOK"] boolValue]) {
            return [NSString stringWithFormat:@"%@ · %.0f KB/s · %.0f ms",
                entry[@"label"],
                [entry[@"measuredSpeed"] doubleValue],
                [entry[@"measuredLatency"] doubleValue]];
        }
        return [NSString stringWithFormat:@"%@ · 未测速",
            entry[@"label"]];
    }
    return @"点按查看代理列表";
}

@interface LCNPGitHubProxyViewController : UITableViewController
@property (nonatomic, strong) NSArray<NSDictionary *> *proxies;
/// 正在测的代理 base 集合（行上显转圈+测速中）。
@property (nonatomic, strong) NSMutableSet<NSString *> *testingBases;
/// 本轮测完的逐行结果文案（测速中不重排，测完统一排序）。
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *>
    *testDetails;
@property (nonatomic, assign) BOOL loadingList;
@property (nonatomic, assign) BOOL listFailed;
/// 本页测速进行中（暂不可用含测速中一律不显示，见 visibleProxies）。
@property (nonatomic, assign) BOOL speedTesting;
@end

@implementation LCNPGitHubProxyViewController

- (instancetype)init {
    return [super initWithStyle:UITableViewStyleInsetGrouped];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    LCNPApplyNativeTableStyle(self, @"GitHub 代理");
    [self lcnp_installEdgeSwipeBackWithTarget:nil action:NULL];
    UIBarButtonItem *test = [[UIBarButtonItem alloc]
        initWithTitle:@"测速" style:UIBarButtonItemStylePlain
               target:self action:@selector(handleSpeedTest)];
    self.navigationItem.rightBarButtonItem = test;
    self.proxies = LCNPGitHubProxyList();
    self.testingBases = [NSMutableSet set];
    self.testDetails = [NSMutableDictionary dictionary];
    // 进页强制拉远程全列表（几十条），不再吃失败节流只显兜底几条。
    self.loadingList = YES;
    __weak typeof(self) weakSelf = self;
    LCNPGitHubProxyRefreshList(YES, ^(BOOL updated) {
        weakSelf.loadingList = NO;
        weakSelf.listFailed = !updated;
        if (!LCNPGitHubProxySpeedTesting()) {
            weakSelf.proxies = LCNPGitHubProxyList();
        }
        [weakSelf.tableView reloadData];
    });
    // 不进页自动全量测速（几十条并发探活耗电发热）：点右上角
    // 「测速」手动触发；列表先显上次测速结果排序。
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    if (!LCNPGitHubProxySpeedTesting()) {
        self.proxies = LCNPGitHubProxyList();
    }
    [self.tableView reloadData];
}

/// 显示用列表：暂不可用的代理不显示（底层全列表不变，
/// 下载轮换照旧；下次进页复测，恢复可用自动回来）。
/// 上轮已测不可用的进页即隐藏——测速中也一样，不等本轮
/// 复测到它才藏（不可用排最后复测，放行会整轮测速都露着）；
/// 本轮复测转可用的凭 testDetails 立即回来显示，
/// 本轮新测出不可用的随即隐藏。未测过的照常显示。
- (NSArray<NSDictionary *> *)visibleProxies {
    NSMutableArray<NSDictionary *> *visible =
        [NSMutableArray array];
    for (NSDictionary *entry in self.proxies) {
        NSString *detail = self.testDetails[entry[@"base"]];
        if ([detail isEqualToString:@"暂不可用"]) continue;
        if (detail == nil &&
            [entry[@"hasMeasured"] boolValue] &&
            ![entry[@"measuredOK"] boolValue]) {
            continue;
        }
        [visible addObject:entry];
    }
    return visible;
}

- (void)handleSpeedTest {
    if (LCNPGitHubProxySpeedTesting()) return;
    self.speedTesting = YES;
    __weak typeof(self) weakSelf = self;
    [self.testingBases removeAllObjects];
    [self.testDetails removeAllObjects];
    self.navigationItem.rightBarButtonItem.title = @"测速中…";
    self.navigationItem.rightBarButtonItem.enabled = NO;
    // 逐个回调：开始测的行转圈显测速中，测完即显速度/暂不可用，
    // 标题进度 n/total 实时走；测速中保持行序不动，测完统一排序。
    LCNPGitHubProxySpeedTest(
        ^(NSInteger done, NSInteger total, NSString *base,
          BOOL testing, BOOL ok, double speedKBs, double latencyMs) {
            weakSelf.navigationItem.rightBarButtonItem.title =
                [NSString stringWithFormat:@"测速 %ld/%ld",
                    (long)done, (long)total];
            if (testing) {
                [weakSelf.testingBases addObject:base];
            } else {
                [weakSelf.testingBases removeObject:base];
                weakSelf.testDetails[base] = ok
                    ? [NSString stringWithFormat:@"%.0f KB/s · %.0f ms",
                          speedKBs, latencyMs]
                    : @"暂不可用";
                // 测速前强制拉到的全列表同步进来（行序测完再排）。
                if (weakSelf.proxies.count < (NSUInteger)total) {
                    weakSelf.proxies = LCNPGitHubProxyList();
                }
            }
            [weakSelf.tableView reloadData];
        },
        ^{
            weakSelf.speedTesting = NO;
            weakSelf.navigationItem.rightBarButtonItem.title = @"测速";
            weakSelf.navigationItem.rightBarButtonItem.enabled = YES;
            [weakSelf.testingBases removeAllObjects];
            weakSelf.proxies = LCNPGitHubProxyList();
            [weakSelf.tableView reloadData];
        });
}

- (void)handleAutoRotate:(UISwitch *)sender {
    LCNPGitHubProxySetAutoRotate(sender.on);
    self.proxies = LCNPGitHubProxyList();
    [self.tableView reloadData];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 2;
}

- (NSString *)tableView:(UITableView *)tableView
titleForFooterInSection:(NSInteger)section {
    if (section == 0) {
        return @"手动选择代理后，自动轮换会关闭。下载失败或速度"
               @"低于 200 KB/s 时，按测速顺序自动换下一个，"
               @"最后直连。只对 GitHub 下载生效。";
    }
    if (self.loadingList) return @"正在拉取远程代理列表…";
    if (self.listFailed) {
        return @"远程列表拉取失败，先显示内置全量代理；测速照常进行。";
    }
    return [NSString stringWithFormat:@"共 %ld 条代理，点右上角测速后按速度排序。",
        (long)[self visibleProxies].count];
}

- (NSString *)tableView:(UITableView *)tableView
titleForHeaderInSection:(NSInteger)section {
    if (section != 1) return nil;
    return [NSString stringWithFormat:@"代理 · %ld 条",
        (long)[self visibleProxies].count];
}

- (NSInteger)tableView:(UITableView *)tableView
 numberOfRowsInSection:(NSInteger)section {
    return section == 0 ? 1 : (NSInteger)[self visibleProxies].count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = LCNPCell(tableView, @"LCNPGHProxyCell",
                                     UITableViewCellStyleSubtitle);
    cell.accessoryView = nil;
    cell.accessoryType = UITableViewCellAccessoryNone;
    if (indexPath.section == 0) {
        LCNPConfigureNativeCell(cell,
            LCNPSymbolSquareImage(@"arrow.triangle.2.circlepath",
                [UIColor systemGreenColor]),
            @"自动轮换", nil);
        UISwitch *toggle = [[UISwitch alloc] init];
        toggle.on = LCNPGitHubProxyAutoRotate();
        [toggle addTarget:self action:@selector(handleAutoRotate:)
            forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = toggle;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        return cell;
    }
    NSDictionary *entry = [self visibleProxies][indexPath.row];
    NSString *detail = nil;
    BOOL testing = [self.testingBases containsObject:entry[@"base"]];
    if (testing) {
        detail = @"测速中…";
    } else if (self.testDetails[entry[@"base"]] != nil) {
        detail = self.testDetails[entry[@"base"]];
    } else if ([entry[@"hasMeasured"] boolValue]) {
        detail = [entry[@"measuredOK"] boolValue]
            ? [NSString stringWithFormat:@"%.0f KB/s · %.0f ms",
                [entry[@"measuredSpeed"] doubleValue],
                [entry[@"measuredLatency"] doubleValue]]
            : @"暂不可用";
    } else if ([entry[@"publishedSpeed"] doubleValue] > 0) {
        detail = [NSString stringWithFormat:@"公布 %.1f MB/s · 未测速",
            [entry[@"publishedSpeed"] doubleValue]];
    } else {
        detail = @"未测速";
    }
    LCNPConfigureNativeCell(cell,
        LCNPSymbolSquareImage(@"network",
            [UIColor systemBlueColor]),
        entry[@"label"], detail);
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    if (testing) {
        UIActivityIndicatorView *spinner = [[UIActivityIndicatorView alloc]
            initWithActivityIndicatorStyle:
                UIActivityIndicatorViewStyleMedium];
        [spinner startAnimating];
        cell.accessoryView = spinner;
    } else if ([entry[@"base"] isEqualToString:
            LCNPGitHubProxyCurrentBase()]) {
        cell.accessoryType = UITableViewCellAccessoryCheckmark;
    }
    return cell;
}

- (void)tableView:(UITableView *)tableView
didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section != 1) return;
    NSDictionary *entry = [self visibleProxies][indexPath.row];
    // 手动选代理：记住选择，自动轮换随之关闭。
    LCNPGitHubProxySelectBase(entry[@"base"]);
    self.proxies = LCNPGitHubProxyList();
    [self.tableView reloadData];
}

@end

@interface LCNPSettingsViewController () <UIDocumentPickerDelegate>
@property (nonatomic, assign) BOOL checkingUpdate;
@property (nonatomic, assign) BOOL installingUpdate;
@property (nonatomic, strong) NSDictionary *latestUpdateInfo;
@property (nonatomic, strong) NSDictionary *previousUpdateInfo;
@property (nonatomic, strong) NSURLSession *updateDownloadSession;
/// 上一版本列表：只在成功拿到列表后记 attempted；
/// 失败可重试，inFlight 防重复拉，failed 区分文案。
@property (nonatomic, assign) BOOL previousUpdateFetchAttempted;
@property (nonatomic, assign) BOOL previousUpdateFetchInFlight;
@property (nonatomic, assign) BOOL previousUpdateFetchFailed;
/// 桌面自动检测时承接更新弹窗的桌面控制器（设置页未上屏时用）。
@property (nonatomic, weak) UIViewController *updatePresenter;
/// 自动检测发现新版但桌面正被更新内容弹窗等占用时，待弹窗标记。
@property (nonatomic, assign) BOOL pendingAutoUpdateAlert;
@property (nonatomic, assign) NSUInteger pendingAutoUpdateAlertAttempts;
/// YES 时本页是「原生设置」子页（原生项集中承载），
/// NO 时是设置主页（只放插件自己的项 + 原生设置入口）。
@property (nonatomic, assign) BOOL lcnp_nativeSubpage;
/// 「存储」区清除缓存行状态（原生设置子页）。
@property (nonatomic, copy) NSString *cacheDetailText;
@property (nonatomic, assign) BOOL cacheBusy;
/// 证书区状态文案（读宿主同一份证书数据，后台解析到期时间）。
@property (nonatomic, copy) NSString *certificateDetailText;
@property (nonatomic, assign) BOOL certificateImported;
- (NSIndexPath *)lcnp_mappedIndexPath:(NSIndexPath *)indexPath;
- (void)refreshCertificateStatus;
- (void)beginCertificateImport;
- (void)confirmRemoveCertificate;
- (void)refreshCertificateFromSideStore;
- (void)openJITLessDiagnose;
- (NSUserDefaults *)lcnp_appGroupDefaults;
- (NSString *)lcnp_jitEnablerName:(NSInteger)type;
- (void)chooseJITEnabler;
- (void)editJITTextForKey:(NSString *)key title:(NSString *)title;
- (void)confirmCleanKeychain;
- (void)copyAppGroupPath;
- (NSArray<NSString *> *)updateRows;
- (BOOL)autoCheckUpdateEnabled;
- (NSString *)skippedUpdateVersion;
- (void)checkPluginUpdateManual:(BOOL)manual;
- (void)presentPluginUpdateAlert;
- (void)presentPendingAutoUpdateAlertWhenAvailable;
- (UIViewController *)lcnp_effectiveUpdatePresenter;
- (void)lcnp_reloadUpdateTableIfLoaded;
/// 旧版备份目录 Documents/LC-iOSNative/backup（不散在
/// LC-iOSNative 根目录）；旧位置兼容迁移、还原读本地备份。
- (NSString *)lcnp_backupDirectoryPath;
- (void)lcnp_migrateLegacyBackups;
- (NSData *)lcnp_localBackupDataForVersion:(NSString *)version;
- (BOOL)dataIsArm64Dylib:(NSData *)data;
- (NSURL *)installedPluginURL;
- (void)replacePluginWithData:(NSData *)data
                  destination:(NSURL *)destination
                         info:(NSDictionary *)info
                    restoring:(BOOL)restoring;
@end


@interface LCNPSettingsViewController (LCNPMergedNativeSettings)
- (NSUserDefaults *)defaultsForStore:(NSString *)store;
- (void)setValue:(id)value forRow:(NSDictionary *)row;
- (NSArray<NSDictionary *> *)nativeSections;
- (void)refreshCacheSize;
- (void)confirmClearCache;
- (UITableViewCell *)lcnp_nativeCellForTableView:(UITableView *)tableView
                                   nativeSection:(NSInteger)nativeSection
                                             row:(NSInteger)row;
@end

// 证书到期：SecCertificateCopyValues 是 macOS API，iOS 不可用；
// 改读证书 DER，解析 Validity 第二个时间（UTCTime/GeneralizedTime）。
static NSDate *LCNPParseCertificateExpiry(SecCertificateRef cert) {
    if (cert == NULL) return nil;
    NSData *der = (__bridge_transfer NSData *)SecCertificateCopyData(cert);
    const unsigned char *bytes = der.bytes;
    NSUInteger len = der.length;
    NSMutableArray<NSDate *> *times = [NSMutableArray array];
    NSDateFormatter *utc = [[NSDateFormatter alloc] init];
    utc.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    utc.timeZone = [NSTimeZone timeZoneWithAbbreviation:@"GMT"];
    utc.dateFormat = @"yyMMddHHmmss'Z'";
    NSDateFormatter *gen = [[NSDateFormatter alloc] init];
    gen.locale = utc.locale; gen.timeZone = utc.timeZone;
    gen.dateFormat = @"yyyyMMddHHmmss'Z'";
    for (NSUInteger i = 0; i + 2 < len; i++) {
        unsigned char tag = bytes[i];
        if (tag != 0x17 && tag != 0x18) continue;
        NSUInteger tlen = bytes[i + 1];
        if (tlen == 0 || tlen > 20 || i + 2 + tlen > len) continue;
        NSString *text = [[NSString alloc] initWithBytes:bytes + i + 2
            length:tlen encoding:NSASCIIStringEncoding];
        if (![text hasSuffix:@"Z"]) continue;
        NSDate *date = [(tag == 0x17 ? utc : gen) dateFromString:text];
        if (date != nil) {
            [times addObject:date];
            if (times.count >= 2) break;
            i += 1 + tlen;
        }
    }
    return times.count >= 2 ? times[1] : nil;
}


#pragma mark - 免 JIT 模式诊断（照原生字段，宿主同一套数据）

@implementation LCNPJITLessDiagnoseViewController

- (instancetype)init {
    return [super initWithStyle:UITableViewStyleInsetGrouped];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"免 JIT 模式诊断";
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc]
            initWithBarButtonSystemItem:UIBarButtonSystemItemRefresh
                                 target:self
                                 action:@selector(reloadDiagnose)];
    [self reloadDiagnose];
}

- (id)lcnp_hostValue:(NSString *)className selector:(NSString *)name {
    @try {
        Class cls = NSClassFromString(className);
        SEL sel = NSSelectorFromString(name);
        if (LCNPClassMethodSignatureMatches(cls, sel, "@@:")) {
            return ((id (*)(id, SEL))objc_msgSend)((id)cls, sel);
        }
    } @catch (NSException *exception) {}
    return nil;
}

- (void)reloadDiagnose {
    NSString *bundleId = [NSBundle mainBundle].bundleIdentifier
        ?: @"未知";
    NSString *groupId = [self lcnp_hostValue:@"LCSharedUtils"
                                    selector:@"appGroupID"];
    BOOL groupAccessible =
        [self lcnp_hostValue:@"LCSharedUtils"
                    selector:@"appGroupPath"] != nil;
    NSString *storeName = [self lcnp_hostValue:@"LCUtils"
                                      selector:@"getStoreName"]
        ?: @"未知";
    NSString *teamId = [self lcnp_hostValue:@"LCSharedUtils"
                                   selector:@"teamIdentifier"];
    NSData *certData = [self lcnp_hostValue:@"LCUtils"
                                   selector:@"certificateData"];
    NSString *password = [self lcnp_hostValue:@"LCSharedUtils"
                                     selector:@"certificatePassword"];
    id updateDate = [[LCNPEnv pluginDefaults]
        objectForKey:@"LCCertificateUpdateDate"];
    NSString *updateText = @"未知";
    if ([updateDate isKindOfClass:[NSDate class]]) {
        NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
        formatter.dateStyle = NSDateFormatterShortStyle;
        formatter.timeStyle = NSDateFormatterMediumStyle;
        updateText = [formatter stringFromDate:updateDate];
    }
    self.infoRows = [NSMutableArray arrayWithArray:@[
        @[@"Bundle ID", bundleId, @(-1)],
        @[@"应用组 ID", groupId.length > 0 ? groupId : @"未知",
          @(groupId.length > 0 ? 1 : 0)],
        @[@"应用组可访问", groupAccessible ? @"是" : @"否",
          @(groupAccessible ? 1 : 0)],
        @[@"商店", storeName, @(-1)],
    ]];
    self.certRows = [NSMutableArray arrayWithArray:@[
        @[@"证书数据", certData.length > 0 ? @"有" : @"无",
          @(certData.length > 0 ? 1 : 0)],
        @[@"证书密码", password != nil ? @"有" : @"无",
          @(password != nil ? 1 : 0)],
        @[@"证书更新时间", updateText,
          @([updateDate isKindOfClass:[NSDate class]] ? 1 : 0)],
        @[@"证书 Team ID", @"检查中…", @(-1)],
        @[@"证书状态", @"检查中…", @(-1)],
        @[@"证书有效期至", @"未知", @(-1)],
    ]];
    [self.tableView reloadData];
    if (certData.length == 0) {
        self.certRows[3] = @[@"证书 Team ID", @"未知", @(0)];
        self.certRows[4] = @[@"证书状态", @"未知", @(0)];
        [self.tableView reloadData];
        return;
    }
    // 宿主 validateCertificate：状态/到期/OU 与原生诊断同一接口。
    __weak typeof(self) weakSelf = self;
    @try {
        Class utils = NSClassFromString(@"LCUtils");
        SEL sel = NSSelectorFromString(
            @"validateCertificateWithCompletionHandler:");
        if (![utils respondsToSelector:sel]) return;
        void (^handler)(int, NSDate *, NSString *, NSError *) =
            ^(int status, NSDate *expiry, NSString *ou,
              NSError *error) {
            dispatch_async(dispatch_get_main_queue(), ^{
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (strongSelf == nil) return;
                BOOL teamOK = ou.length > 0 &&
                    [ou isEqualToString:teamId];
                strongSelf.certRows[3] = @[@"证书 Team ID",
                    ou.length > 0 ? ou : @"未知", @(teamOK ? 1 : 0)];
                strongSelf.certRows[4] = @[@"证书状态",
                    status == 0 ? @"有效"
                        : (status == 1 ? @"已吊销" : @"未知"),
                    @(status == 0 ? 1 : 0)];
                NSString *expiryText = @"未知";
                if (expiry != nil) {
                    NSDateFormatter *formatter =
                        [[NSDateFormatter alloc] init];
                    formatter.dateStyle = NSDateFormatterShortStyle;
                    formatter.timeStyle = NSDateFormatterMediumStyle;
                    expiryText = [formatter stringFromDate:expiry];
                }
                strongSelf.certRows[5] = @[@"证书有效期至",
                    expiryText, @(status == 0 ? 1 : 0)];
                [strongSelf.tableView reloadData];
            });
        };
        ((void (*)(id, SEL, id))objc_msgSend)(
            (id)utils, sel, handler);
    } @catch (NSException *exception) {}
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 3;
}

- (NSInteger)tableView:(UITableView *)tableView
 numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return (NSInteger)self.infoRows.count;
    if (section == 1) return (NSInteger)self.certRows.count;
    return 2;
}

- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = LCNPCell(tableView, @"LCNPJITLessCell",
                                     UITableViewCellStyleValue1);
    cell.accessoryType = UITableViewCellAccessoryNone;
    if (indexPath.section == 2) {
        cell.textLabel.text = indexPath.row == 0
            ? (self.testing ? @"测试中…" : @"测试免 JIT 模式")
            : @"获取帮助";
        cell.detailTextLabel.text = nil;
        cell.textLabel.textColor = [UIColor systemBlueColor];
        cell.selectionStyle = self.testing && indexPath.row == 0
            ? UITableViewCellSelectionStyleNone
            : UITableViewCellSelectionStyleDefault;
        return cell;
    }
    NSArray *row = indexPath.section == 0
        ? self.infoRows[indexPath.row]
        : self.certRows[indexPath.row];
    cell.textLabel.text = row[0];
    cell.textLabel.textColor = [UIColor labelColor];
    cell.detailTextLabel.text = row[1];
    NSInteger good = [row[2] integerValue];
    cell.detailTextLabel.textColor = good > 0
        ? [UIColor systemGreenColor]
        : (good == 0 ? [UIColor systemRedColor]
                     : [UIColor secondaryLabelColor]);
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    return cell;
}

- (void)tableView:(UITableView *)tableView
didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section != 2) return;
    if (indexPath.row == 1) {
        [[UIApplication sharedApplication]
            openURL:[NSURL URLWithString:
                @"https://livecontainer.github.io/docs/faq/"
                 "jit-less-mode-setup"]
            options:@{} completionHandler:nil];
        return;
    }
    if (self.testing) return;
    NSData *certData = [self lcnp_hostValue:@"LCUtils"
                                   selector:@"certificateData"];
    if (certData.length == 0) {
        LCNPShowAlert(self, @"测试免 JIT 模式",
            @"证书未导入，请先刷新来自 SideStore 的证书。");
        return;
    }
    self.testing = YES;
    [self.tableView reloadData];
    __weak typeof(self) weakSelf = self;
    @try {
        Class utils = NSClassFromString(@"LCUtils");
        SEL sel = NSSelectorFromString(
            @"validateJITLessSetupWithCompletionHandler:");
        if (![utils respondsToSelector:sel]) {
            self.testing = NO;
            [self.tableView reloadData];
            LCNPShowAlert(self, @"测试免 JIT 模式",
                @"当前 LC 没有免 JIT 测试接口，请回原生设置诊断。");
            return;
        }
        void (^handler)(BOOL, NSError *) =
            ^(BOOL success, NSError *error) {
            dispatch_async(dispatch_get_main_queue(), ^{
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (strongSelf == nil) return;
                strongSelf.testing = NO;
                [strongSelf.tableView reloadData];
                if (success) {
                    LCNPShowAlert(strongSelf, @"测试免 JIT 模式",
                        @"免 JIT 模式设置成功。");
                } else {
                    LCNPShowAlert(strongSelf, @"测试免 JIT 模式",
                        [NSString stringWithFormat:
                            @"测试失败，请刷新 SideStore 证书后重试。"
                            @"\n%@", error.localizedDescription ?: @""]);
                }
            });
        };
        ((void (*)(id, SEL, id))objc_msgSend)(
            (id)utils, sel, handler);
    } @catch (NSException *exception) {
        self.testing = NO;
        [self.tableView reloadData];
    }
}

@end

@implementation LCNPSettingsViewController

- (instancetype)init {
    return [super initWithStyle:UITableViewStyleInsetGrouped];
}

// 后台保活 / Dock / 搜索原来样式，一行一个整行：
// 图标+名字+副标题+开关。存值键与语义不变，即时生效。
// 长按后台保活行进时长/省电设置。
- (UITableViewCell *)lcnp_switchCell:(UITableViewCell *)cell
                               index:(NSInteger)index {
    NSArray *items = @[
        @{@"title": @"后台保活", @"symbol": @"bolt.heart.fill",
          @"color": [UIColor systemGreenColor],
          @"detail": @"长按设置时长与省电保护",
          @"on": @([LCNPSettings backgroundKeepAliveEnabled])},
        @{@"title": @"Dock", @"symbol": @"dock.rectangle",
          @"color": [UIColor systemTealColor],
          @"detail": @"桌面底部玻璃 Dock",
          @"on": @([LCNPSettings dockEnabled])},
        @{@"title": @"搜索", @"symbol": @"magnifyingglass",
          @"color": [UIColor systemGrayColor],
          @"detail": @"桌面搜索入口",
          @"on": @([LCNPSettings searchEnabled])},
    ];
    NSDictionary *item = items[index];
    LCNPConfigureNativeCell(cell,
        LCNPSymbolSquareImage(item[@"symbol"], item[@"color"]),
        item[@"title"], item[@"detail"]);
    UISwitch *toggle = [[UISwitch alloc] init];
    toggle.on = [item[@"on"] boolValue];
    toggle.tag = index;
    [toggle addTarget:self action:@selector(handleFunctionSwitch:)
        forControlEvents:UIControlEventValueChanged];
    cell.accessoryView = toggle;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    if (index == 0) {
        UILongPressGestureRecognizer *longPress =
            [[UILongPressGestureRecognizer alloc] initWithTarget:self
                action:@selector(handleKeepAliveLongPress:)];
        [cell.contentView addGestureRecognizer:longPress];
    }
    return cell;
}

- (void)handleFunctionSwitch:(UISwitch *)sender {
    @try {
        if (sender.tag == 0) {
            [LCNPSettings setBackgroundKeepAliveEnabled:sender.on];
            [LCNPGuestManager syncBackgroundKeepAlive];
        } else if (sender.tag == 1) {
            [LCNPSettings setDockEnabled:sender.on];
        } else {
            [LCNPSettings setSearchEnabled:sender.on];
        }
        [[LCNPDesktopManager sharedManager] applyModuleSettings];
    } @catch (NSException *exception) {}
}

- (void)handleGitHubProxySwitch:(UISwitch *)sender {
    LCNPGitHubProxySetEnabled(sender.on);
    [self.tableView reloadData];
}

- (void)handleKeepAliveLongPress:
    (UILongPressGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateBegan) return;
    LCNPKeepAliveSettingsViewController *keepAlive =
        [[LCNPKeepAliveSettingsViewController alloc] init];
    [self.navigationController pushViewController:keepAlive
                                         animated:YES];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    if (self.lcnp_nativeSubpage) {
        LCNPApplyNativeTableStyle(self, @"高级设置");
    } else {
        LCNPApplyNativeTableStyle(self, @"设置");
    }
    [self lcnp_installEdgeSwipeBackWithTarget:self
                                       action:@selector(handleBackToDesktop)];
    UIBarButtonItem *back = [[UIBarButtonItem alloc]
        initWithTitle:@"桌面" style:UIBarButtonItemStylePlain
               target:self action:@selector(handleBackToDesktop)];
    back.image = [UIImage systemImageNamed:@"chevron.backward"];

    // 原生设置子页用系统返回按钮回设置主页，不挂「桌面」按钮。
    self.navigationItem.leftBarButtonItem =
        self.lcnp_nativeSubpage ? nil : back;
    // 自动检查更新改到桌面默认打开时触发（见
    // lcnp_autoCheckPluginUpdateFromViewController:），
    // 打开设置不再触发；手动检查始终可用。
    if (!self.lcnp_nativeSubpage) [self refreshPreviousUpdateInfo];
    // 存储区清除缓存行：进原生设置子页即后台统计可清大小。
    [self refreshCacheSize];
    // 证书区：进原生设置子页即读宿主证书状态与到期时间。
    [self refreshCertificateStatus];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // 子页返回刷新副标题（当前代理/壁纸/布局等状态行）。
    [self.tableView reloadData];
}

- (void)handleBackToDesktop {
    if (self.onBackToDesktop != nil) self.onBackToDesktop();
}

- (void)lcnp_refreshPage {
    [self.tableView reloadData];
    // 页面复用时存储区可清大小也跟着刷新。
    if (!self.cacheBusy) [self refreshCacheSize];
    [self refreshCertificateStatus];
}

- (void)lcnp_reloadUpdateTableIfLoaded {
    // 桌面自动检测时设置页可能还没加载：别为刷新一行
    // 把设置页整页拉起来（还会连带拉上一版本信息）。
    if ([self isViewLoaded]) [self.tableView reloadData];
}

- (UIViewController *)lcnp_effectiveUpdatePresenter {
    BOOL settingsVisible = [self isViewLoaded] &&
        self.view.window != nil && !self.view.window.hidden &&
        !self.view.hidden && !self.navigationController.view.hidden;
    if (settingsVisible) return self;
    return self.updatePresenter ?: self;
}

/// 设置页未上屏（桌面自动检测）时，更新弹窗/进度/失败提示
/// 改从桌面呈现；设置页上屏时照常从设置页呈现。
- (void)presentViewController:(UIViewController *)viewControllerToPresent
                     animated:(BOOL)flag
                   completion:(void (^)(void))completion {
    UIViewController *presenter = [self lcnp_effectiveUpdatePresenter];
    if (presenter != self) {
        [presenter presentViewController:viewControllerToPresent
                                animated:flag completion:completion];
        return;
    }
    [super presentViewController:viewControllerToPresent
                        animated:flag completion:completion];
}

+ (BOOL)lcnp_autoCheckUpdateEnabled {
    id value = [[LCNPEnv pluginDefaults] objectForKey:
        [LCNPDefaultsPrefix stringByAppendingString:@"update.autoCheck"]];
    return [value isKindOfClass:[NSNumber class]] ? [value boolValue] : YES;
}

- (void)lcnp_autoCheckPluginUpdateFromViewController:
    (UIViewController *)presenter {
    if (presenter == nil) return;
    self.updatePresenter = presenter;
    // 只开启自动检测时才查；关着不查，也不占用本进程机会，
    // 之后打开开关回桌面仍可触发。
    if (![self autoCheckUpdateEnabled]) return;
    static BOOL autoCheckedUpdate = NO;
    if (autoCheckedUpdate) return;
    autoCheckedUpdate = YES;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
        (int64_t)(0.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf == nil) return;
        // 延迟期间关掉开关就不查了。
        if (![strongSelf autoCheckUpdateEnabled]) return;
        [strongSelf checkPluginUpdateManual:NO];
    });
}

#pragma mark 数据

// 进应用动画样式行：原生展开（默认）/ 淡入淡出 / 关闭。
// 保存双写新键，并同步旧开关（非关闭=开），旧路径判定不变。
- (NSString *)nameForLaunchAnimationStyle:(NSInteger)style {
    if (style == 1) return @"淡入淡出";
    if (style == 2) return @"关闭";
    return @"原生展开";
}

- (void)setLaunchAnimationStyle:(NSInteger)style {
    @try {
        for (NSUserDefaults *defaults in
             @[[LCNPEnv pluginDefaults],
               [NSUserDefaults standardUserDefaults]]) {
            [defaults setInteger:style
                          forKey:@"LCNP.launchAnimation.style"];
            [defaults synchronize];
        }
    } @catch (NSException *exception) {}
    [LCNPSettings setLaunchAnimationEnabled:style != 2];
    [self.tableView reloadData];
}

- (void)handleDynamicColorsSwitch:(UISwitch *)sender {
    // 动态颜色 dynamicColors，与宿主原生设置同一套 group 键。
    NSUserDefaults *group = [LCNPEnv pluginDefaults];
    [group setBool:sender.isOn forKey:@"dynamicColors"];
    [group synchronize];
    [[LCNPDesktopManager sharedManager] applyModuleSettings];
}

- (void)handleCardSmartTintSwitch:(UISwitch *)sender {
    [LCNPSettings setCardSmartTintEnabled:sender.isOn];
    [[LCNPDesktopManager sharedManager] applyModuleSettings];
}

#pragma mark 表格

// 设置主页只放插件自己的：功能开关（含多任务管理、
// 高级设置入口）/ 外观布局区（日夜间模式、动态颜色、
// 卡片智能取色、壁纸与背景、桌面布局/布局密度）/
// 关于更新（更新与关于合并一区）。
// 多任务管理、高级设置不单独分区，都在功能开关区内。
// 原生项（宿主免 JIT 模式/多任务/杂项/JIT/存储）集中在
// 「高级设置」子页，不直接平铺在主页；免 JIT 模式在最上。
// cell/didSelect 内部沿用旧区号：0 功能开关 / 1 外观 /
// 2 多任务（首行管理入口）/ 3 杂项 / 4 免 JIT 模式 / 5 JIT /
// 6 存储 / 7 更新 / 8 关于 / 9 原生设置入口，
// 由 lcnp_mappedIndexPath: 把主页/子页区号映射过去，
// 行定义与处理逻辑一份共用，不另建状态。
- (NSIndexPath *)lcnp_mappedIndexPath:(NSIndexPath *)indexPath {
    if (self.lcnp_nativeSubpage) {
        // 子页 0 免 JIT 模式（证书，最上）/ 1 多任务 / 2 杂项 /
        // 3 JIT / 4 存储；多任务原生行在旧区号里整体下移一行
        // （首行是管理入口）。
        static const NSInteger map[] = {4, 2, 3, 5, 6};
        NSInteger section = indexPath.section;
        if (section < 0 || section > 4) return indexPath;
        NSInteger row = indexPath.row + (section == 1 ? 1 : 0);
        return [NSIndexPath indexPathForRow:row inSection:map[section]];
    }
    // 主页 0 功能开关（悬浮球/进应用动画/多任务管理/
    // 高级设置/后台保活/Dock/搜索/GitHub加速/当前代理/
    // 隐藏应用）/ 1 外观
    // （日夜间模式/动态颜色/卡片智能取色/壁纸与背景/
    // 桌面布局/布局密度）/ 2 关于更新
    // （LC 原生界面/插件介绍在前、更新行在中间、
    // 反馈Bug联系VX 最后）。主页不再单独
    // 高级设置/关于分区。
    if (indexPath.section == 0) {
        if (indexPath.row == 2) {
            return [NSIndexPath indexPathForRow:0 inSection:2];
        }
        if (indexPath.row == 3) {
            return [NSIndexPath indexPathForRow:0 inSection:9];
        }
        // GitHub 加速/当前代理两行映射旧区号 10（隐藏应用前）。
        if (indexPath.row == 7 || indexPath.row == 8) {
            return [NSIndexPath indexPathForRow:indexPath.row - 7
                                      inSection:10];
        }
        // 高级设置插入后，开关/隐藏应用行回旧行号 3-6。
        NSInteger row = indexPath.row > 3
            ? indexPath.row - 1 : indexPath.row;
        if (indexPath.row == 9) row = 6;
        return [NSIndexPath indexPathForRow:row inSection:0];
    }
    if (indexPath.section == 2) {
        // 关于更新行序：LC 原生界面、插件介绍（旧区号 8
        // 前两行）排最上，更新行（旧区号 7）在中间，
        // 反馈Bug联系VX（旧区号 8 末行）保持最后。
        NSInteger updateCount = (NSInteger)[self updateRows].count;
        if (indexPath.row < 2) {
            return [NSIndexPath indexPathForRow:indexPath.row
                                      inSection:8];
        }
        if (indexPath.row < 2 + updateCount) {
            return [NSIndexPath indexPathForRow:indexPath.row - 2
                                      inSection:7];
        }
        return [NSIndexPath indexPathForRow:2 inSection:8];
    }
    static const NSInteger map[] = {0, 1};
    NSInteger section = indexPath.section;
    if (section < 0 || section > 1) return indexPath;
    return [NSIndexPath indexPathForRow:indexPath.row
                              inSection:map[section]];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return self.lcnp_nativeSubpage ? 5 : 3;
}

- (NSString *)tableView:(UITableView *)tableView
titleForHeaderInSection:(NSInteger)section {
    if (self.lcnp_nativeSubpage) {
        if (section == 0) return @"免 JIT 模式";
        if (section == 1) return @"多任务";
        if (section == 2) return @"杂项";
        if (section == 3) return @"JIT";
        return @"存储";
    }
    if (section == 0) return @"功能开关";
    if (section == 1) return @"外观布局";
    if (section == 2) return @"关于更新";
    return nil;
}

- (NSString *)tableView:(UITableView *)tableView
titleForFooterInSection:(NSInteger)section {
    if (self.lcnp_nativeSubpage) {
        if (section == 0) {
            return @"导入证书后应用以该证书签名，无需 JIT 即可启动；与 LC 原生设置共用同一份证书。";
        }
        if (section == 1) {
            return @"通过多任务模式可以同时打开多个 App。开关下次启动应用时生效，已运行的应用不变；关闭默认多任务后新启动的应用为单窗口。";
        }
        if (section == 3) {
            return @"与 LC 原生设置共用同一套 JIT 配置。";
        }
        if (section == 4) {
            return @"清除缓存与卸载残留的空文件，不动应用与数据。";
        }
        return nil;
    }
    if (section == 0) {
        return @"开关即时生效。长按后台保活设置时长与省电保护。";
    }
    if (section == 1) {
        return @"主题色由动态颜色与卡片智能取色统一管理，App 横幅的颜色随图标动态变化。";
    }
    return nil;
}

- (NSInteger)tableView:(UITableView *)tableView
 numberOfRowsInSection:(NSInteger)section {
    if (self.lcnp_nativeSubpage) {
        if (section == 0) return 3;
        if (section == 1) {
            return (NSInteger)[[self nativeSections][0][@"rows"] count];
        }
        if (section == 2) {
            return (NSInteger)[[self nativeSections][1][@"rows"] count];
        }
        if (section == 3) return 3;
        // 清除缓存 + 数据管理三行（清理钥匙串/复制路径/数据管理子页）。
        return (NSInteger)[[self nativeSections][2][@"rows"] count] + 3;
    }
    if (section == 0) {
        // 悬浮球 + 进应用动画 + 多任务管理 + 高级设置
        // （均不单独分区）+ 后台保活/Dock/搜索整行开关
        // + GitHub 加速/当前代理 + 隐藏应用说明（最下）。
        return 10;
    }
    if (section == 1) return 6;
    // 关于更新：LC 原生界面/插件介绍 + 更新行 + 反馈Bug联系VX。
    return (NSInteger)[self updateRows].count + 3;
}

- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    indexPath = [self lcnp_mappedIndexPath:indexPath];
    UITableViewCell *cell = LCNPCell(tableView, @"LCNPSettingsCell",
                                     UITableViewCellStyleSubtitle);
    cell.accessoryView = nil;
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    // 复用 cell 先摘掉后台保活长按，免串到别的行。
    for (UIGestureRecognizer *gesture in
         [cell.contentView.gestureRecognizers copy]) {
        if ([gesture isKindOfClass:
                [UILongPressGestureRecognizer class]]) {
            [cell.contentView removeGestureRecognizer:gesture];
        }
    }
    if (indexPath.section == 0) {
        // 整行：悬浮球/进应用动画/后台保活/Dock/搜索/隐藏应用；
        // 多任务管理 row 2、高级设置 row 3 已映射到旧区号 2/9。
        if (indexPath.row == 0) {
            LCNPConfigureNativeCell(cell,
                LCNPSymbolSquareImage(@"circle.circle.fill", [UIColor systemOrangeColor]),
                @"悬浮球", @"单击竖列、双击切换卡、长按关闭全部");
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            return cell;
        }
        if (indexPath.row == 1) {
            LCNPConfigureNativeCell(cell,
                LCNPSymbolSquareImage(
                    @"arrow.up.left.and.arrow.down.right",
                    [UIColor systemPurpleColor]),
                @"进应用动画",
                [self nameForLaunchAnimationStyle:
                    LCNPLaunchAnimationStyle()]);
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            return cell;
        }
        if (indexPath.row >= 3 && indexPath.row <= 5) {
            return [self lcnp_switchCell:cell
                                   index:indexPath.row - 3];
        }
        LCNPConfigureNativeCell(cell,
            LCNPSymbolSquareImage(@"eye.slash.fill",
                [UIColor systemGrayColor]),
            @"隐藏应用", @"长按隐藏、双击数量行解锁的说明");
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        return cell;
    }
    if (indexPath.section == 10) {
        // GitHub 加速开关 + 当前代理（点按进代理列表测速/手动选）。
        if (indexPath.row == 0) {
            LCNPConfigureNativeCell(cell,
                LCNPSymbolSquareImage(@"bolt.fill",
                    [UIColor systemOrangeColor]),
                @"GitHub 加速",
                @"GitHub 下载走代理，失败自动换下一个");
            UISwitch *toggle = [[UISwitch alloc] init];
            toggle.on = LCNPGitHubProxyEnabled();
            [toggle addTarget:self
                       action:@selector(handleGitHubProxySwitch:)
                forControlEvents:UIControlEventValueChanged];
            cell.accessoryView = toggle;
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            return cell;
        }
        LCNPConfigureNativeCell(cell,
            LCNPSymbolSquareImage(@"network",
                [UIColor systemBlueColor]),
            @"当前代理", LCNPGitHubProxyCurrentDetail());
        cell.accessoryType =
            UITableViewCellAccessoryDisclosureIndicator;
        return cell;
    }
    if (indexPath.section == 1) {
        // 日夜间模式/动态颜色/卡片智能取色直接在主页，
        // 不再进外观设置子页；键与即时生效不变。
        if (indexPath.row == 0) {
            LCNPConfigureNativeCell(cell,
                LCNPSymbolSquareImage(@"moon.stars.fill",
                    [UIColor systemIndigoColor]),
                @"日夜间模式",
                LCNPAppearanceModeName(LCNPAppearanceModeCurrent()));
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        } else if (indexPath.row == 1) {
            LCNPConfigureNativeCell(cell,
                LCNPSymbolSquareImage(@"paintpalette.fill",
                    [UIColor systemPinkColor]),
                @"动态颜色",
                @"横幅与界面随图标主色变化");
            UISwitch *toggle = [[UISwitch alloc] init];
            id value = [[LCNPEnv pluginDefaults]
                objectForKey:@"dynamicColors"];
            toggle.on = [value isKindOfClass:[NSNumber class]]
                ? [value boolValue] : YES;
            [toggle addTarget:self
                       action:@selector(handleDynamicColorsSwitch:)
                forControlEvents:UIControlEventValueChanged];
            cell.accessoryView = toggle;
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
        } else if (indexPath.row == 2) {
            LCNPConfigureNativeCell(cell,
                LCNPSymbolSquareImage(@"paintpalette.fill",
                    [UIColor systemPurpleColor]),
                @"卡片智能取色",
                @"网格卡片按应用图标主色染色，极简图标桌面不受影响");
            UISwitch *toggle = [[UISwitch alloc] init];
            toggle.on = [LCNPSettings cardSmartTintEnabled];
            [toggle addTarget:self
                       action:@selector(handleCardSmartTintSwitch:)
                forControlEvents:UIControlEventValueChanged];
            cell.accessoryView = toggle;
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
        } else if (indexPath.row == 3) {
            NSString *themeName =
                [LCNPSettings selectedWallpaperThemeName];
            LCNPConfigureNativeCell(cell,
                LCNPSymbolSquareImage(@"photo.on.rectangle.angled",
                    [UIColor systemTealColor]),
                @"壁纸与背景",
                [LCNPSettings hasCustomWallpaper]
                    ? @"自定义图片 · 点按更换"
                    : (themeName.length > 0
                        ? [NSString stringWithFormat:
                            @"内置壁纸 · %@", themeName]
                        : @"内置壁纸、自定义图片与恢复默认"));
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        } else if (indexPath.row == 4) {
            LCNPConfigureNativeCell(cell,
                LCNPSymbolSquareImage(@"square.grid.2x2.fill",
                    [UIColor systemBlueColor]),
                @"桌面布局",
                [LCNPSettings nameForDesktopLayoutMode:
                    [LCNPSettings desktopLayoutMode]]);
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        } else {
            LCNPConfigureNativeCell(cell,
                LCNPSymbolSquareImage(@"rectangle.grid.1x2.fill",
                    [UIColor systemIndigoColor]),
                @"布局密度",
                [LCNPSettings nameForDesktopLayoutDensity:
                    [LCNPSettings desktopLayoutDensity]]);
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        }
        return cell;
    }
    if (indexPath.section == 2 && indexPath.row == 0) {
        LCNPConfigureNativeCell(cell,
            LCNPSymbolSquareImage(@"rectangle.stack.fill",
                [UIColor systemIndigoColor]),
            @"多任务管理", @"运行中的应用、切换卡样式、一键退出");
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        return cell;
    }
    if (indexPath.section == 2 || indexPath.section == 3 ||
        (indexPath.section == 6 &&
         indexPath.row <
             (NSInteger)[[self nativeSections][2][@"rows"] count])) {
        // 旧区号 2/3/6 对应 nativeSections 的多任务/杂项/存储；
        // 多任务区首行是多任务管理入口，原生行整体下移一行。
        NSInteger nativeSection = indexPath.section == 2 ? 0
            : (indexPath.section == 3 ? 1 : 2);
        NSInteger nativeRow = indexPath.section == 2
            ? indexPath.row - 1 : indexPath.row;
        return [self lcnp_nativeCellForTableView:tableView
                                   nativeSection:nativeSection
                                             row:nativeRow];
    }
    if (indexPath.section == 4) {
        // 照原生免 JIT 模式三行：删除证书（未导入时为导入证书）/
        // 刷新来自 SideStore 的证书 / 免 JIT 模式诊断。
        if (indexPath.row == 0) {
            LCNPConfigureNativeCell(cell,
                LCNPSymbolSquareImage(@"trash.fill",
                    [UIColor systemRedColor]),
                self.certificateImported ? @"删除证书" : @"导入证书",
                self.certificateDetailText.length > 0
                    ? self.certificateDetailText : @"正在读取…");
        } else if (indexPath.row == 1) {
            LCNPConfigureNativeCell(cell,
                LCNPSymbolSquareImage(@"arrow.clockwise.circle.fill",
                    [UIColor systemBlueColor]),
                self.certificateImported
                    ? @"刷新来自 SideStore 的证书"
                    : @"从 SideStore 导入证书",
                @"与 LC 原生设置同一入口、同一份证书");
        } else {
            LCNPConfigureNativeCell(cell,
                LCNPSymbolSquareImage(@"stethoscope",
                    [UIColor systemTealColor]),
                @"免 JIT 模式诊断",
                @"应用组、证书状态与免 JIT 测试");
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        }
        return cell;
    }
    if (indexPath.section == 5) {
        NSUserDefaults *group = [self lcnp_appGroupDefaults];
        if (indexPath.row == 0) {
            NSInteger type = [group integerForKey:@"LCJITEnablerType"];
            LCNPConfigureNativeCell(cell,
                LCNPSymbolSquareImage(@"bolt.fill",
                    [UIColor systemYellowColor]),
                @"JIT 启用方式", [self lcnp_jitEnablerName:type]);
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        } else if (indexPath.row == 1) {
            NSString *address =
                [group stringForKey:@"LCSideJITServerAddress"];
            LCNPConfigureNativeCell(cell,
                LCNPSymbolSquareImage(@"server.rack",
                    [UIColor systemBlueColor]),
                @"JIT 服务器地址",
                address.length > 0 ? address : @"未设置，点按填写");
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        } else {
            NSString *udid = [group stringForKey:@"LCDeviceUDID"];
            LCNPConfigureNativeCell(cell,
                LCNPSymbolSquareImage(@"iphone",
                    [UIColor systemGrayColor]),
                @"设备 UDID",
                udid.length > 0 ? udid : @"未设置，点按填写");
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        }
        return cell;
    }
    if (indexPath.section == 6) {
        NSInteger extra = indexPath.row -
            (NSInteger)[[self nativeSections][2][@"rows"] count];
        if (extra == 0) {
            LCNPConfigureNativeCell(cell,
                LCNPSymbolSquareImage(@"key.fill",
                    [UIColor systemOrangeColor]),
                @"清理钥匙串",
                @"删除当前范围钥匙串条目，可能退出应用登录");
        } else if (extra == 1) {
            LCNPConfigureNativeCell(cell,
                LCNPSymbolSquareImage(@"doc.on.doc.fill",
                    [UIColor systemBlueColor]),
                @"复制应用组路径", @"复制 App Group 容器路径");
        } else {
            LCNPConfigureNativeCell(cell,
                LCNPSymbolSquareImage(@"externaldrive.fill",
                    [UIColor systemGrayColor]),
                @"数据管理",
                @"清理未用数据文件夹、应用组位置");
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        }
        return cell;
    }
    if (indexPath.section == 9) {
        LCNPConfigureNativeCell(cell,
            LCNPSymbolSquareImage(@"gearshape.fill",
                [UIColor systemGrayColor]),
            @"高级设置", nil);
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        return cell;
    }
    if (indexPath.section == 7) {
        NSString *kind = [self updateRows][indexPath.row];
        if ([kind isEqualToString:@"check"]) {
            NSString *detail = @"检查 LC-iOSNative 是否有新版本";
            if (self.checkingUpdate) {
                detail = @"正在检查…";
            } else if ([self.latestUpdateInfo[@"isNewer"] boolValue]) {
                detail = [NSString stringWithFormat:@"发现新版本 v%@，点按查看",
                    self.latestUpdateInfo[@"version"] ?: @""];
            }
            LCNPConfigureNativeCell(cell,
                LCNPSymbolSquareImage(@"arrow.down.circle.fill",
                    [UIColor systemGreenColor]),
                @"检查更新", detail);
            if (self.checkingUpdate) {
                UIActivityIndicatorView *spinner = [[UIActivityIndicatorView alloc]
                    initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
                [spinner startAnimating];
                cell.accessoryView = spinner;
                cell.selectionStyle = UITableViewCellSelectionStyleNone;
            }
        } else if ([kind isEqualToString:@"auto"]) {
            LCNPConfigureNativeCell(cell,
                LCNPSymbolSquareImage(@"arrow.triangle.2.circlepath",
                    [UIColor systemBlueColor]),
                @"自动检查更新", @"打开桌面时自动检查；关后藏更新角标与更新页下拉刷新，手动检查仍可用");
            UISwitch *toggle = [[UISwitch alloc] init];
            toggle.on = [self autoCheckUpdateEnabled];
            [toggle addTarget:self action:@selector(handleAutoCheckSwitch:)
                forControlEvents:UIControlEventValueChanged];
            cell.accessoryView = toggle;
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
        } else if ([kind isEqualToString:@"unskip"]) {
            LCNPConfigureNativeCell(cell,
                LCNPSymbolSquareImage(@"bell.fill",
                    [UIColor systemOrangeColor]),
                @"取消跳过此版本",
                [NSString stringWithFormat:@"已跳过 v%@，取消后重新提醒",
                    [self skippedUpdateVersion] ?: @""]);
        } else if ([kind isEqualToString:@"restore"]) {
            NSString *version = self.previousUpdateInfo[@"version"];
            LCNPConfigureNativeCell(cell,
                LCNPSymbolSquareImage(@"clock.arrow.circlepath",
                    [UIColor systemIndigoColor]),
                version.length > 0
                    ? [NSString stringWithFormat:@"恢复上一版本(v%@)", version]
                    : @"恢复上一版本",
                @"下载上一正式版替换并签名，当前版本自动备份");
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        } else if ([kind isEqualToString:@"notes"]) {
            LCNPConfigureNativeCell(cell,
                LCNPSymbolSquareImage(@"doc.text.fill",
                    [UIColor systemBlueColor]),
                @"查看完整更新说明",
                [NSString stringWithFormat:@"LC-iOSNative_v%@ 更新内容",
                    self.latestUpdateInfo[@"version"] ?: @""]);
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        } else if ([kind isEqualToString:@"version"]) {
            LCNPConfigureNativeCell(cell,
                LCNPSymbolSquareImage(@"info.circle.fill",
                    [UIColor systemBlueColor]),
                @"当前版本", [@"v" stringByAppendingString:LCNPVersion]);
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
        } else if ([kind isEqualToString:@"log"]) {
            LCNPConfigureNativeCell(cell,
                LCNPSymbolSquareImage(@"doc.text.magnifyingglass",
                    [UIColor systemGrayColor]),
                @"日志", @"闪退与运行日志，可复制分享检查");
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        } else if ([kind isEqualToString:@"sanheyi"]) {
            LCNPConfigureNativeCell(cell,
                LCNPSymbolSquareImage(@"link", [UIColor systemPurpleColor]),
                @"LC-SanHeYi（三合一）",
                @"二次元主题+微珠悬浮菜单+源更新三合一 · github.com/boshao1996/LC-SanHeYi");
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        } else {
            LCNPConfigureNativeCell(cell,
                LCNPSymbolSquareImage(@"link", [UIColor systemIndigoColor]),
                @"仓库地址", LCNPRepoURLString);
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        }
        return cell;
    }
    if (indexPath.row == 0) {
        LCNPConfigureNativeCell(cell,
            LCNPSymbolSquareImage(@"arrow.uturn.backward.circle.fill",
                [UIColor systemOrangeColor]),
            @"LC 原生界面", @"隐藏插件桌面，点浮动「桌面」按钮可回来");
    } else if (indexPath.row == 1) {
        LCNPConfigureNativeCell(cell,
            LCNPSymbolSquareImage(@"app.badge.fill",
                [UIColor systemTealColor]),
            @"LC-iOSNative",
            [NSString stringWithFormat:
                @"v%@ · 照 iOS 原生效果的桌面、进应用与关闭应用",
                LCNPVersion]);
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    } else {
        // 版权行照 LC三合一：c 图标 + 反馈Bug联系VX，微信号红字，
        // 点按复制微信号并打开微信。
        LCNPConfigureNativeCell(cell,
            LCNPSymbolSquareImage(@"c.circle.fill",
                [UIColor secondaryLabelColor]),
            @"反馈Bug联系VX:BoShao_Btc", nil);
        UIListContentConfiguration *configuration =
            (UIListContentConfiguration *)cell.contentConfiguration;
        if ([configuration isKindOfClass:[UIListContentConfiguration class]]) {
            NSMutableAttributedString *text = [[NSMutableAttributedString alloc]
                initWithString:@"反馈Bug联系VX:BoShao_Btc"
                    attributes:@{NSForegroundColorAttributeName:
                        [UIColor labelColor],
                        NSFontAttributeName:
                        [UIFont systemFontOfSize:17.0]}];
            [text addAttribute:NSForegroundColorAttributeName
                         value:[UIColor colorWithRed:224.0/255.0
                                               green:49.0/255.0
                                                blue:49.0/255.0 alpha:1.0]
                         range:NSMakeRange(@"反馈Bug联系VX:".length,
                                           @"BoShao_Btc".length)];
            configuration.attributedText = text;
            configuration.text = nil;
            cell.contentConfiguration = configuration;
        }
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    }
    return cell;
}

- (void)tableView:(UITableView *)tableView
didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    indexPath = [self lcnp_mappedIndexPath:indexPath];
    @try {
        if (indexPath.section == 0) {
            if (indexPath.row == 0 && self.onOpenFloatingBall != nil) {
                self.onOpenFloatingBall();
            } else if (indexPath.row == 1) {
                UIAlertController *sheet = [UIAlertController
                    alertControllerWithTitle:@"进应用动画" message:nil
                      preferredStyle:UIAlertControllerStyleActionSheet];
                __weak typeof(self) weakSelf = self;
                for (NSNumber *value in @[@0, @1]) {
                    NSInteger style = value.integerValue;
                    NSString *title =
                        [self nameForLaunchAnimationStyle:style];
                    if (LCNPLaunchAnimationStyle() == style) {
                        title = [@"✓ " stringByAppendingString:title];
                    }
                    [sheet addAction:[UIAlertAction
                        actionWithTitle:title
                        style:UIAlertActionStyleDefault
                        handler:^(UIAlertAction *action) {
                            [weakSelf setLaunchAnimationStyle:style];
                        }]];
                }
                [sheet addAction:[UIAlertAction actionWithTitle:@"取消"
                    style:UIAlertActionStyleCancel handler:nil]];
                sheet.popoverPresentationController.sourceView =
                    tableView;
                sheet.popoverPresentationController.sourceRect =
                    [tableView rectForRowAtIndexPath:indexPath];
                [self presentViewController:sheet animated:YES
                                 completion:nil];
            } else if (indexPath.row == 6) {
                LCNPShowAlert(self, @"隐藏应用",
                    @"长按桌面应用，点「隐藏应用」即可隐藏并锁定，"
                    @"桌面、Dock、搜索和文件夹里都不再显示。\n\n"
                    @"要找回来：双击搜索框下方的小房子和应用数量行，"
                    @"验证后隐藏的应用会临时显示；长按其中一个，"
                    @"点「解锁隐藏应用」只恢复这一个，其他隐藏应用仍保持隐藏。\n\n"
                    @"「严格隐藏模式」在「高级设置」「杂项」区，"
                    @"只作用于 LC 原生界面；插件桌面隐藏应用本就"
                    @"不显示，双击数量行验证入口不受它影响。");
            }
            return;
        }
        if (indexPath.section == 10) {
            if (indexPath.row == 1) {
                LCNPGitHubProxyViewController *proxy =
                    [[LCNPGitHubProxyViewController alloc] init];
                [self.navigationController pushViewController:proxy
                                                     animated:YES];
            }
            return;
        }
        if (indexPath.section == 1) {
            if (indexPath.row == 3) {
                LCNPWallpaperThemeViewController *themes =
                    [[LCNPWallpaperThemeViewController alloc] init];
                [self.navigationController pushViewController:themes
                                                     animated:YES];
                return;
            }
            if (indexPath.row == 4 || indexPath.row == 5) {
                // 桌面布局/布局密度主页直接选，不进子页。
                BOOL isLayout = indexPath.row == 4;
                NSArray<NSNumber *> *values = isLayout
                    ? @[@(LCNPDesktopLayoutModeSanHeYiGrid),
                        @(LCNPDesktopLayoutModeNative)]
                    : @[@1, @0];
                NSMutableArray<NSString *> *names = [NSMutableArray array];
                NSInteger current = 0;
                for (NSInteger i = 0; i < (NSInteger)values.count; i++) {
                    NSInteger value = values[i].integerValue;
                    [names addObject:isLayout
                        ? [LCNPSettings nameForDesktopLayoutMode:
                            (LCNPDesktopLayoutMode)value]
                        : [LCNPSettings
                            nameForDesktopLayoutDensity:value]];
                    NSInteger selected = isLayout
                        ? (NSInteger)[LCNPSettings desktopLayoutMode]
                        : [LCNPSettings desktopLayoutDensity];
                    if (selected == value) current = i;
                }
                UIAlertController *sheet = [UIAlertController
                    alertControllerWithTitle:isLayout ? @"桌面布局"
                                                      : @"布局密度"
                    message:nil
                    preferredStyle:UIAlertControllerStyleActionSheet];
                __weak typeof(self) weakSelf = self;
                for (NSInteger i = 0; i < (NSInteger)names.count; i++) {
                    NSString *name = names[i];
                    if (current == i) {
                        name = [@"✓ " stringByAppendingString:name];
                    }
                    NSInteger value = values[i].integerValue;
                    [sheet addAction:[UIAlertAction
                        actionWithTitle:name
                        style:UIAlertActionStyleDefault
                        handler:^(UIAlertAction *action) {
                            if (isLayout) {
                                [LCNPSettings setDesktopLayoutMode:
                                    (LCNPDesktopLayoutMode)value];
                            } else {
                                [LCNPSettings
                                    setDesktopLayoutDensity:value];
                            }
                            [[LCNPDesktopManager sharedManager]
                                applyModuleSettings];
                            [weakSelf.tableView reloadData];
                        }]];
                }
                [sheet addAction:[UIAlertAction
                    actionWithTitle:@"取消"
                    style:UIAlertActionStyleCancel handler:nil]];
                sheet.popoverPresentationController.sourceView =
                    tableView;
                sheet.popoverPresentationController.sourceRect =
                    [tableView rectForRowAtIndexPath:indexPath];
                [self presentViewController:sheet animated:YES
                                 completion:nil];
                return;
            }
            // 日夜间模式主页直接选，不进子页。
            NSMutableArray<NSString *> *names = [NSMutableArray array];
            NSArray<NSNumber *> *modes = @[@(LCNPAppearanceModeSystem),
                                           @(LCNPAppearanceModeLight),
                                           @(LCNPAppearanceModeDark)];
            NSInteger current = 0;
            for (NSInteger i = 0; i < (NSInteger)modes.count; i++) {
                LCNPAppearanceMode mode =
                    (LCNPAppearanceMode)modes[i].integerValue;
                [names addObject:LCNPAppearanceModeName(mode)];
                if (LCNPAppearanceModeCurrent() == mode) current = i;
            }
            UIAlertController *sheet = [UIAlertController
                alertControllerWithTitle:@"日夜间模式"
                message:@"只作用于插件桌面与界面，不改应用本身"
                preferredStyle:UIAlertControllerStyleActionSheet];
            __weak typeof(self) weakSelf = self;
            for (NSInteger i = 0; i < (NSInteger)names.count; i++) {
                NSString *name = names[i];
                if (current == i) {
                    name = [@"✓ " stringByAppendingString:name];
                }
                NSInteger value = modes[i].integerValue;
                [sheet addAction:[UIAlertAction
                    actionWithTitle:name
                    style:UIAlertActionStyleDefault
                    handler:^(UIAlertAction *action) {
                        LCNPSetAppearanceMode(
                            (LCNPAppearanceMode)value);
                        [[LCNPDesktopManager sharedManager]
                            applyModuleSettings];
                        [weakSelf.tableView reloadData];
                    }]];
            }
            [sheet addAction:[UIAlertAction
                actionWithTitle:@"取消"
                style:UIAlertActionStyleCancel handler:nil]];
            sheet.popoverPresentationController.sourceView = tableView;
            sheet.popoverPresentationController.sourceRect =
                [tableView rectForRowAtIndexPath:indexPath];
            [self presentViewController:sheet animated:YES
                             completion:nil];
            return;
        }
        if (indexPath.section == 2 && indexPath.row == 0) {
            LCNPMultitaskManageViewController *manage =
                [[LCNPMultitaskManageViewController alloc] init];
            [self.navigationController pushViewController:manage
                                                 animated:YES];
            return;
        }
        if (indexPath.section == 9) {
            LCNPNativeSettingsViewController *native =
                [[LCNPNativeSettingsViewController alloc] init];
            [self.navigationController pushViewController:native
                                                 animated:YES];
            return;
        }
        if (indexPath.section == 2 && indexPath.row > 0) {
            NSDictionary *row = [self nativeSections][0][@"rows"]
                [indexPath.row - 1];
            if ([row[@"kind"] isEqualToString:@"choice"]) {
                UIAlertController *sheet = [UIAlertController
                    alertControllerWithTitle:@"多任务模式" message:nil
                      preferredStyle:UIAlertControllerStyleActionSheet];
                __weak typeof(self) weakSelf = self;
                NSArray<NSString *> *names = @[@"虚拟窗口", @"原生窗口"];
                NSInteger current = [[self defaultsForStore:@"group"]
                    integerForKey:@"LCMultitaskMode"];
                for (NSInteger i = 0; i < 2; i++) {
                    NSString *label = i == current
                        ? [@"✓ " stringByAppendingString:names[i]]
                        : names[i];
                    [sheet addAction:[UIAlertAction
                        actionWithTitle:label
                        style:UIAlertActionStyleDefault
                        handler:^(UIAlertAction *action) {
                            [weakSelf setValue:@(i) forRow:row];
                            [weakSelf.tableView reloadData];
                        }]];
                }
                [sheet addAction:[UIAlertAction actionWithTitle:@"取消"
                    style:UIAlertActionStyleCancel handler:nil]];
                UITableViewCell *cell = [tableView
                    cellForRowAtIndexPath:
                        [NSIndexPath indexPathForRow:indexPath.row - 1
                                           inSection:1]];
                sheet.popoverPresentationController.sourceView =
                    cell ?: tableView;
                [self presentViewController:sheet animated:YES
                                 completion:nil];
            }
            return;
        }
        if (indexPath.section == 4) {
            if (indexPath.row == 0) {
                if (self.certificateImported) {
                    [self confirmRemoveCertificate];
                } else {
                    [self beginCertificateImport];
                }
            } else if (indexPath.row == 1) {
                [self refreshCertificateFromSideStore];
            } else {
                [self openJITLessDiagnose];
            }
            return;
        }
        if (indexPath.section == 5) {
            if (indexPath.row == 0) [self chooseJITEnabler];
            else if (indexPath.row == 1)
                [self editJITTextForKey:@"LCSideJITServerAddress"
                                  title:@"JIT 服务器地址"];
            else
                [self editJITTextForKey:@"LCDeviceUDID"
                                  title:@"设备 UDID"];
            return;
        }
        if (indexPath.section == 6) {
            NSInteger nativeCount =
                (NSInteger)[[self nativeSections][2][@"rows"] count];
            if (indexPath.row < nativeCount) {
                NSDictionary *row =
                    [self nativeSections][2][@"rows"][indexPath.row];
                if ([row[@"action"] isEqualToString:@"clearCache"]) {
                    [self confirmClearCache];
                }
            } else if (indexPath.row == nativeCount) {
                [self confirmCleanKeychain];
            } else if (indexPath.row == nativeCount + 1) {
                [self copyAppGroupPath];
            } else {
                LCNPDataManageViewController *dataManage =
                    [[LCNPDataManageViewController alloc] init];
                [self.navigationController pushViewController:dataManage
                                                     animated:YES];
            }
            return;
        }
        if (indexPath.section == 7) {
            NSString *kind = [self updateRows][indexPath.row];
            if ([kind isEqualToString:@"check"]) {
                if ([self.latestUpdateInfo[@"isNewer"] boolValue] &&
                    !self.checkingUpdate) {
                    [self presentPluginUpdateAlert];
                } else {
                    [self checkPluginUpdateManual:YES];
                }
            } else if ([kind isEqualToString:@"unskip"]) {
                [self setSkippedUpdateVersion:nil];
                [self.tableView reloadData];
            } else if ([kind isEqualToString:@"restore"]) {
                [self presentRestorePreviousVersion];
            } else if ([kind isEqualToString:@"notes"]) {
                [self presentFullUpdateNotes];
            } else if ([kind isEqualToString:@"log"]) {
                LCNPLogListViewController *logList =
                    [[LCNPLogListViewController alloc] init];
                [self.navigationController pushViewController:logList
                                                     animated:YES];
            } else if ([kind isEqualToString:@"repo"] ||
                       [kind isEqualToString:@"sanheyi"]) {
                NSURL *url = [NSURL URLWithString:
                    [kind isEqualToString:@"sanheyi"]
                        ? LCNPSanHeYiRepoURLString : LCNPRepoURLString];
                __weak typeof(self) weakSelf = self;
                [[UIApplication sharedApplication] openURL:url options:@{}
                    completionHandler:^(BOOL opened) {
                        if (!opened) {
                            LCNPShowAlert(weakSelf, @"打不开仓库",
                                @"暂时打不开 GitHub 仓库，请检查网络后重试。");
                        }
                    }];
            }
            return;
        }
        if (indexPath.section == 8 && indexPath.row == 0) {
            [[LCNPDesktopManager sharedManager] hideDesktopToNativeInterface];
            return;
        }
        if (indexPath.section == 8 && indexPath.row == 2) {
            [UIPasteboard generalPasteboard].string = @"BoShao_Btc";
            NSURL *url = [NSURL URLWithString:@"weixin://"];
            BOOL canOpen = url != nil &&
                [[UIApplication sharedApplication] canOpenURL:url];
            UIAlertController *alert = [UIAlertController
                alertControllerWithTitle:@"已复制微信号"
                    message:canOpen
                        ? @"BoShao_Btc，正在打开微信，添加朋友粘贴搜索"
                        : @"BoShao_Btc"
                    preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"好"
                style:UIAlertActionStyleDefault handler:nil]];
            [self presentViewController:alert animated:YES completion:nil];
            if (canOpen) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                    (int64_t)(0.8 * NSEC_PER_SEC)),
                    dispatch_get_main_queue(), ^{
                    [alert dismissViewControllerAnimated:YES completion:^{
                        [[UIApplication sharedApplication] openURL:url
                            options:@{} completionHandler:nil];
                    }];
                });
            }
            return;
        }
    } @catch (NSException *exception) {
        LCNPShowAlert(self, @"操作失败", @"刚才的操作没完成，请重试。");
    }
}

#pragma mark 证书 / JIT / 数据管理（与宿主同一套数据）

/// 宿主应用组 defaults：全文件统一入口（pluginDefaults，
/// 宿主 appGroupUserDefault 优先），与外观页 groupDefaults、
/// 原生行 store=group 同一套，不另开 suite 域。
- (NSUserDefaults *)lcnp_appGroupDefaults {
    return [LCNPEnv pluginDefaults];
}

/// 读宿主证书（LCUtils certificateData + LCSharedUtils
/// certificatePassword，与签名入口同一读法）。密码只用于
/// 本地解析到期时间，不回显、不写日志。
- (void)refreshCertificateStatus {
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(
        QOS_CLASS_UTILITY, 0), ^{
        NSData *data = nil;
        NSString *password = nil;
        NSDate *updateDate = nil;
        @try {
            Class utilsClass = NSClassFromString(@"LCUtils");
            SEL dataSelector = NSSelectorFromString(@"certificateData");
            if (LCNPClassMethodSignatureMatches(utilsClass,
                    dataSelector, "@@:")) {
                id value = ((id (*)(id, SEL))objc_msgSend)(
                    (id)utilsClass, dataSelector);
                if ([value isKindOfClass:[NSData class]]) data = value;
            }
            Class sharedClass = NSClassFromString(@"LCSharedUtils");
            SEL passwordSelector =
                NSSelectorFromString(@"certificatePassword");
            if (LCNPClassMethodSignatureMatches(sharedClass,
                    passwordSelector, "@@:")) {
                id value = ((id (*)(id, SEL))objc_msgSend)(
                    (id)sharedClass, passwordSelector);
                if ([value isKindOfClass:[NSString class]]) {
                    password = value;
                }
            }
            id stored = [[weakSelf lcnp_appGroupDefaults]
                objectForKey:@"LCCertificateUpdateDate"];
            if ([stored isKindOfClass:[NSDate class]]) {
                updateDate = stored;
            }
        } @catch (NSException *exception) {
            data = nil;
        }
        BOOL imported = data.length > 0 && password != nil;
        NSString *detail = nil;
        if (!imported) {
            detail = @"未导入，免 JIT 签名不可用";
        } else {
            NSDate *expiry = nil;
            NSDictionary *options = @{
                (__bridge id)kSecImportExportPassphrase:
                    password ?: @""};
            CFArrayRef items = NULL;
            OSStatus status = SecPKCS12Import(
                (__bridge CFDataRef)data,
                (__bridge CFDictionaryRef)options, &items);
            if (status == errSecSuccess && items != NULL &&
                CFArrayGetCount(items) > 0) {
                NSDictionary *item = (__bridge NSDictionary *)
                    CFArrayGetValueAtIndex(items, 0);
                SecIdentityRef identity = (__bridge SecIdentityRef)
                    item[(__bridge id)kSecImportItemIdentity];
                SecCertificateRef cert = NULL;
                if (identity != NULL &&
                    SecIdentityCopyCertificate(identity, &cert) ==
                        errSecSuccess && cert != NULL) {
                    expiry = LCNPParseCertificateExpiry(cert);
                    CFRelease(cert);
                }
            }
            if (items != NULL) CFRelease(items);
            NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
            formatter.dateFormat = @"yyyy-MM-dd";
            if (expiry != nil) {
                NSInteger days = (NSInteger)floor(
                    [expiry timeIntervalSinceNow] / 86400.0);
                detail = days >= 0
                    ? [NSString stringWithFormat:@"已导入 · %@ 到期（剩 %ld 天）",
                        [formatter stringFromDate:expiry], (long)days]
                    : [NSString stringWithFormat:@"已导入 · %@ 已到期",
                        [formatter stringFromDate:expiry]];
            } else if (updateDate != nil) {
                detail = [NSString stringWithFormat:@"已导入 · %@ 导入",
                    [formatter stringFromDate:updateDate]];
            } else {
                detail = @"已导入";
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (strongSelf == nil) return;
            strongSelf.certificateImported = imported;
            strongSelf.certificateDetailText = detail;
            if ([strongSelf isViewLoaded]) {
                [strongSelf.tableView reloadData];
            }
        });
    });
}

- (void)beginCertificateImport {
    UTType *p12 = [UTType typeWithFilenameExtension:@"p12"
                                conformingToType:UTTypeData];
    UIDocumentPickerViewController *picker =
        [[UIDocumentPickerViewController alloc]
            initForOpeningContentTypes:@[p12 ?: UTTypeData] asCopy:YES];
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller
    didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *url = urls.firstObject;
    if (url == nil) return;
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSData *data = [NSData dataWithContentsOfURL:url];
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (strongSelf == nil) return;
            if (data.length == 0) {
                LCNPShowAlert(strongSelf, @"导入失败",
                    @"读不到证书文件，请重新选择 .p12 文件。");
                return;
            }
            UIAlertController *alert = [UIAlertController
                alertControllerWithTitle:@"证书密码"
                message:@"输入 .p12 证书密码，校验通过后与 "
                        @"LC 原生设置共用同一份证书。"
                preferredStyle:UIAlertControllerStyleAlert];
            [alert addTextFieldWithConfigurationHandler:
                ^(UITextField *field) {
                    field.secureTextEntry = YES;
                    field.placeholder = @"证书密码";
                }];
            [alert addAction:[UIAlertAction actionWithTitle:@"取消"
                style:UIAlertActionStyleCancel handler:nil]];
            [alert addAction:[UIAlertAction actionWithTitle:@"导入"
                style:UIAlertActionStyleDefault
                handler:^(UIAlertAction *action) {
                    NSString *password =
                        alert.textFields.firstObject.text ?: @"";
                    [strongSelf importCertificateData:data
                                             password:password];
                }]];
            [strongSelf presentViewController:alert
                                     animated:YES completion:nil];
        });
    });
}

- (void)documentPickerWasCancelled:
    (UIDocumentPickerViewController *)controller {
}

/// 校验 p12 后按宿主约定存应用组同一套键；校验不过不写，
/// 旧证书保持不动。密码不回显、不写日志。
- (void)importCertificateData:(NSData *)data
                     password:(NSString *)password {
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        BOOL valid = NO;
        NSDictionary *options = @{
            (__bridge id)kSecImportExportPassphrase: password ?: @""};
        CFArrayRef items = NULL;
        OSStatus status = SecPKCS12Import((__bridge CFDataRef)data,
            (__bridge CFDictionaryRef)options, &items);
        if (status == errSecSuccess && items != NULL &&
            CFArrayGetCount(items) > 0) {
            NSDictionary *item = (__bridge NSDictionary *)
                CFArrayGetValueAtIndex(items, 0);
            valid = item[(__bridge id)kSecImportItemIdentity] != nil;
        }
        if (items != NULL) CFRelease(items);
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (strongSelf == nil) return;
            if (!valid) {
                LCNPShowAlert(strongSelf, @"导入失败",
                    @"证书校验不过（文件或密码不对），"
                    @"旧证书未被修改。");
                return;
            }
            @try {
                NSUserDefaults *group =
                    [strongSelf lcnp_appGroupDefaults];
                [group setObject:data forKey:@"LCCertificateData"];
                [group setObject:password
                          forKey:@"LCCertificatePassword"];
                [group setObject:[NSDate date]
                          forKey:@"LCCertificateUpdateDate"];
                [group synchronize];
                // 宿主 certificateData 读应用组、兜底 standard；
                // standard 同步一份与宿主 setCertificatePassword
                // 双写口径一致。
                NSUserDefaults *standard =
                    [NSUserDefaults standardUserDefaults];
                [standard setObject:data forKey:@"LCCertificateData"];
                [standard setObject:password
                             forKey:@"LCCertificatePassword"];
                [standard setObject:[NSDate date]
                             forKey:@"LCCertificateUpdateDate"];
                [standard synchronize];
            } @catch (NSException *exception) {
                LCNPShowAlert(strongSelf, @"导入失败",
                    @"证书保存失败，请回 LC 原生设置导入。");
                return;
            }
            [strongSelf refreshCertificateStatus];
            LCNPShowAlert(strongSelf, @"已导入证书",
                @"与 LC 原生设置共用同一份证书，"
                @"免 JIT 签名即用新证书。");
        });
    });
}

- (void)confirmRemoveCertificate {
    if (!self.certificateImported) {
        LCNPShowAlert(self, @"删除证书", @"当前没有已导入的证书。");
        return;
    }
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"删除证书？"
        message:@"删除后免 JIT 签名不可用，"
                @"LC 原生设置里也会同步删除。"
        preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"取消"
        style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"删除"
        style:UIAlertActionStyleDestructive
        handler:^(UIAlertAction *action) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (strongSelf == nil) return;
            for (NSUserDefaults *defaults in
                 @[[strongSelf lcnp_appGroupDefaults],
                   [NSUserDefaults standardUserDefaults]]) {
                [defaults removeObjectForKey:@"LCCertificateData"];
                [defaults removeObjectForKey:@"LCCertificatePassword"];
                [defaults removeObjectForKey:@"LCCertificateUpdateDate"];
                [defaults removeObjectForKey:@"LCAppGroupID"];
                [defaults synchronize];
            }
            [strongSelf refreshCertificateStatus];
        }]];
    [self presentViewController:alert animated:YES completion:nil];
}


/// 照原生「刷新来自 SideStore 的证书」：内置 SideStore 从
/// 钥匙串读 signingCertificate（宿主同一 service/account），
/// 外部 SideStore/AltStore 走 certificate 回调 URL，回调由
/// 宿主 handleURL 写同一套键。密码不回显、不写日志。
- (void)refreshCertificateFromSideStore {
    NSString *framework = [[NSBundle mainBundle].bundlePath
        stringByAppendingPathComponent:
            @"Frameworks/SideStoreApp.framework"];
    BOOL builtin = [[NSFileManager defaultManager]
        fileExistsAtPath:framework];
    if (!builtin) {
        NSString *storeName = nil;
        @try {
            Class utils = NSClassFromString(@"LCUtils");
            SEL sel = NSSelectorFromString(@"getStoreName");
            if (LCNPClassMethodSignatureMatches(utils, sel, "@@:")) {
                id v = ((id (*)(id, SEL))objc_msgSend)((id)utils, sel);
                if ([v isKindOfClass:[NSString class]]) storeName = v;
            }
        } @catch (NSException *exception) {}
        NSString *scheme = [storeName isEqualToString:@"AltStore"]
            ? @"altstore-classic" : @"sidestore";
        NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:
            @"%@://certificate?callback_template="
             "livecontainer%%3A%%2F%%2Fcertificate%%3Fcert%%3D"
             "%%24%%28BASE64_CERT%%29%%26password%%3D"
             "%%24%%28PASSWORD%%29", scheme]];
        __weak typeof(self) weakSelf = self;
        [[UIApplication sharedApplication] openURL:url options:@{}
            completionHandler:^(BOOL success) {
                if (!success) {
                    LCNPShowAlert(weakSelf, @"打不开 SideStore",
                        @"请确认 SideStore 已安装，或回 LC 原生设置"
                        @"刷新证书。");
                }
            }];
        return;
    }
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"从内置 SideStore 导入证书？"
        message:@"将读取内置 SideStore 的签名证书，"
                @"与 LC 原生设置共用同一份。"
        preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"取消"
        style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"导入"
        style:UIAlertActionStyleDefault
        handler:^(UIAlertAction *action) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (strongSelf == nil) return;
            NSDictionary *query = @{
                (__bridge id)kSecClass:
                    (__bridge id)kSecClassGenericPassword,
                (__bridge id)kSecAttrAccount: @"signingCertificate",
                (__bridge id)kSecReturnData: @YES,
                (__bridge id)kSecMatchLimit:
                    (__bridge id)kSecMatchLimitOne,
                (__bridge id)kSecAttrService: @"com.kdt.livecontainer",
                (__bridge id)kSecAttrSynchronizable:
                    (__bridge id)kSecAttrSynchronizableAny};
            CFTypeRef item = NULL;
            OSStatus status = SecItemCopyMatching(
                (__bridge CFDictionaryRef)query, &item);
            NSData *data = status == errSecSuccess
                ? (__bridge_transfer NSData *)item : nil;
            if (data.length == 0) {
                LCNPShowAlert(strongSelf, @"找不到证书",
                    status == errSecItemNotFound
                        ? @"内置 SideStore 里没有签名证书，"
                          @"请先打开内置 SideStore 登录并刷新。"
                        : @"读取证书失败，请回 LC 原生设置刷新。");
                return;
            }
            NSMutableDictionary *pwQuery = [query mutableCopy];
            pwQuery[(__bridge id)kSecAttrAccount] =
                @"signingCertificatePassword";
            CFTypeRef pwItem = NULL;
            NSString *password = @"";
            if (SecItemCopyMatching(
                    (__bridge CFDictionaryRef)pwQuery, &pwItem) ==
                    errSecSuccess && pwItem != NULL) {
                NSData *pwData = (__bridge_transfer NSData *)pwItem;
                password = [[NSString alloc] initWithData:pwData
                    encoding:NSUTF8StringEncoding] ?: @"";
            }
            NSUserDefaults *group =
                [strongSelf lcnp_appGroupDefaults];
            [group setObject:data forKey:@"LCCertificateData"];
            [group setObject:password
                      forKey:@"LCCertificatePassword"];
            [group setObject:[NSDate date]
                      forKey:@"LCCertificateUpdateDate"];
            [group synchronize];
            NSUserDefaults *standard =
                [NSUserDefaults standardUserDefaults];
            [standard setObject:data forKey:@"LCCertificateData"];
            [standard setObject:password
                         forKey:@"LCCertificatePassword"];
            [standard setObject:[NSDate date]
                         forKey:@"LCCertificateUpdateDate"];
            id groupID = nil;
            @try {
                Class shared = NSClassFromString(@"LCSharedUtils");
                SEL sel = NSSelectorFromString(@"appGroupID");
                if (LCNPClassMethodSignatureMatches(shared, sel, "@@:")) {
                    groupID = ((id (*)(id, SEL))objc_msgSend)(
                        (id)shared, sel);
                }
            } @catch (NSException *exception) {}
            if ([groupID isKindOfClass:[NSString class]]) {
                [standard setObject:groupID forKey:@"LCAppGroupID"];
            }
            [standard synchronize];
            [strongSelf refreshCertificateStatus];
            LCNPShowAlert(strongSelf, @"已刷新证书",
                @"已从内置 SideStore 刷新，与 LC 原生设置"
                @"共用同一份证书。");
        }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)openJITLessDiagnose {
    LCNPJITLessDiagnoseViewController *diagnose =
        [[LCNPJITLessDiagnoseViewController alloc] init];
    [self.navigationController pushViewController:diagnose
                                         animated:YES];
}

- (NSString *)lcnp_jitEnablerName:(NSInteger)type {
    switch (type) {
        case 0: return @"SideJITServer / JITStreamer 2.0";
        case 1: return @"StikDebug";
        case 2: return @"JitStreamer-EB（旧）";
        case 3: return @"StikDebug（另一个 LC）";
        case 4: return @"SideStore";
        case 5: return @"TrollStore";
        case 6: return @"StosDebug";
        case 7: return @"StosDebug（另一个 LC）";
        default: return [NSString stringWithFormat:@"方式 %ld", (long)type];
    }
}

- (void)chooseJITEnabler {
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:@"JIT 启用方式" message:nil
        preferredStyle:UIAlertControllerStyleActionSheet];
    NSInteger current = [[self lcnp_appGroupDefaults]
        integerForKey:@"LCJITEnablerType"];
    __weak typeof(self) weakSelf = self;
    for (NSNumber *value in @[@0, @1, @2, @3, @4, @5, @6, @7]) {
        NSInteger type = value.integerValue;
        NSString *title = [self lcnp_jitEnablerName:type];
        if (type == current) {
            title = [@"✓ " stringByAppendingString:title];
        }
        [sheet addAction:[UIAlertAction actionWithTitle:title
            style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *action) {
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (strongSelf == nil) return;
                NSUserDefaults *group =
                    [strongSelf lcnp_appGroupDefaults];
                [group setInteger:type forKey:@"LCJITEnablerType"];
                [group synchronize];
                [strongSelf.tableView reloadData];
            }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消"
        style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.tableView;
    sheet.popoverPresentationController.sourceRect =
        [self.tableView rectForRowAtIndexPath:
            [NSIndexPath indexPathForRow:0 inSection:3]];
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)editJITTextForKey:(NSString *)key title:(NSString *)title {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:title
        message:@"与 LC 原生设置共用同一项，留空清除。"
        preferredStyle:UIAlertControllerStyleAlert];
    NSString *current = [[self lcnp_appGroupDefaults] stringForKey:key];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.text = current;
        field.autocapitalizationType = UITextAutocapitalizationTypeNone;
        field.autocorrectionType = UITextAutocorrectionTypeNo;
    }];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"取消"
        style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"保存"
        style:UIAlertActionStyleDefault
        handler:^(UIAlertAction *action) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (strongSelf == nil) return;
            NSString *text = [alert.textFields.firstObject.text
                stringByTrimmingCharactersInSet:
                    [NSCharacterSet whitespaceAndNewlineCharacterSet]];
            NSUserDefaults *group = [strongSelf lcnp_appGroupDefaults];
            if (text.length > 0) [group setObject:text forKey:key];
            else [group removeObjectForKey:key];
            [group synchronize];
            [strongSelf.tableView reloadData];
        }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)confirmCleanKeychain {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"清理钥匙串？"
        message:@"删除当前范围全部钥匙串条目，"
                @"可能退出应用登录。与 LC 原生数据管理同一操作。"
        preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"取消"
        style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"清理"
        style:UIAlertActionStyleDestructive
        handler:^(UIAlertAction *action) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (strongSelf == nil) return;
            dispatch_async(dispatch_get_global_queue(
                QOS_CLASS_UTILITY, 0), ^{
                for (id cls in @[(__bridge id)kSecClassGenericPassword,
                                 (__bridge id)kSecClassInternetPassword,
                                 (__bridge id)kSecClassCertificate,
                                 (__bridge id)kSecClassKey,
                                 (__bridge id)kSecClassIdentity]) {
                    SecItemDelete((__bridge CFDictionaryRef)
                        @{(__bridge id)kSecClass: cls});
                }
                dispatch_async(dispatch_get_main_queue(), ^{
                    LCNPShowAlert(strongSelf, @"已清理",
                        @"钥匙串条目已清理。");
                });
            });
        }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)copyAppGroupPath {
    NSString *groupID = LCNPStringFromObject(
        LCNPCallObjectClassMethod(@"LCSharedUtils", @"appGroupID"));
    NSURL *url = groupID.length > 0
        ? [[NSFileManager defaultManager]
            containerURLForSecurityApplicationGroupIdentifier:groupID]
        : nil;
    if (url.path.length == 0) {
        LCNPShowAlert(self, @"复制失败", @"取不到应用组容器路径。");
        return;
    }
    [UIPasteboard generalPasteboard].string = url.path;
    LCNPShowAlert(self, @"已复制", url.path);
}

#pragma mark 插件检查更新（照 LC三合一口径，仓库 LC-iOSNative）

- (NSArray<NSString *> *)updateRows {
    NSMutableArray<NSString *> *rows =
        [NSMutableArray arrayWithObjects:@"check", @"auto", nil];
    if ([self skippedUpdateVersion].length > 0) [rows addObject:@"unskip"];
    [rows addObject:@"restore"];
    if ([self.latestUpdateInfo[@"isNewer"] boolValue] &&
        [self.latestUpdateInfo[@"notes"] length] > 0) {
        [rows addObject:@"notes"];
    }
    [rows addObject:@"version"];
    [rows addObject:@"log"];
    [rows addObject:@"repo"];
    [rows addObject:@"sanheyi"];
    return rows;
}

- (BOOL)autoCheckUpdateEnabled {
    return [[self class] lcnp_autoCheckUpdateEnabled];
}
- (void)handleAutoCheckSwitch:(UISwitch *)sender {
    NSUserDefaults *defaults = [LCNPEnv pluginDefaults];
    [defaults setBool:sender.isOn forKey:
        [LCNPDefaultsPrefix stringByAppendingString:@"update.autoCheck"]];
    [defaults synchronize];
    // 关后桌面/更新页角标与更新页下拉刷新一并隐藏，重开恢复；
    // 发源版本通知让桌面图标与更新页立刻按新开关刷新显隐。
    [[NSNotificationCenter defaultCenter]
        postNotificationName:@"LCNPSourceVersionsUpdated" object:nil];
    [LCNPLog breadcrumb:sender.isOn
        ? @"开关 自动检查更新=开" : @"开关 自动检查更新=关"];
}
- (NSString *)skippedUpdateVersion {
    NSString *version = [[LCNPEnv pluginDefaults] stringForKey:
        [LCNPDefaultsPrefix
            stringByAppendingString:@"update.skippedVersion"]];
    return version.length > 0 ? version : nil;
}
- (void)setSkippedUpdateVersion:(NSString *)version {
    NSUserDefaults *defaults = [LCNPEnv pluginDefaults];
    NSString *key = [LCNPDefaultsPrefix
        stringByAppendingString:@"update.skippedVersion"];
    if (version.length > 0) [defaults setObject:version forKey:key];
    else [defaults removeObjectForKey:key];
    [defaults synchronize];
}

- (NSMutableURLRequest *)updateRequestForURL:(NSURL *)url
                                      accept:(NSString *)accept {
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.timeoutInterval = 25.0;
    request.cachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    [request setValue:[NSString stringWithFormat:@"LC-iOSNative/%@",
        LCNPVersion] forHTTPHeaderField:@"User-Agent"];
    [request setValue:accept ?: @"application/vnd.github+json"
        forHTTPHeaderField:@"Accept"];
    [request setValue:@"2022-11-28"
        forHTTPHeaderField:@"X-GitHub-Api-Version"];
    [request setValue:nil forHTTPHeaderField:@"Authorization"];
    return request;
}

- (NSString *)stripUpdateTag:(NSString *)tag {
    NSString *version = tag ?: @"";
    if ([version hasPrefix:@"v"] || [version hasPrefix:@"V"]) {
        version = [version substringFromIndex:1];
    }
    return version;
}

- (NSDictionary *)updateInfoFromReleaseJSON:(NSDictionary *)json {
    if (![json isKindOfClass:[NSDictionary class]]) return nil;
    NSString *tag = LCNPStringFromObject(json[@"tag_name"]);
    if (tag.length == 0) return nil;
    NSString *version = [self stripUpdateTag:tag];
    NSMutableArray<NSDictionary *> *dylibs = [NSMutableArray array];
    for (NSDictionary *asset in
         [json[@"assets"] isKindOfClass:[NSArray class]]
             ? json[@"assets"] : @[]) {
        if ([asset isKindOfClass:[NSDictionary class]] &&
            [LCNPStringFromObject(asset[@"name"]).lowercaseString
                hasSuffix:@".dylib"]) {
            [dylibs addObject:asset];
        }
    }
    NSDictionary *chosen = nil;
    NSString *preferred =
        [NSString stringWithFormat:@"LC-iOSNative_v%@.dylib", version];
    for (NSDictionary *asset in dylibs) {
        NSString *name = LCNPStringFromObject(asset[@"name"]);
        if ([name isEqualToString:preferred]) { chosen = asset; break; }
        if (chosen == nil && [name hasPrefix:@"LC-iOSNative"]) {
            chosen = asset;
        }
    }
    if (chosen == nil && dylibs.count == 1) chosen = dylibs.firstObject;
    if (chosen == nil) return nil;
    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    info[@"version"] = version;
    info[@"tag"] = tag;
    info[@"notes"] = LCNPStringFromObject(json[@"body"]) ?: @"";
    info[@"htmlURL"] = LCNPStringFromObject(json[@"html_url"]) ?: @"";
    info[@"downloadURL"] =
        LCNPStringFromObject(chosen[@"browser_download_url"]) ?: @"";
    info[@"apiURL"] = LCNPStringFromObject(chosen[@"url"]) ?: @"";
    if ([chosen[@"size"] isKindOfClass:[NSNumber class]]) {
        info[@"size"] = chosen[@"size"];
    }
    NSString *digest = LCNPStringFromObject(chosen[@"digest"]);
    // digest 前缀大小写不敏感；值必须是 64 位十六进制才认，
    // 否则不写 sha256，安装时按无校验值拒绝（见 installUpdateInfo）。
    if ([digest.lowercaseString hasPrefix:@"sha256:"]) {
        NSString *hex = [[digest substringFromIndex:@"sha256:".length]
            lowercaseString];
        NSCharacterSet *nonHex = [[NSCharacterSet
            characterSetWithCharactersInString:@"0123456789abcdef"]
            invertedSet];
        if (hex.length == 64 &&
            [hex rangeOfCharacterFromSet:nonHex].location == NSNotFound) {
            info[@"sha256"] = hex;
        }
    }
    info[@"isNewer"] = @(LCNPVersionIsNewer(version, LCNPVersion));
    return info;
}

/// 直连 api.github.com 遇 TLS/网络错误（代理或直连被掐时常见，
/// 报错「TLS 错误导致安全连接失败」）不直接判失败：依次换
/// 下载同款 GitHub 镜像前缀重试同一 API 地址。镜像返回的
/// JSON 无法验证真伪（版本号/SHA 都可能被镜像选定），
/// completion 带 usedMirror 标记，安装前按 M9 口径复核。
/// mirrorIndex -1=直连失败转镜像，-2=只直连不转镜像。
- (void)fetchUpdateJSON:(NSURL *)url
            mirrorIndex:(NSInteger)mirrorIndex
             completion:(void (^)(id json, NSInteger status,
                                   NSError *error,
                                   BOOL usedMirror))completion {
    NSArray<NSString *> *prefixes = @[@"https://gh-proxy.com/",
                                      @"https://ghfast.top/",
                                      @"https://mirror.ghproxy.com/"];
    NSURL *attemptURL = url;
    if (mirrorIndex >= 0 && mirrorIndex < (NSInteger)prefixes.count) {
        attemptURL = [NSURL URLWithString:
            [prefixes[mirrorIndex] stringByAppendingString:
                url.absoluteString ?: @""]];
    }
    NSMutableURLRequest *request =
        [self updateRequestForURL:attemptURL accept:nil];
    if (mirrorIndex >= 0) request.timeoutInterval = 15.0;
    __weak typeof(self) weakSelf = self;
    [[[NSURLSession sharedSession] dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *response,
                            NSError *error) {
        NSInteger status = [response isKindOfClass:[NSHTTPURLResponse class]]
            ? ((NSHTTPURLResponse *)response).statusCode : 0;
        id json = nil;
        if (data.length > 0) {
            json = [NSJSONSerialization JSONObjectWithData:data
                options:0 error:NULL];
        }
        // 传输层错误（TLS/断连/超时）或镜像回了非 JSON 时换下一镜像；
        // HTTP 状态码（403/429/404 等）是 GitHub 的真实答复，交回调用方。
        if (mirrorIndex >= -1 &&
            (error != nil || (json == nil && status != 404)) &&
            mirrorIndex + 1 < (NSInteger)prefixes.count) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (strongSelf != nil) {
                [strongSelf fetchUpdateJSON:url
                                mirrorIndex:mirrorIndex + 1
                                 completion:completion];
                return;
            }
        }
        completion(json, status, error, mirrorIndex >= 0);
    }] resume];
}

- (void)fetchUpdateJSON:(NSURL *)url
             completion:(void (^)(id json, NSInteger status,
                                   NSError *error,
                                   BOOL usedMirror))completion {
    [self fetchUpdateJSON:url mirrorIndex:-1 completion:completion];
}

/// 给更新信息打镜像来源标记（安装前复核用），直连不打。
- (NSDictionary *)tagUpdateInfo:(NSDictionary *)info
                     usedMirror:(BOOL)usedMirror {
    if (info == nil || !usedMirror) return info;
    NSMutableDictionary *tagged = [info mutableCopy];
    tagged[@"fromMirror"] = @YES;
    return tagged;
}

/// API 403/429 备用通道：网页 releases/latest 跳转取 tag，
/// expanded_assets 解析 dylib 下载链接与 sha256，照三合一。
- (void)fetchWebFallbackUpdateInfo:
    (void (^)(NSDictionary *info, NSString *errorMessage))completion {
    NSString *latest = [NSString stringWithFormat:
        @"https://github.com/%@/releases/latest?t=%lld", LCNPUpdateRepo,
        (long long)[NSDate date].timeIntervalSince1970];
    NSURLRequest *request = [self updateRequestForURL:
        [NSURL URLWithString:latest] accept:@"text/html"];
    __weak typeof(self) weakSelf = self;
    [[[NSURLSession sharedSession] dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *response,
                            NSError *error) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        NSString *tag = response.URL.lastPathComponent;
        NSString *version = [strongSelf stripUpdateTag:tag];
        NSRegularExpression *versionRegex = [NSRegularExpression
            regularExpressionWithPattern:@"^[0-9]{1,9}(\\.[0-9]{1,9}){0,2}$"
            options:0 error:NULL];
        BOOL versionOK = version.length > 0 &&
            [versionRegex numberOfMatchesInString:version options:0
                range:NSMakeRange(0, version.length)] > 0;
        if (strongSelf == nil || error != nil || tag.length == 0 ||
            [tag isEqualToString:@"latest"] || !versionOK) {
            completion(nil, @"连不上 GitHub（直连与备用通道都失败），请检查网络或代理后重试。");
            return;
        }
        NSString *assetsURL = [NSString stringWithFormat:
            @"https://github.com/%@/releases/expanded_assets/%@",
            LCNPUpdateRepo,
            [tag stringByAddingPercentEncodingWithAllowedCharacters:
                [NSCharacterSet URLPathAllowedCharacterSet]]];
        NSURLRequest *assetsRequest = [strongSelf updateRequestForURL:
            [NSURL URLWithString:assetsURL] accept:@"text/html"];
        [[[NSURLSession sharedSession] dataTaskWithRequest:assetsRequest
            completionHandler:^(NSData *assetsData,
                                NSURLResponse *assetsResponse,
                                NSError *assetsError) {
            NSString *html = assetsData.length > 0
                ? [[NSString alloc] initWithData:assetsData
                    encoding:NSUTF8StringEncoding] : nil;
            NSString *download = nil;
            NSString *digest = nil;
            if (html.length > 0) {
                NSString *escapedRepo = [NSRegularExpression
                    escapedPatternForString:LCNPUpdateRepo];
                NSString *pattern = [NSString stringWithFormat:
                    @"href=\"(/%@/releases/download/[^\"]+\\.dylib)\"",
                    escapedRepo];
                NSRegularExpression *linkRegex = [NSRegularExpression
                    regularExpressionWithPattern:pattern options:0 error:NULL];
                NSArray<NSTextCheckingResult *> *matches = [linkRegex
                    matchesInString:html options:0
                    range:NSMakeRange(0, html.length)];
                NSString *preferred = [NSString stringWithFormat:
                    @"LC-iOSNative_v%@.dylib", version];
                NSRange chosenRange = NSMakeRange(NSNotFound, 0);
                for (NSTextCheckingResult *match in matches) {
                    if (match.numberOfRanges < 2) continue;
                    NSString *path =
                        [html substringWithRange:[match rangeAtIndex:1]];
                    if (download.length == 0 ||
                        [path.lastPathComponent isEqualToString:preferred] ||
                        ([path.lastPathComponent
                            hasPrefix:@"LC-iOSNative"] &&
                         ![download.lastPathComponent
                            hasPrefix:@"LC-iOSNative"])) {
                        download = [@"https://github.com"
                            stringByAppendingString:path];
                        chosenRange = match.range;
                        if ([path.lastPathComponent
                                isEqualToString:preferred]) break;
                    }
                }
                if (download.length > 0 &&
                    chosenRange.location != NSNotFound) {
                    NSUInteger from = chosenRange.location;
                    NSUInteger length = MIN((NSUInteger)4000,
                                            html.length - from);
                    NSRegularExpression *shaRegex = [NSRegularExpression
                        regularExpressionWithPattern:
                            @"sha256:([0-9a-fA-F]{64})"
                        options:0 error:NULL];
                    NSTextCheckingResult *shaMatch = [shaRegex
                        firstMatchInString:html options:0
                        range:NSMakeRange(from, length)];
                    if (shaMatch != nil && shaMatch.numberOfRanges > 1) {
                        digest = [[html substringWithRange:
                            [shaMatch rangeAtIndex:1]] lowercaseString];
                    }
                }
            }
            if (assetsError != nil || download.length == 0 ||
                digest.length != 64) {
                completion(nil,
                    @"连不上 GitHub（备用通道未取到安装包信息），请检查网络或代理后重试。");
                return;
            }
            completion(@{
                @"version": version,
                @"tag": tag,
                @"notes": @"（备用通道获取，未包含更新说明）",
                @"downloadURL": download,
                @"sha256": digest,
                @"htmlURL": [NSString stringWithFormat:
                    @"https://github.com/%@/releases/tag/%@",
                    LCNPUpdateRepo, tag],
                @"isNewer": @(LCNPVersionIsNewer(version, LCNPVersion)),
            }, nil);
        }] resume];
    }] resume];
}

- (void)finishUpdateCheckWithInfo:(NSDictionary *)info
                     errorMessage:(NSString *)errorMessage
                           manual:(BOOL)manual {
    dispatch_async(dispatch_get_main_queue(), ^{
        self.checkingUpdate = NO;
        if (info != nil) self.latestUpdateInfo = info;
        [self lcnp_reloadUpdateTableIfLoaded];
        if (info == nil) {
            if (manual) {
                LCNPShowAlert(self, @"检查失败",
                    errorMessage.length > 0 ? errorMessage
                        : @"检查更新失败，请稍后重试。");
            }
            return;
        }
        if ([info[@"isNewer"] boolValue]) {
            if (manual) {
                [self presentPluginUpdateAlert];
            } else if ([self autoCheckUpdateEnabled] &&
                ![[self skippedUpdateVersion]
                    isEqualToString:info[@"version"]]) {
                // 桌面可能正弹更新内容或被客体盖住：挂待弹窗，
                // 等桌面空出来再弹，不丢这次自动检测结果。
                self.pendingAutoUpdateAlert = YES;
                self.pendingAutoUpdateAlertAttempts = 0;
                [self presentPendingAutoUpdateAlertWhenAvailable];
            }
        } else if (manual) {
            LCNPShowAlert(self, @"已是最新",
                [NSString stringWithFormat:@"当前 v%@ 已是最新。",
                    LCNPVersion]);
        }
    });
}

- (void)checkPluginUpdateManual:(BOOL)manual {
    if (self.checkingUpdate) return;
    self.checkingUpdate = YES;
    [self lcnp_reloadUpdateTableIfLoaded];
    NSString *urlString = [NSString stringWithFormat:
        @"https://api.github.com/repos/%@/releases/latest?t=%lld",
        LCNPUpdateRepo,
        (long long)[NSDate date].timeIntervalSince1970];
    __weak typeof(self) weakSelf = self;
    [self fetchUpdateJSON:[NSURL URLWithString:urlString]
               completion:^(id json, NSInteger status, NSError *error,
                     BOOL usedMirror) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf == nil) return;
        // 限流，或直连+镜像全遇 TLS/网络错误：走网页备用通道
        // （github.com 与 api.github.com 不是同一条连接，可能通）。
        if (status == 403 || status == 429 || error != nil) {
            [strongSelf fetchWebFallbackUpdateInfo:
                ^(NSDictionary *info, NSString *message) {
                [strongSelf finishUpdateCheckWithInfo:info
                    errorMessage:message manual:manual];
            }];
            return;
        }
        if (status == 404) {
            // latest 没有正式版时扫最近发布（含预发布里带本插件的）。
            NSString *listURL = [NSString stringWithFormat:
                @"https://api.github.com/repos/%@/releases?per_page=8",
                LCNPUpdateRepo];
            [strongSelf fetchUpdateJSON:[NSURL URLWithString:listURL]
                completion:^(id list, NSInteger listStatus,
                             NSError *listError,
                             BOOL listUsedMirror) {
                if (listStatus == 403 || listStatus == 429 ||
                    listError != nil) {
                    [strongSelf fetchWebFallbackUpdateInfo:
                        ^(NSDictionary *info, NSString *message) {
                        [strongSelf finishUpdateCheckWithInfo:info
                            errorMessage:message manual:manual];
                    }];
                    return;
                }
                NSDictionary *found = nil;
                if ([list isKindOfClass:[NSArray class]]) {
                    for (NSDictionary *item in (NSArray *)list) {
                        if (![item isKindOfClass:[NSDictionary class]] ||
                            [item[@"draft"] boolValue]) continue;
                        found = [strongSelf
                            updateInfoFromReleaseJSON:item];
                        if (found != nil) break;
                    }
                }
                if (found != nil) {
                    found = [strongSelf tagUpdateInfo:found
                                           usedMirror:listUsedMirror];
                    [strongSelf finishUpdateCheckWithInfo:found
                        errorMessage:nil manual:manual];
                } else if (manual && listStatus < 400) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        strongSelf.checkingUpdate = NO;
                        [strongSelf lcnp_reloadUpdateTableIfLoaded];
                        LCNPShowAlert(strongSelf, @"已是最新",
                            [NSString stringWithFormat:
                                @"暂无更新，当前 v%@ 已是最新正式版。",
                                LCNPVersion]);
                    });
                } else {
                    [strongSelf finishUpdateCheckWithInfo:nil
                        errorMessage:listError.localizedDescription
                            ?: @"没有找到该仓库的 Release。"
                        manual:manual];
                }
            }];
            return;
        }
        if (error != nil || status < 200 || status >= 300 ||
            ![json isKindOfClass:[NSDictionary class]]) {
            [strongSelf finishUpdateCheckWithInfo:nil
                errorMessage:error.localizedDescription
                    ?: [NSString stringWithFormat:
                        @"检查更新失败（HTTP %ld）。", (long)status]
                manual:manual];
            return;
        }
        NSDictionary *info = [strongSelf
            tagUpdateInfo:[strongSelf updateInfoFromReleaseJSON:json]
               usedMirror:usedMirror];
        if (info == nil) {
            [strongSelf finishUpdateCheckWithInfo:nil
                errorMessage:@"最新 Release 中没有 LC-iOSNative 插件。"
                manual:manual];
            return;
        }
        [strongSelf finishUpdateCheckWithInfo:info
            errorMessage:nil manual:manual];
    }];
}

// 在线更新说明照默认弹窗简介排版：每条「• 」圆点、句末句号。
// limit 为 0 时不限条数（查看完整说明用），弹窗摘录仍只取前 3 条。
- (NSString *)formattedUpdateNotes:(NSString *)notes
                             limit:(NSUInteger)limit {
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    // GitHub 简介正文是 CRLF 换行，空行只剩一个 \r；
    // 先统一换行并按空白+换行裁剪，否则空行会变成只有圆点的空条。
    NSString *normalized = [[notes
        stringByReplacingOccurrencesOfString:@"\r\n" withString:@"\n"]
        stringByReplacingOccurrencesOfString:@"\r" withString:@"\n"];
    for (NSString *raw in [normalized componentsSeparatedByString:@"\n"]) {
        NSString *line = [raw stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        while ([line hasPrefix:@"#"] || [line hasPrefix:@"-"] ||
               [line hasPrefix:@"*"] || [line hasPrefix:@">"] ||
               [line hasPrefix:@"•"]) {
            line = [[line substringFromIndex:1]
                stringByTrimmingCharactersInSet:
                    [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        }
        line = [line stringByReplacingOccurrencesOfString:@"**"
                                               withString:@""];
        line = [line stringByReplacingOccurrencesOfString:@"`"
                                               withString:@""];
        // 只剩标点的行（如孤立句号）同样跳过，不生成空圆点条。
        NSString *contentOnly = [line stringByTrimmingCharactersInSet:
            [NSCharacterSet characterSetWithCharactersInString:
                @"。．.!！?？·•-—_~ \t"]];
        if (contentOnly.length == 0 ||
            [line isEqualToString:@"更新内容"] ||
            [line isEqualToString:@"更新内容："]) continue;
        if (![line hasSuffix:@"。"] && ![line hasSuffix:@"."] &&
            ![line hasSuffix:@"！"] && ![line hasSuffix:@"!"] &&
            ![line hasSuffix:@"？"] && ![line hasSuffix:@"?"]) {
            line = [line stringByAppendingString:@"。"];
        }
        [lines addObject:[@"• " stringByAppendingString:line]];
        if (limit > 0 && lines.count >= limit) break;
    }
    return [lines componentsJoinedByString:@"\n"];
}

- (NSString *)updateNotesExcerpt:(NSString *)notes {
    return [self formattedUpdateNotes:notes limit:3];
}

// 在线更新弹窗与默认弹窗同一套格式：标题蓝色居中加粗，
// 版本号行与「更新内容：」小标题红色，更新简介正文保持黑字
// （labelColor 自适应深色模式），左对齐、圆点悬挂缩进。
// UIAlertController 无公开富文本接口，走 KVC 并兜底，
// 失败时保留纯文本标题/正文（圆点与句号已在正文里）照常弹出。
- (void)applyUpdateAlertStyle:(UIAlertController *)alert
                        title:(NSString *)title
                      message:(NSString *)message {
    @try {
        NSMutableParagraphStyle *titleStyle =
            [[NSMutableParagraphStyle alloc] init];
        titleStyle.alignment = NSTextAlignmentCenter;
        titleStyle.lineSpacing = 2.0;
        NSMutableParagraphStyle *versionStyle =
            [[NSMutableParagraphStyle alloc] init];
        versionStyle.alignment = NSTextAlignmentLeft;
        versionStyle.paragraphSpacing = 6.0;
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
                NSForegroundColorAttributeName: [UIColor systemBlueColor],
                NSParagraphStyleAttributeName: titleStyle,
                NSKernAttributeName: @0.2,
            }];
        NSMutableAttributedString *attributedMessage =
            [[NSMutableAttributedString alloc] initWithString:message
                attributes:@{
                    NSFontAttributeName: bodyFont,
                    NSForegroundColorAttributeName:
                        [UIColor secondaryLabelColor],
                    NSParagraphStyleAttributeName: versionStyle,
                }];
        NSRange headingRange = [message rangeOfString:@"更新内容："];
        if (headingRange.location != NSNotFound) {
            // 版本号行（小标题之前）红字；「更新内容：」小标题红字保留；
            // 更新简介正文保持黑字，不再整段红。
            if (headingRange.location > 0) {
                [attributedMessage addAttributes:@{
                    NSForegroundColorAttributeName:
                        [UIColor systemRedColor],
                    NSParagraphStyleAttributeName: versionStyle,
                } range:NSMakeRange(0, headingRange.location)];
            }
            NSRange bodyRange = NSMakeRange(NSMaxRange(headingRange),
                message.length - NSMaxRange(headingRange));
            if (bodyRange.length > 0) {
                [attributedMessage addAttributes:@{
                    NSForegroundColorAttributeName: [UIColor labelColor],
                    NSParagraphStyleAttributeName: bodyStyle,
                } range:bodyRange];
            }
            [attributedMessage addAttributes:@{
                NSFontAttributeName: headingFont,
                NSForegroundColorAttributeName: [UIColor systemRedColor],
                NSParagraphStyleAttributeName: headingStyle,
                NSKernAttributeName: @0.3,
            } range:headingRange];
        } else if (message.length > 0) {
            // 无「更新内容：」小标题的弹窗（如需要重启）：
            // 简介整段红字、左对齐，不套圆点悬挂缩进。
            [attributedMessage addAttributes:@{
                NSForegroundColorAttributeName: [UIColor systemRedColor],
                NSParagraphStyleAttributeName: versionStyle,
            } range:NSMakeRange(0, message.length)];
        }
        [alert setValue:attributedTitle forKey:@"attributedTitle"];
        [alert setValue:attributedMessage forKey:@"attributedMessage"];
        LCNPStabilizeAlertBackground(alert.view);
    } @catch (NSException *exception) {
    }
}

- (void)presentFullUpdateNotes {
    NSDictionary *info = self.latestUpdateInfo;
    if (info == nil) return;
    NSString *body = [self formattedUpdateNotes:info[@"notes"] ?: @""
                                          limit:0];
    if (body.length == 0) body = @"• 该版本没有提供更新说明。";
    NSString *title = [NSString stringWithFormat:
        @"LC-iOSNative_v%@", info[@"version"] ?: @""];
    NSString *message = [@"更新内容：\n" stringByAppendingString:body];
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:title
            message:message preferredStyle:UIAlertControllerStyleAlert];
    [self applyUpdateAlertStyle:alert title:title message:message];
    [alert addAction:[UIAlertAction actionWithTitle:@"好"
        style:UIAlertActionStyleDefault handler:nil]];
    // 标题真居中：呈现前后各找一次标题标签撑宽居中。
    void (^centerAlertTitle)(void) = ^{
        @try {
            [alert.view layoutIfNeeded];
            LCNPSettingsCenterAlertTitleLabel(alert.view, title);
        } @catch (NSException *exception) {
        }
    };
    centerAlertTitle();
    [self presentViewController:alert animated:YES
                     completion:centerAlertTitle];
    dispatch_async(dispatch_get_main_queue(), centerAlertTitle);
}

- (void)presentPendingAutoUpdateAlertWhenAvailable {
    if (!self.pendingAutoUpdateAlert) return;
    NSDictionary *info = self.latestUpdateInfo;
    if (![self autoCheckUpdateEnabled] || info == nil ||
        ![info[@"isNewer"] boolValue] ||
        [[self skippedUpdateVersion] isEqualToString:info[@"version"]]) {
        self.pendingAutoUpdateAlert = NO;
        return;
    }
    UIViewController *presenter = [self lcnp_effectiveUpdatePresenter];
    BOOL presenterReady = presenter != nil &&
        presenter.view.window != nil && !presenter.view.window.hidden &&
        presenter.view.window.isKeyWindow &&
        presenter.presentedViewController == nil &&
        !presenter.isBeingDismissed;
    if (!presenterReady) {
        // 最多等约 5 分钟（更新内容弹窗/客体盖住桌面期间），
        // 超时放弃，下次进程打开桌面再自动检测。
        if (++self.pendingAutoUpdateAlertAttempts > 375) {
            self.pendingAutoUpdateAlert = NO;
            return;
        }
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
            (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [weakSelf presentPendingAutoUpdateAlertWhenAvailable];
        });
        return;
    }
    [self presentPluginUpdateAlert];
}

- (void)presentPluginUpdateAlert {
    NSDictionary *info = self.latestUpdateInfo;
    UIViewController *presenter = [self lcnp_effectiveUpdatePresenter];
    if (info == nil || ![info[@"isNewer"] boolValue] ||
        presenter.presentedViewController != nil) return;
    self.pendingAutoUpdateAlert = NO;
    NSString *excerpt = [self updateNotesExcerpt:info[@"notes"] ?: @""];
    NSString *message = [NSString stringWithFormat:@"v%@  →  v%@",
        LCNPVersion, info[@"version"] ?: @"?"];
    if (excerpt.length > 0) {
        message = [message stringByAppendingFormat:
            @"\n\n更新内容：\n%@", excerpt];
    }
    NSString *title = @"插件有新版可更新";
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:title message:message
            preferredStyle:UIAlertControllerStyleAlert];
    [self applyUpdateAlertStyle:alert
                          title:title message:message];
    [alert addAction:[UIAlertAction actionWithTitle:@"稍后"
        style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    NSString *skipVersion = info[@"version"];
    [alert addAction:[UIAlertAction actionWithTitle:@"跳过此版本"
        style:UIAlertActionStyleDefault
        handler:^(UIAlertAction *action) {
            [weakSelf setSkippedUpdateVersion:skipVersion];
            [weakSelf lcnp_reloadUpdateTableIfLoaded];
        }]];
    if ([info[@"notes"] length] > 0) {
        [alert addAction:[UIAlertAction
            actionWithTitle:@"查看完整说明"
            style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *action) {
                [weakSelf presentFullUpdateNotes];
            }]];
    }
    UIAlertAction *update = [UIAlertAction
        actionWithTitle:@"立即更新" style:UIAlertActionStyleDefault
        handler:^(UIAlertAction *action) {
            [weakSelf installUpdateInfo:info restoring:NO];
        }];
    [alert addAction:update];
    alert.preferredAction = update;
    // 标题居中：呈现前后各找一次标题标签强制居中。
    void (^centerAlertTitle)(void) = ^{
        @try {
            [alert.view layoutIfNeeded];
            LCNPSettingsCenterAlertTitleLabel(alert.view, title);
        } @catch (NSException *exception) {
        }
    };
    centerAlertTitle();
    [self presentViewController:alert animated:YES
                     completion:centerAlertTitle];
    dispatch_async(dispatch_get_main_queue(), centerAlertTitle);
}

- (void)refreshPreviousUpdateInfo {
    if (self.previousUpdateInfo != nil ||
        self.previousUpdateFetchAttempted ||
        self.previousUpdateFetchInFlight) return;
    self.previousUpdateFetchInFlight = YES;
    NSString *urlString = [NSString stringWithFormat:
        @"https://api.github.com/repos/%@/releases?per_page=20",
        LCNPUpdateRepo];
    __weak typeof(self) weakSelf = self;
    [self fetchUpdateJSON:[NSURL URLWithString:urlString]
               completion:^(id list, NSInteger status, NSError *error,
                            BOOL usedMirror) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf == nil) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            strongSelf.previousUpdateFetchInFlight = NO;
            if (![list isKindOfClass:[NSArray class]] ||
                status < 200 || status >= 300) {
                // 拉取失败不记 attempted，下次进页/点按可重试。
                strongSelf.previousUpdateFetchFailed = YES;
                return;
            }
            strongSelf.previousUpdateFetchAttempted = YES;
            strongSelf.previousUpdateFetchFailed = NO;
            NSDictionary *best = nil;
            for (NSDictionary *item in (NSArray *)list) {
                if (![item isKindOfClass:[NSDictionary class]] ||
                    [item[@"draft"] boolValue] ||
                    [item[@"prerelease"] boolValue]) continue;
                NSDictionary *info = [strongSelf
                    updateInfoFromReleaseJSON:item];
                if (info == nil ||
                    !LCNPVersionIsNewer(LCNPVersion, info[@"version"])) {
                    continue;
                }
                if (best == nil ||
                    LCNPVersionIsNewer(info[@"version"],
                                       best[@"version"])) {
                    best = info;
                }
            }
            if (best != nil) {
                strongSelf.previousUpdateInfo =
                    [strongSelf tagUpdateInfo:best
                                   usedMirror:usedMirror];
            }
            [strongSelf lcnp_reloadUpdateTableIfLoaded];
        });
    }];
}

/// 旧版备份统一放 Documents/LC-iOSNative/backup/ 子文件夹，
/// 不直接散在 LC-iOSNative 根目录。插件 dylib 本身不动，
/// 仍在 Tweaks 根目录加载位置。
- (NSString *)lcnp_backupDirectoryPath {
    NSString *documents = [NSSearchPathForDirectoriesInDomains(
        NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
    if (documents.length == 0) return nil;
    return [[documents stringByAppendingPathComponent:@"LC-iOSNative"]
        stringByAppendingPathComponent:@"backup"];
}

/// 旧位置备份名严格认：LC-iOSNative.dylib /
/// LC-iOSNative_v<数字点版本>.dylib，其余文件一律不碰
/// （壁纸、SourceBox 等数据都在同根下，绝不误迁）。
- (BOOL)lcnp_isLegacyBackupName:(NSString *)name {
    if ([name isEqualToString:@"LC-iOSNative.dylib"]) return YES;
    if (![name hasPrefix:@"LC-iOSNative_v"] ||
        ![name hasSuffix:@".dylib"]) {
        return NO;
    }
    NSString *version = [name substringWithRange:NSMakeRange(
        @"LC-iOSNative_v".length,
        name.length - @"LC-iOSNative_v".length - @".dylib".length)];
    if (version.length == 0) return NO;
    NSCharacterSet *allowed = [NSCharacterSet
        characterSetWithCharactersInString:@"0123456789."];
    return [version rangeOfCharacterFromSet:
        [allowed invertedSet]].location == NSNotFound;
}

/// 旧位置（Documents/LC-iOSNative/ 根下）备份兼容迁移进
/// backup/：复制到唯一临时名、核实大小一致、rename 落位后
/// 才删旧份；同名已有备份时取修改时间较新一份，失败保留
/// 旧份下次再迁。符号链接/目录不碰。
- (void)lcnp_migrateLegacyBackups {
    NSString *backupDirectory = [self lcnp_backupDirectoryPath];
    if (backupDirectory.length == 0) return;
    NSString *legacyDirectory =
        [backupDirectory stringByDeletingLastPathComponent];
    NSFileManager *fileManager = [NSFileManager defaultManager];
    NSArray<NSString *> *names = [fileManager
        contentsOfDirectoryAtPath:legacyDirectory error:NULL];
    BOOL hasLegacy = NO;
    for (NSString *name in names) {
        if ([self lcnp_isLegacyBackupName:name]) {
            hasLegacy = YES;
            break;
        }
    }
    if (!hasLegacy) return;
    if (![fileManager createDirectoryAtPath:backupDirectory
                withIntermediateDirectories:YES
                                 attributes:nil error:NULL]) {
        return;
    }
    for (NSString *name in names) {
        if (![self lcnp_isLegacyBackupName:name]) continue;
        NSString *legacyPath = [legacyDirectory
            stringByAppendingPathComponent:name];
        struct stat legacyStat;
        if (lstat(legacyPath.fileSystemRepresentation,
                  &legacyStat) != 0 ||
            !S_ISREG(legacyStat.st_mode)) {
            continue;
        }
        NSString *targetPath = [backupDirectory
            stringByAppendingPathComponent:name];
        struct stat targetStat;
        BOOL targetExists = lstat(
            targetPath.fileSystemRepresentation, &targetStat) == 0;
        if (targetExists && !S_ISREG(targetStat.st_mode)) continue;
        if (targetExists &&
            targetStat.st_mtime >= legacyStat.st_mtime) {
            // backup/ 里已有同名且不旧于旧份：旧份是重复散文件，
            // 核实目标是普通文件后清掉旧份，根目录收干净。
            [fileManager removeItemAtPath:legacyPath error:NULL];
            continue;
        }
        NSString *tempPath = [backupDirectory
            stringByAppendingPathComponent:
                [NSString stringWithFormat:@".lc-backup-migrate-%@.dylib",
                    [NSUUID UUID].UUIDString]];
        BOOL moved = [fileManager copyItemAtPath:legacyPath
                                          toPath:tempPath
                                           error:NULL];
        struct stat tempStat;
        moved = moved &&
            lstat(tempPath.fileSystemRepresentation, &tempStat) == 0 &&
            S_ISREG(tempStat.st_mode) &&
            tempStat.st_size == legacyStat.st_size &&
            rename(tempPath.fileSystemRepresentation,
                   targetPath.fileSystemRepresentation) == 0;
        if (moved) {
            [fileManager removeItemAtPath:legacyPath error:NULL];
        } else {
            [fileManager removeItemAtPath:tempPath error:NULL];
        }
    }
}

/// 还原上一版本先读 backup/ 本地备份（旧位置先迁移再读）：
/// 文件名版本对上且是 arm64 dylib 才用；本地备份是已签名
/// 副本，SHA 与 Release 原包不同，不拿 Release SHA 卡它。
/// 没有本地备份返回 nil，还原走原下载路径。
- (NSData *)lcnp_localBackupDataForVersion:(NSString *)version {
    if (version.length == 0) return nil;
    [self lcnp_migrateLegacyBackups];
    NSString *backupDirectory = [self lcnp_backupDirectoryPath];
    if (backupDirectory.length == 0) return nil;
    NSString *path = [backupDirectory stringByAppendingPathComponent:
        [NSString stringWithFormat:@"LC-iOSNative_v%@.dylib", version]];
    struct stat statInfo;
    if (lstat(path.fileSystemRepresentation, &statInfo) != 0 ||
        !S_ISREG(statInfo.st_mode)) {
        return nil;
    }
    NSData *data = [NSData dataWithContentsOfFile:path];
    return [self dataIsArm64Dylib:data] ? data : nil;
}

- (void)presentRestorePreviousVersion {
    // 旧位置备份先迁进 backup/，还原读 backup。
    [self lcnp_migrateLegacyBackups];
    NSDictionary *info = self.previousUpdateInfo;
    if (info == nil) {
        BOOL failed = self.previousUpdateFetchFailed;
        BOOL attempted = self.previousUpdateFetchAttempted;
        [self refreshPreviousUpdateInfo];
        LCNPShowAlert(self, @"恢复失败",
            attempted && !failed
                ? [NSString stringWithFormat:
                    @"没有可恢复的上一版本（当前 v%@ 之前没有正式版）。",
                    LCNPVersion]
                : @"上一版本信息还没拉到（网络或限流），"
                  @"已重新拉取，请稍后再点恢复上一版本。");
        return;
    }
    NSString *title = [NSString stringWithFormat:
        @"恢复上一版本(v%@)", info[@"version"] ?: @""];
    NSString *message = [NSString stringWithFormat:
        @"当前版本 v%@ 将恢复为 v%@。当前版本会自动备份到 "
        @"Documents/LC-iOSNative/backup 文件夹，恢复后需重启 "
        @"LiveContainer 生效。",
        LCNPVersion, info[@"version"] ?: @""];
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:title
            message:message
            preferredStyle:UIAlertControllerStyleAlert];
    // 与更新弹窗同一套格式：标题蓝色、简介整段红色。
    [self applyUpdateAlertStyle:alert title:title message:message];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消"
        style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    UIAlertAction *restore = [UIAlertAction
        actionWithTitle:[NSString stringWithFormat:
            @"恢复上一版本(v%@)", info[@"version"] ?: @""]
        style:UIAlertActionStyleDefault
        handler:^(UIAlertAction *action) {
            [weakSelf installUpdateInfo:info restoring:YES];
        }];
    [alert addAction:restore];
    alert.preferredAction = restore;
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark 插件更新下载安装

- (BOOL)dataIsArm64Dylib:(NSData *)data {
    if (data.length < 32) return NO;
    uint32_t magic = 0, cpuType = 0, fileType = 0;
    [data getBytes:&magic range:NSMakeRange(0, 4)];
    [data getBytes:&cpuType range:NSMakeRange(4, 4)];
    [data getBytes:&fileType range:NSMakeRange(12, 4)];
    // MH_MAGIC_64 / CPU_TYPE_ARM64 / MH_DYLIB（小端主机直读）。
    return magic == 0xfeedfacf && cpuType == 0x0100000c && fileType == 6;
}

- (NSString *)sha256HexOfData:(NSData *)data {
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *hex = [NSMutableString string];
    for (NSInteger i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) {
        [hex appendFormat:@"%02x", digest[i]];
    }
    return hex;
}

/// 更新包 SHA-256 必须是 64 位十六进制，缺失/格式不对一律不安装。
- (BOOL)isValidUpdateSHA256:(NSString *)sha {
    if (sha.length != 64) return NO;
    NSCharacterSet *nonHex = [[NSCharacterSet
        characterSetWithCharactersInString:@"0123456789abcdefABCDEF"]
        invertedSet];
    return [sha rangeOfCharacterFromSet:nonHex].location == NSNotFound;
}

/// 更新下载地址只认本仓库的 GitHub Release：API 资产地址
/// （api.github.com/repos/<本仓库>/...）或网页下载地址
/// （github.com/<本仓库>/releases/download/...）。GitHub 之后的
/// 重定向目标不查，内容由 SHA-256 兜底校验。
- (BOOL)isTrustedUpdateDownloadURLString:(NSString *)urlString {
    NSURL *url = [NSURL URLWithString:urlString ?: @""];
    if (url == nil ||
        ![url.scheme.lowercaseString isEqualToString:@"https"]) {
        return NO;
    }
    NSString *host = url.host.lowercaseString ?: @"";
    NSString *path = url.path ?: @"";
    if ([host isEqualToString:@"api.github.com"]) {
        return [path hasPrefix:[NSString stringWithFormat:
            @"/repos/%@/", LCNPUpdateRepo]];
    }
    if ([host isEqualToString:@"github.com"]) {
        return [path hasPrefix:[NSString stringWithFormat:
            @"/%@/releases/download/", LCNPUpdateRepo]];
    }
    return NO;
}

- (NSArray<NSURL *> *)updateTweakDirectoryURLs {
    return LCNPSettingsTweakDirectoryURLs();
}

- (NSURL *)installedPluginURL {
    NSFileManager *fileManager = [NSFileManager defaultManager];
    // 先认当前进程实际加载的那份（照三合一 dladdr 口径）：扫目录
    // 取第一份会猜错目录——私有/应用组各有一份时换掉没在用的那份，
    // 重启后加载的还是旧的，甚至镜像同步把新版清掉、模块里消失。
    Dl_info loadedInfo;
    IMP selfIMP = [self methodForSelector:@selector(installedPluginURL)];
    if (selfIMP != NULL &&
        dladdr((const void *)selfIMP, &loadedInfo) &&
        loadedInfo.dli_fname != NULL) {
        NSString *loadedPath =
            [NSString stringWithUTF8String:loadedInfo.dli_fname];
        NSString *loadedName = loadedPath.lastPathComponent;
        NSString *loadedBase = [loadedName hasSuffix:@".disabled"]
            ? [loadedName substringToIndex:
                loadedName.length - @".disabled".length]
            : loadedName;
        if ([loadedBase hasPrefix:@"LC-iOSNative"] &&
            [loadedBase.lowercaseString hasSuffix:@".dylib"] &&
            [loadedPath.lowercaseString containsString:@"/tweaks/"] &&
            [fileManager fileExistsAtPath:loadedPath]) {
            return [NSURL fileURLWithPath:loadedPath];
        }
    }
    // 兜底扫描三种放法：新版 LC 宿主插件在 Tweaks/UIAddOns、
    // 客体全局在 Tweaks/global、旧版 LC 在 Tweaks 根目录。
    // dladdr 认不到时按 UIAddOns → 根目录 → global 顺序找，
    // 文件名带当前版本号的优先。
    NSString *preferredName = [NSString stringWithFormat:
        @"LC-iOSNative_v%@.dylib", LCNPVersion];
    NSURL *fallback = nil;
    for (NSString *layout in @[@"UIAddOns", @"", @"global"]) {
        for (NSURL *root in [self updateTweakDirectoryURLs]) {
            NSURL *directory = layout.length > 0
                ? [root URLByAppendingPathComponent:layout isDirectory:YES]
                : root;
            NSArray<NSURL *> *entries = [fileManager
                contentsOfDirectoryAtURL:directory
              includingPropertiesForKeys:nil options:0 error:NULL];
            for (NSURL *entry in entries) {
                NSString *name = entry.lastPathComponent;
                NSString *base = [name hasSuffix:@".disabled"]
                    ? [name substringToIndex:
                        name.length - @".disabled".length]
                    : name;
                if (![base hasPrefix:@"LC-iOSNative"] ||
                    ![base.lowercaseString hasSuffix:@".dylib"]) {
                    continue;
                }
                if ([base isEqualToString:preferredName]) return entry;
                if (fallback == nil) fallback = entry;
            }
        }
        if (fallback != nil) return fallback;
    }
    return nil;
}

- (void)patchUpdateRPathAtURL:(NSURL *)url {
    LCNPSettingsPatchRPathAtFileURL(url);
}

- (void)presentUpdateRestartPrompt:(NSString *)message {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"需要重启" message:message
            preferredStyle:UIAlertControllerStyleAlert];
    // 与在线更新/默认弹窗同一套：标题蓝字、简介红字；
    // 「立即重启」设为首选按钮，系统给蓝色底白字（同「立即更新」）。
    [self applyUpdateAlertStyle:alert title:@"需要重启" message:message];
    [alert addAction:[UIAlertAction actionWithTitle:@"稍后"
        style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    UIAlertAction *restart = [UIAlertAction actionWithTitle:@"立即重启"
        style:UIAlertActionStyleDefault
        handler:^(UIAlertAction *action) {
            Class shared = NSClassFromString(@"LCSharedUtils");
            SEL launcher =
                NSSelectorFromString(@"launchToGuestAppWithClassicMode:");
            BOOL accepted = NO;
            if (LCNPClassMethodSignatureMatches(shared, launcher,
                                                "B@:Q|c@:Q")) {
                NSUserDefaults *defaults =
                    [NSUserDefaults standardUserDefaults];
                [defaults setObject:@"ui" forKey:@"selected"];
                [defaults removeObjectForKey:@"selectedContainer"];
                [defaults removeObjectForKey:@"launchAppUrlScheme"];
                [defaults setBool:NO forKey:@"LCOpenSideStore"];
                [defaults synchronize];
                @try {
                    accepted = ((BOOL (*)(id, SEL, NSUInteger))objc_msgSend)(
                        (id)shared, launcher, 0);
                } @catch (NSException *exception) {
                    accepted = NO;
                }
            }
            if (!accepted) {
                LCNPShowAlert(weakSelf, @"未能自动重启",
                    @"请从多任务中划掉 LiveContainer 后再打开。");
            }
        }];
    [alert addAction:restart];
    alert.preferredAction = restart;
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)installUpdateInfo:(NSDictionary *)info restoring:(BOOL)restoring {
    if (self.installingUpdate || info == nil) return;
    if (restoring) {
        // 还原先读 backup/ 本地备份（旧位置兼容迁移后读）：
        // 有对应版本直接替换签名，不用下载；没有才走下面
        // GitHub 下载路径。当前版本备份仍由替换流程写进
        // backup/，备份失败中止替换的口径不变。
        NSData *localData = [self lcnp_localBackupDataForVersion:
            LCNPStringFromObject(info[@"version"])];
        if (localData.length > 0) {
            NSURL *destination = [self installedPluginURL];
            if (destination == nil) {
                LCNPShowAlert(self, @"恢复失败",
                    @"未在 Tweaks 中找到 LC-iOSNative 插件。"
                    @"请先通过模块页导入一次。");
                return;
            }
            self.installingUpdate = YES;
            [self replacePluginWithData:localData
                            destination:destination
                                   info:info
                              restoring:YES];
            return;
        }
    }
    if ([info[@"fromMirror"] boolValue]) {
        // 镜像通道完整性兜底：非恢复场景拒绝不高于当前版本的
        // 「更新」（防镜像降级/重放）；其余先直连复核同一 tag，
        // 直连拿到就以直连信息为准，直连不通才用镜像信息
        // （版本已高于当前/恢复为用户明确选择，残余信任镜像）。
        if (!restoring &&
            !LCNPVersionIsNewer(info[@"version"], LCNPVersion)) {
            LCNPShowAlert(self, @"更新失败",
                @"镜像返回的版本不高于当前版本，已取消安装。"
                @"请检查网络或代理后重新检查更新。");
            return;
        }
        NSString *tag = LCNPStringFromObject(info[@"tag"]) ?: @"";
        if (tag.length == 0) {
            LCNPShowAlert(self, @"更新失败",
                @"镜像返回的版本信息不完整，已取消安装。");
            return;
        }
        self.installingUpdate = YES;
        NSString *verifyURL = [NSString stringWithFormat:
            @"https://api.github.com/repos/%@/releases/tags/%@",
            LCNPUpdateRepo,
            [tag stringByAddingPercentEncodingWithAllowedCharacters:
                [NSCharacterSet URLPathAllowedCharacterSet]]];
        __weak typeof(self) weakSelf = self;
        [self fetchUpdateJSON:[NSURL URLWithString:verifyURL]
                  mirrorIndex:-2
                   completion:^(id json, NSInteger status,
                                NSError *error, BOOL usedMirror) {
            dispatch_async(dispatch_get_main_queue(), ^{
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (strongSelf == nil) return;
                strongSelf.installingUpdate = NO;
                NSDictionary *direct = nil;
                if ([json isKindOfClass:[NSDictionary class]] &&
                    status >= 200 && status < 300) {
                    direct = [strongSelf
                        updateInfoFromReleaseJSON:json];
                }
                if (direct != nil &&
                    [direct[@"version"]
                        isEqualToString:info[@"version"]]) {
                    [strongSelf installUpdateInfo:direct
                                        restoring:restoring];
                    return;
                }
                if (direct != nil) {
                    LCNPShowAlert(strongSelf, @"更新失败",
                        @"镜像返回的版本与 GitHub 直连不一致，"
                        @"已取消安装，请重新检查更新。");
                    return;
                }
                NSMutableDictionary *mirrorInfo = [info mutableCopy];
                [mirrorInfo removeObjectForKey:@"fromMirror"];
                [strongSelf installUpdateInfo:mirrorInfo
                                    restoring:restoring];
            });
        }];
        return;
    }
    NSString *downloadURL = [info[@"apiURL"] length] > 0
        ? info[@"apiURL"] : info[@"downloadURL"];
    if (downloadURL.length == 0) {
        LCNPShowAlert(self, @"更新失败", @"没有可安装的版本。请先检查更新。");
        return;
    }
    // 无 SHA-256 不安装：API 没给 digest 时不跳过校验，
    // 让用户重新检查更新（或等备用通道取到 digest）再装。
    if (![self isValidUpdateSHA256:info[@"sha256"]]) {
        LCNPShowAlert(self, @"更新失败",
            @"这个版本没有可用的 SHA-256 校验值，已取消安装。"
            @"请重新检查更新后再试。");
        return;
    }
    if (![self isTrustedUpdateDownloadURLString:downloadURL]) {
        LCNPShowAlert(self, @"更新失败",
            @"下载地址不是本仓库的 GitHub Release，已取消安装。");
        return;
    }
    NSURL *destination = [self installedPluginURL];
    if (destination == nil) {
        LCNPShowAlert(self, @"更新失败",
            @"未在 Tweaks 中找到 LC-iOSNative 插件。请先通过模块页导入一次。");
        return;
    }
    self.installingUpdate = YES;
    NSString *initialProgressText =
        @"正在下载、校验并重新签名 LC-iOSNative 插件…";
    UIAlertController *wait = [UIAlertController
        alertControllerWithTitle:restoring
            ? [NSString stringWithFormat:@"正在恢复上一版本(v%@)",
                info[@"version"] ?: @""]
            : @"正在更新 LC-iOSNative"
            message:nil
            preferredStyle:UIAlertControllerStyleAlert];
    // 进度文字与转圈同排、转圈在百分比后面（见进度内容控制器）；
    // 系统不认 contentViewController 时兜底回 message + 底部转圈，
    // 且每条进度都保留末尾空行给转圈留位，不再压字。
    LCNPUpdateProgressViewController *progressContent =
        [[LCNPUpdateProgressViewController alloc]
            initWithText:initialProgressText];
    __block BOOL useProgressContent = NO;
    void (^installFallbackSpinner)(void) = ^{
        wait.message = [progressContent.text
            stringByAppendingString:@"\n\n"];
        UIActivityIndicatorView *spinner = [[UIActivityIndicatorView alloc]
            initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
        spinner.translatesAutoresizingMaskIntoConstraints = NO;
        [spinner startAnimating];
        [wait.view addSubview:spinner];
        [NSLayoutConstraint activateConstraints:@[
            [spinner.centerXAnchor
                constraintEqualToAnchor:wait.view.centerXAnchor],
            [spinner.bottomAnchor
                constraintEqualToAnchor:wait.view.bottomAnchor constant:-18.0],
        ]];
    };
    @try {
        [wait setValue:progressContent forKey:@"contentViewController"];
        useProgressContent = YES;
    } @catch (__unused NSException *exception) {
        installFallbackSpinner();
    }
    __weak typeof(self) weakSelf = self;
    __weak UIAlertController *weakWait = wait;
    [self presentViewController:wait animated:YES completion:^{
        if (useProgressContent &&
            progressContent.view.superview == nil) {
            // KVC 没被系统采纳（内容没挂上）：切兜底，别让进度空白。
            useProgressContent = NO;
            installFallbackSpinner();
        }
        NSURLRequest *request = [weakSelf updateRequestForURL:
            [NSURL URLWithString:downloadURL]
            accept:[info[@"apiURL"] length] > 0
                ? @"application/octet-stream" : @"*/*"];
        LCNPUpdateDownloadDelegate *delegate =
            [[LCNPUpdateDownloadDelegate alloc] init];
        delegate.progress = ^(int64_t received, int64_t expected) {
            UIAlertController *alert = weakWait;
            if (alert == nil) return;
            NSString *progressText = nil;
            if (expected > 0 && received < expected) {
                progressText = [NSString stringWithFormat:
                    @"正在下载 LC-iOSNative 插件… %.0f%%",
                    (double)received / (double)expected * 100.0];
            } else if (expected > 0) {
                progressText = @"正在校验并签名…";
            } else {
                progressText = [NSString stringWithFormat:
                    @"正在下载 LC-iOSNative 插件… %@",
                    [NSByteCountFormatter
                        stringFromByteCount:received
                        countStyle:NSByteCountFormatterCountStyleFile]];
            }
            if (useProgressContent) {
                // 转圈紧跟百分比后面同排显示，不挡字。
                progressContent.text = progressText;
            } else {
                alert.message = [progressText
                    stringByAppendingString:@"\n\n"];
            }
        };
        __block BOOL downloadDelivered = NO;
        delegate.completion = ^(NSData *data, NSInteger status,
                                NSError *error) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (downloadDelivered) return;
                downloadDelivered = YES;
                __strong typeof(weakSelf) strongSelf = weakSelf;
                [strongSelf.updateDownloadSession
                    finishTasksAndInvalidate];
                strongSelf.updateDownloadSession = nil;
                [wait dismissViewControllerAnimated:YES completion:^{
                    if (strongSelf == nil) return;
                    // installingUpdate 不在这里清：下载完还要签名+替换，
                    // 提前清会让第二次更新/恢复并发踩同一 staging。
                    // 失败路径逐个清，成功路径由 replacePluginWithData
                    // 的 finishInstall 真正结束时清。
                    if (error != nil || status >= 400 ||
                        data.length == 0) {
                        strongSelf.installingUpdate = NO;
                        LCNPShowAlert(strongSelf, @"更新失败",
                            error.localizedDescription
                                ?: [NSString stringWithFormat:
                                    @"下载失败（HTTP %ld）。", (long)status]);
                        return;
                    }
                    if (![strongSelf dataIsArm64Dylib:data]) {
                        strongSelf.installingUpdate = NO;
                        LCNPShowAlert(strongSelf, @"更新失败",
                            @"下载内容不是有效的 arm64 Mach-O 插件，"
                            @"已取消替换。");
                        return;
                    }
                    NSNumber *size = info[@"size"];
                    if (size.longLongValue > 0 &&
                        (int64_t)data.length != size.longLongValue) {
                        strongSelf.installingUpdate = NO;
                        LCNPShowAlert(strongSelf, @"更新失败",
                            @"下载大小与 GitHub Release 声明的不一致，"
                            @"已取消替换。");
                        return;
                    }
                    NSString *expectedSHA = info[@"sha256"];
                    if (![strongSelf isValidUpdateSHA256:expectedSHA] ||
                        [[strongSelf sha256HexOfData:data]
                            caseInsensitiveCompare:expectedSHA]
                            != NSOrderedSame) {
                        strongSelf.installingUpdate = NO;
                        LCNPShowAlert(strongSelf, @"更新失败",
                            @"下载内容与 GitHub Release 声明的 SHA-256 "
                            @"不一致，已取消替换。");
                        return;
                    }
                    [strongSelf replacePluginWithData:data
                        destination:destination info:info
                        restoring:restoring];
                }];
            });
        };
        NSURLSessionConfiguration *config =
            [NSURLSessionConfiguration ephemeralSessionConfiguration];
        config.timeoutIntervalForRequest = 30.0;
        NSURLSession *session = [NSURLSession
            sessionWithConfiguration:config delegate:delegate
            delegateQueue:nil];
        weakSelf.updateDownloadSession = session;
        [[session downloadTaskWithRequest:request] resume];
    }];
}

- (void)replacePluginWithData:(NSData *)data
                  destination:(NSURL *)destination
                         info:(NSDictionary *)info
                    restoring:(BOOL)restoring {
    NSFileManager *fileManager = [NSFileManager defaultManager];
    struct stat statInfo;
    if (lstat(destination.path.fileSystemRepresentation, &statInfo) != 0 ||
        !S_ISREG(statInfo.st_mode)) {
        self.installingUpdate = NO;
        LCNPShowAlert(self, @"更新失败", @"原插件不是普通文件，未进行替换。");
        return;
    }
    NSURL *stagingDirectory = [[destination URLByDeletingLastPathComponent]
        URLByAppendingPathComponent:
            [NSString stringWithFormat:@".lc-iosnative-update-%@",
                [NSUUID UUID].UUIDString] isDirectory:YES];
    [fileManager createDirectoryAtURL:stagingDirectory
        withIntermediateDirectories:YES attributes:nil error:NULL];
    NSURL *temporary = [stagingDirectory
        URLByAppendingPathComponent:@"LC-iOSNative-update.dylib"];
    if (![data writeToURL:temporary options:NSDataWritingAtomic
                    error:NULL]) {
        [fileManager removeItemAtURL:stagingDirectory error:NULL];
        self.installingUpdate = NO;
        LCNPShowAlert(self, @"更新失败", @"无法写入临时文件。");
        return;
    }
    chmod(temporary.path.fileSystemRepresentation,
          MAX(statInfo.st_mode & 0777, 0755));
    [self patchUpdateRPathAtURL:temporary];
    __weak typeof(self) weakSelf = self;
    __block BOOL finished = NO;
    void (^finishInstall)(BOOL) = ^(BOOL signedOK) {
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (strongSelf == nil || finished) return;
            finished = YES;
            // 旧版备份到 Documents/LC-iOSNative/backup/ 子文件夹
            // （不散在 LC-iOSNative 根目录，备份包名就是插件名带
            // 版本号）；写新备份前先把旧位置散备份迁进 backup/。
            // 备份失败中止，绝不冒险替换（备份失败旧插件原样保留）。
            [strongSelf lcnp_migrateLegacyBackups];
            NSString *backupDirectory =
                [strongSelf lcnp_backupDirectoryPath];
            NSString *backupPath = backupDirectory.length > 0
                ? [backupDirectory stringByAppendingPathComponent:
                    [NSString stringWithFormat:
                        @"LC-iOSNative_v%@.dylib", LCNPVersion]]
                : nil;
            BOOL backupOK = backupPath.length > 0 &&
                [fileManager createDirectoryAtPath:backupDirectory
                       withIntermediateDirectories:YES
                                        attributes:nil error:NULL];
            if (backupOK) {
                // 同版本旧备份先拷到唯一临时名再 rename 原子覆盖，
                // 中途失败不毁已有备份。
                NSString *backupTemp = [backupDirectory
                    stringByAppendingPathComponent:
                        [NSString stringWithFormat:@".lc-backup-%@.dylib",
                            [NSUUID UUID].UUIDString]];
                backupOK = [fileManager copyItemAtPath:destination.path
                                                toPath:backupTemp
                                                 error:NULL] &&
                    rename(backupTemp.fileSystemRepresentation,
                           backupPath.fileSystemRepresentation) == 0;
                if (!backupOK) {
                    [fileManager removeItemAtPath:backupTemp error:NULL];
                }
            }
            if (!backupOK) {
                [fileManager removeItemAtURL:stagingDirectory error:NULL];
                strongSelf.installingUpdate = NO;
                LCNPShowAlert(strongSelf, @"更新失败",
                    @"旧版本备份失败，已取消替换，旧插件未被修改。");
                return;
            }
            // 新版落盘文件名带新版本号，旧版文件核实新版就位后
            // 才清：中途失败模块页至少还看得到旧版，不会两边都没了。
            NSString *targetVersion = info[@"version"] ?: LCNPVersion;
            BOOL wasDisabled =
                [destination.lastPathComponent hasSuffix:@".disabled"];
            NSString *targetName = [NSString stringWithFormat:
                @"LC-iOSNative_v%@.dylib%@", targetVersion,
                wasDisabled ? @".disabled" : @""];
            NSURL *sourceFile = temporary;
            BOOL sourceReady = [fileManager
                fileExistsAtPath:temporary.path];
            if (!signedOK) {
                // 自动签名失败：用全新暂存文件写未签名原包，
                // 迟到的签名即使还在写旧暂存也碰不到目标。
                sourceFile = [stagingDirectory URLByAppendingPathComponent:
                    [NSString stringWithFormat:@"pristine-%@.dylib",
                        [NSUUID UUID].UUIDString]];
                sourceReady = [data writeToURL:sourceFile
                    options:NSDataWritingAtomic error:NULL];
                if (sourceReady) {
                    chmod(sourceFile.path.fileSystemRepresentation,
                          MAX(statInfo.st_mode & 0777, 0755));
                    [strongSelf patchUpdateRPathAtURL:sourceFile];
                    sourceReady = [strongSelf dataIsArm64Dylib:
                        [NSData dataWithContentsOfURL:sourceFile]];
                }
            }
            // 只落与当前放法同布局的目录（UIAddOns/global/根目录
            // 三种放法各归各）：私有与应用组两边同布局各落一份，
            // 不往其他布局塞副本，免得新版 LC 重复加载或旧副本
            // 顶掉新版。逐目录复制到唯一临时名再 rename 原子
            // 覆盖，绝不先删后拷。
            NSURL *destinationDirectory =
                [destination URLByDeletingLastPathComponent];
            NSString *layout = @"";
            for (NSString *candidate in @[@"UIAddOns", @"global"]) {
                if ([destinationDirectory.lastPathComponent
                        isEqualToString:candidate]) {
                    layout = candidate;
                    break;
                }
            }
            NSMutableArray<NSURL *> *directories = [NSMutableArray array];
            [directories addObject:destinationDirectory];
            for (NSURL *root in
                 [strongSelf updateTweakDirectoryURLs]) {
                NSURL *directory = layout.length > 0
                    ? [root URLByAppendingPathComponent:layout
                                            isDirectory:YES]
                    : root;
                if (![directories containsObject:directory]) {
                    [directories addObject:directory];
                }
            }
            BOOL nativePlaced = NO;
            BOOL anyPlaced = NO;
            if (sourceReady) {
                for (NSUInteger index = 0;
                     index < directories.count; index++) {
                    NSURL *directory = directories[index];
                    [fileManager createDirectoryAtURL:directory
                        withIntermediateDirectories:YES
                                         attributes:nil error:NULL];
                    NSURL *target = [directory
                        URLByAppendingPathComponent:targetName];
                    NSURL *tempCopy = [directory
                        URLByAppendingPathComponent:
                            [NSString stringWithFormat:@".lc-sync-%@-%@",
                                [NSUUID UUID].UUIDString, targetName]];
                    BOOL placed = [fileManager copyItemAtURL:sourceFile
                                                       toURL:tempCopy
                                                       error:NULL];
                    if (placed) {
                        chmod(tempCopy.path.fileSystemRepresentation,
                              MAX(statInfo.st_mode & 0777, 0755));
                        placed = rename(
                            tempCopy.path.fileSystemRepresentation,
                            target.path.fileSystemRepresentation) == 0;
                    }
                    if (!placed) {
                        [fileManager removeItemAtURL:tempCopy error:NULL];
                        continue;
                    }
                    // 落盘后核实：文件还在、是 arm64；签名成功
                    // 还要签名校验过，才算这一份就位。
                    BOOL verified = [fileManager
                        fileExistsAtPath:target.path] &&
                        [strongSelf dataIsArm64Dylib:
                            [NSData dataWithContentsOfURL:target]];
                    if (verified && signedOK) {
                        BOOL (*checkSignature)(const char *) =
                            (BOOL (*)(const char *))dlsym(
                                RTLD_DEFAULT, "checkCodeSignature");
                        if (checkSignature != NULL) {
                            verified = checkSignature(
                                target.path.fileSystemRepresentation);
                        }
                    }
                    if (!verified) {
                        [fileManager removeItemAtURL:target error:NULL];
                        continue;
                    }
                    anyPlaced = YES;
                    if (index == 0) nativePlaced = YES;
                }
            }
            [fileManager removeItemAtURL:stagingDirectory error:NULL];
            if (!anyPlaced) {
                // 新版一份都没落稳：旧版文件没动过，原样还在。
                strongSelf.installingUpdate = NO;
                LCNPShowAlert(strongSelf, @"更新失败",
                    @"替换插件文件失败，旧版本未被修改。");
                return;
            }
            if (nativePlaced) {
                // 原生目录新版已核实就位，才清两边旧版文件；
                // 原生没落稳时旧版保留，重启至少还能加载旧版。
                for (NSURL *directory in directories) {
                    NSArray<NSURL *> *entries = [fileManager
                        contentsOfDirectoryAtURL:directory
                      includingPropertiesForKeys:nil
                                         options:0 error:NULL];
                    for (NSURL *entry in entries) {
                        NSString *name = entry.lastPathComponent;
                        NSString *base = [name hasSuffix:@".disabled"]
                            ? [name substringToIndex:
                                name.length - @".disabled".length]
                            : name;
                        if ([base hasPrefix:@"LC-iOSNative"] &&
                            [base.lowercaseString hasSuffix:@".dylib"] &&
                            ![name isEqualToString:targetName]) {
                            [fileManager removeItemAtURL:entry
                                                   error:NULL];
                        }
                    }
                }
            }
            if (restoring) {
                [strongSelf setSkippedUpdateVersion:LCNPVersion];
            }
            // 签名+替换+镜像全部结束，这时才放行下一次更新/恢复。
            strongSelf.installingUpdate = NO;
            NSString *version = info[@"version"] ?: @"新版本";
            if (signedOK) {
                [strongSelf presentUpdateRestartPrompt:
                    [NSString stringWithFormat:
                        restoring
                            ? @"已恢复到 v%@ 并完成签名。请重启 "
                              @"LiveContainer 后生效。"
                            : @"已更新到 v%@ 并完成签名。请重启 "
                              @"LiveContainer 后生效。", version]];
            } else {
                NSString *backupText = backupPath.length > 0
                    ? [NSString stringWithFormat:
                        @"旧版本已备份到：\n%@\n\n", backupPath] : @"";
                LCNPShowAlert(strongSelf, @"需要手动签名",
                    [NSString stringWithFormat:
                        @"新版本已替换到 Tweaks%@，但当前环境没有自动签名。"
                        @"\n\n%@请打开 LiveContainer → 模块%@：\n"
                        @"1. 点击右上角签名按钮\n"
                        @"2. 选中 %@ 完成签名\n"
                        @"3. 完全退出并重新打开 LC\n\n"
                        @"签名完成前，新版本不会被加载。",
                        layout.length > 0
                            ? [@"/" stringByAppendingString:layout] : @"",
                        backupText,
                        layout.length > 0
                            ? [@" → " stringByAppendingString:layout] : @"",
                        targetName]);
            }
        });
    };
    Class utilsClass = NSClassFromString(@"LCUtils");
    SEL signSelector =
        NSSelectorFromString(@"signFilesWithURLs:completionHandler:");
    if (utilsClass == Nil ||
        ![utilsClass respondsToSelector:signSelector]) {
        // 旧宿主签名入口兜底（照三合一）。
        signSelector = NSSelectorFromString(
            @"signFilesWithZSignWithURLs:completionHandler:");
    }
    if (!LCNPClassMethodSignatureMatches(utilsClass, signSelector,
                                         "@@:@@?|@@:@@|v@:@@?|v@:@@")) {
        finishInstall(NO);
        return;
    }
    __block BOOL signDelivered = NO;
    void (^signCompletion)(BOOL, NSError *) =
        ^(BOOL success, NSError *signError) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (signDelivered) return;
            signDelivered = YES;
            NSData *signedData =
                [NSData dataWithContentsOfURL:temporary];
            BOOL verified = success &&
                [weakSelf dataIsArm64Dylib:signedData];
            if (verified) {
                BOOL (*checkSignature)(const char *) =
                    (BOOL (*)(const char *))dlsym(RTLD_DEFAULT,
                                                 "checkCodeSignature");
                if (checkSignature != NULL) {
                    verified = checkSignature(
                        temporary.path.fileSystemRepresentation);
                }
            }
            finishInstall(verified);
        });
    };
    // 宿主签名永不回调时别把 installingUpdate 永久卡住：
    // 超时按签名失败走未签名替换（signDelivered 防重复）。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(120 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (!signDelivered) signCompletion(NO, nil);
    });
    @try {
        ((id (*)(id, SEL, NSArray *, id))objc_msgSend)(
            (id)utilsClass, signSelector, @[temporary],
            (id)signCompletion);
    } @catch (NSException *exception) {
        signCompletion(NO, nil);
    }
}

@end

#pragma mark - 原生设置子页

@implementation LCNPNativeSettingsViewController

- (instancetype)init {
    self = [super init];
    if (self) self.lcnp_nativeSubpage = YES;
    return self;
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // 每次进子页刷新：清除缓存可清大小与证书状态跟着更新，
    // 与宿主原生设置改同一项回来即同步。
    [self.tableView reloadData];
    if (!self.cacheBusy) [self refreshCacheSize];
    [self refreshCertificateStatus];
}

/// 子页边缘返回/返回手势回设置主页，不回桌面。
- (void)handleBackToDesktop {
    [self.navigationController popViewControllerAnimated:YES];
}

@end

#pragma mark - 壁纸与背景页（内置壁纸网格 + 自定义图片 + 恢复默认）

@interface LCNPWallpaperThemeViewController ()
    <PHPickerViewControllerDelegate, UIDocumentPickerDelegate>
@property (nonatomic, strong) UIView *photoLoadingView;
@property (nonatomic, assign) BOOL photoLoading;
@property (nonatomic, assign) BOOL photoProcessing;
@property (nonatomic, assign) NSUInteger photoPickGeneration;
@property (nonatomic, weak) UILabel *wallpaperOpacityValueLabel;
@property (nonatomic, strong) UIImage *customPreviewImage;
@property (nonatomic, assign) NSUInteger customPreviewDataLength;
@property (nonatomic, assign) BOOL customPreviewIsGIF;
- (void)showPhotoLoading:(NSString *)text;
- (void)hidePhotoLoading;
- (NSUInteger)beginPhotoProcessing;
- (void)finishPickedWallpaperSaved:(BOOL)saved
                      failureMessage:(NSString *)failureMessage;
- (void)processPickedImage:(UIImage *)image;
- (void)processPickedGIFData:(NSData *)data;
@end

@implementation LCNPWallpaperThemeViewController

- (instancetype)init {
    return [super initWithStyle:UITableViewStyleInsetGrouped];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    LCNPApplyNativeTableStyle(self, @"壁纸与背景");
    [self lcnp_installEdgeSwipeBackWithTarget:nil action:NULL];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithTitle:@"换一批" style:UIBarButtonItemStylePlain
               target:self action:@selector(handleRefreshWallpaperBatch)];
}

- (void)showPhotoLoading:(NSString *)text {
    self.photoLoading = YES;
    [self.photoLoadingView removeFromSuperview];
    UIView *overlay = [[UIView alloc] initWithFrame:self.view.bounds];
    overlay.autoresizingMask =
        UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    overlay.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.18];
    UIView *card = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 168, 104)];
    card.center = CGPointMake(CGRectGetMidX(overlay.bounds),
                              CGRectGetMidY(overlay.bounds));
    card.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin |
        UIViewAutoresizingFlexibleRightMargin |
        UIViewAutoresizingFlexibleTopMargin |
        UIViewAutoresizingFlexibleBottomMargin;
    card.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
    card.layer.cornerRadius = LCNPStyleCorner(18);
    card.layer.cornerCurve = kCACornerCurveContinuous;
    UIActivityIndicatorView *spinner = [[UIActivityIndicatorView alloc]
        initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleLarge];
    spinner.center = CGPointMake(84, 38);
    [spinner startAnimating];
    UILabel *label = [[UILabel alloc] initWithFrame:CGRectMake(8, 66, 152, 24)];
    label.text = text;
    label.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
    label.textColor = [UIColor labelColor];
    label.textAlignment = NSTextAlignmentCenter;
    [card addSubview:spinner];
    [card addSubview:label];
    [overlay addSubview:card];
    [self.view addSubview:overlay];
    self.photoLoadingView = overlay;
    [self.view layoutIfNeeded];
    [CATransaction flush];
}

- (void)hidePhotoLoading {
    self.photoLoading = NO;
    [self.photoLoadingView removeFromSuperview];
    self.photoLoadingView = nil;
}

/// 开始一次选图处理：记代次并挂超时看门狗。回调丢失/迟到都不会
/// 让转圈永久卡住，旧代次的迟到回调也不会覆盖新结果。
- (NSUInteger)beginPhotoProcessing {
    NSUInteger generation = ++self.photoPickGeneration;
    self.photoProcessing = YES;
    [self showPhotoLoading:@"正在处理图片…"];
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(45 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (weakSelf.photoPickGeneration != generation ||
            !weakSelf.photoProcessing) return;
        [weakSelf finishPickedWallpaperSaved:NO
            failureMessage:@"读取图片超时，请重试。"];
    });
    return generation;
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self.tableView reloadData];
}

- (void)viewWillTransitionToSize:(CGSize)size
       withTransitionCoordinator:(id<UIViewControllerTransitionCoordinator>)coordinator {
    [super viewWillTransitionToSize:size withTransitionCoordinator:coordinator];
    __weak typeof(self) weakSelf = self;
    [coordinator animateAlongsideTransition:nil
                                 completion:^(id<UIViewControllerTransitionCoordinatorContext> context) {
        [weakSelf.tableView reloadData];
    }];
}

/// 网格几何：3 列九套风景（行数按主题数算），预览为竖版小壁纸比例，下方主题名。
- (CGFloat)themeCellWidth {
    CGFloat available = CGRectGetWidth(self.tableView.bounds) - 32.0 - 32.0;
    return MAX(56.0, (available - 12.0 * 2.0) / 3.0);
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 3;
}

- (NSString *)tableView:(UITableView *)tableView
titleForHeaderInSection:(NSInteger)section {
    if (section == 0) return @"内置壁纸";
    return section == 1 ? @"自定义图片" : @"背景透明度";
}

- (NSString *)tableView:(UITableView *)tableView
titleForFooterInSection:(NSInteger)section {
    if (section == 0) {
        return @"内置壁纸共 24 种风格 72 套，每天随机 9 套不同风格，点右上「换一批」再抽 9 套；点主题立即换桌面背景并记住选择，同时清除相册图片；"
               @"从相册选图则取消主题。恢复默认回到原渐变。";
    }
    if (section == 2) {
        return @"不透明度 20%–100%，默认 100%。自定义图片与动态 GIF "
               @"都会等比填充裁切、居中适配屏幕，不拉伸、不留边；"
               @"横屏 / iPad 旋转后自动重新适配。";
    }
    return nil;
}

- (NSInteger)tableView:(UITableView *)tableView
 numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return 1;
    // 已选自定义图时区首加预览行，点按预览即更换。
    return section == 1
        ? ([LCNPSettings hasCustomWallpaper] ? 4 : 3) : 1;
}

- (CGFloat)tableView:(UITableView *)tableView
heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section == 0) {
        CGFloat cellWidth = [self themeCellWidth];
        NSInteger rows = ([LCNPSettings wallpaperThemes].count + 2) / 3;
        return 16.0 + rows * (cellWidth * 1.3 + 22.0)
            + (rows - 1) * 12.0 + 8.0;
    }
    if (indexPath.section == 2) return 76.0;
    if (indexPath.section == 1 && indexPath.row == 0 &&
        [LCNPSettings hasCustomWallpaper]) return 266.0;
    return UITableViewAutomaticDimension;
}

- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section == 0) {
        UITableViewCell *cell = LCNPCell(tableView, @"LCNPThemeGridCell",
                                         UITableViewCellStyleDefault);
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        cell.accessoryView = nil;
        cell.accessoryType = UITableViewCellAccessoryNone;
        cell.textLabel.text = nil;
        cell.detailTextLabel.text = nil;
        for (UIView *subview in [cell.contentView.subviews copy]) {
            [subview removeFromSuperview];
        }
        NSArray<NSDictionary *> *themes = [LCNPSettings wallpaperThemes];
        NSString *selectedID = [LCNPSettings selectedWallpaperThemeID];
        BOOL hasPhoto = [LCNPSettings hasCustomWallpaper];
        CGFloat cellWidth = [self themeCellWidth];
        CGFloat previewHeight = cellWidth * 1.3;
        for (NSUInteger index = 0; index < themes.count; index++) {
            NSDictionary *theme = themes[index];
            NSInteger column = index % 3;
            NSInteger row = index / 3;
            CGFloat x = 16.0 + column * (cellWidth + 12.0);
            CGFloat y = 16.0 + row * (previewHeight + 22.0 + 12.0);
            BOOL selected = !hasPhoto &&
                [theme[@"id"] isEqualToString:selectedID ?: @""];
            UIButton *button = [UIButton buttonWithType:UIButtonTypeCustom];
            button.frame = CGRectMake(x, y, cellWidth, previewHeight + 22.0);
            button.tag = (NSInteger)index;
            button.accessibilityLabel = theme[@"name"];
            [button addTarget:self action:@selector(handleThemeTap:)
                forControlEvents:UIControlEventTouchUpInside];
            UIView *preview = [[UIView alloc]
                initWithFrame:CGRectMake(0, 0, cellWidth, previewHeight)];
            preview.userInteractionEnabled = NO;
            preview.layer.cornerRadius = 14.0;
            preview.layer.cornerCurve = kCACornerCurveContinuous;
            preview.clipsToBounds = YES;
            preview.layer.borderWidth = selected ? 2.5 : 0.5;
            preview.layer.borderColor = selected
                ? [UIColor systemBlueColor].CGColor
                : [UIColor separatorColor].CGColor;
            UIImageView *previewImage = [[UIImageView alloc]
                initWithFrame:preview.bounds];
            previewImage.image = [LCNPSettings
                wallpaperThemeImageForID:theme[@"id"] size:preview.bounds.size];
            previewImage.contentMode = UIViewContentModeScaleAspectFill;
            previewImage.clipsToBounds = YES;
            [preview addSubview:previewImage];
            [button addSubview:preview];
            if (selected) {
                UIImageView *check = [[UIImageView alloc] initWithImage:
                    [UIImage systemImageNamed:@"checkmark.circle.fill"]];
                check.tintColor = [UIColor systemBlueColor];
                check.backgroundColor = [UIColor whiteColor];
                check.layer.cornerRadius = 11.0;
                check.clipsToBounds = YES;
                check.frame = CGRectMake(cellWidth - 24.0, 4.0, 22.0, 22.0);
                check.userInteractionEnabled = NO;
                [button addSubview:check];
            }
            UILabel *name = [[UILabel alloc]
                initWithFrame:CGRectMake(0, previewHeight + 2.0,
                                         cellWidth, 18.0)];
            name.text = theme[@"name"];
            name.font = selected
                ? [UIFont systemFontOfSize:13.0 weight:UIFontWeightSemibold]
                : [UIFont systemFontOfSize:13.0];
            name.textColor = selected
                ? [UIColor systemBlueColor] : [UIColor labelColor];
            name.textAlignment = NSTextAlignmentCenter;
            name.userInteractionEnabled = NO;
            [button addSubview:name];
            [cell.contentView addSubview:button];
        }
        return cell;
    }
    if (indexPath.section == 2) {
        UITableViewCell *cell = LCNPCell(tableView,
            @"LCNPWallpaperOpacityCell", UITableViewCellStyleDefault);
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        cell.accessoryView = nil;
        cell.accessoryType = UITableViewCellAccessoryNone;
        cell.textLabel.text = nil;
        cell.detailTextLabel.text = nil;
        for (UIView *subview in [cell.contentView.subviews copy]) {
            [subview removeFromSuperview];
        }
        UILabel *title = [[UILabel alloc] init];
        title.translatesAutoresizingMaskIntoConstraints = NO;
        title.text = @"不透明度";
        title.font = [UIFont systemFontOfSize:17.0];
        title.textColor = [UIColor labelColor];
        UILabel *value = [[UILabel alloc] init];
        value.translatesAutoresizingMaskIntoConstraints = NO;
        value.text = [NSString stringWithFormat:@"%.0f%%",
            [LCNPSettings wallpaperOpacity] * 100.0];
        value.font = [UIFont systemFontOfSize:15.0];
        value.textColor = [UIColor secondaryLabelColor];
        value.textAlignment = NSTextAlignmentRight;
        UISlider *slider = [[UISlider alloc] init];
        slider.translatesAutoresizingMaskIntoConstraints = NO;
        slider.minimumValue = 0.2;
        slider.maximumValue = 1.0;
        slider.value = [LCNPSettings wallpaperOpacity];
        slider.continuous = YES;
        [slider addTarget:self
                   action:@selector(handleWallpaperOpacityChanged:)
         forControlEvents:UIControlEventValueChanged];
        [cell.contentView addSubview:title];
        [cell.contentView addSubview:value];
        [cell.contentView addSubview:slider];
        [NSLayoutConstraint activateConstraints:@[
            [title.leadingAnchor constraintEqualToAnchor:
                cell.contentView.leadingAnchor constant:16.0],
            [title.topAnchor constraintEqualToAnchor:
                cell.contentView.topAnchor constant:10.0],
            [value.trailingAnchor constraintEqualToAnchor:
                cell.contentView.trailingAnchor constant:-16.0],
            [value.centerYAnchor constraintEqualToAnchor:title.centerYAnchor],
            [value.leadingAnchor constraintGreaterThanOrEqualToAnchor:
                title.trailingAnchor constant:12.0],
            [slider.leadingAnchor constraintEqualToAnchor:
                cell.contentView.leadingAnchor constant:16.0],
            [slider.trailingAnchor constraintEqualToAnchor:
                cell.contentView.trailingAnchor constant:-16.0],
            [slider.topAnchor constraintEqualToAnchor:
                title.bottomAnchor constant:4.0],
            [slider.bottomAnchor constraintLessThanOrEqualToAnchor:
                cell.contentView.bottomAnchor constant:-8.0],
        ]];
        self.wallpaperOpacityValueLabel = value;
        return cell;
    }
    BOOL hasCustom = [LCNPSettings hasCustomWallpaper];
    if (hasCustom && indexPath.row == 0) {
        UITableViewCell *cell = LCNPCell(tableView,
            @"LCNPThemePreviewCell", UITableViewCellStyleDefault);
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        cell.accessoryView = nil;
        cell.accessoryType = UITableViewCellAccessoryNone;
        cell.textLabel.text = nil;
        cell.detailTextLabel.text = nil;
        for (UIView *subview in [cell.contentView.subviews copy]) {
            [subview removeFromSuperview];
        }
        NSData *data = [LCNPSettings customWallpaperData];
        if (self.customPreviewImage == nil ||
            self.customPreviewDataLength != data.length) {
            self.customPreviewImage = [LCNPSettings
                wallpaperImageFromData:data maxLongEdge:600.0];
            self.customPreviewDataLength = data.length;
            self.customPreviewIsGIF =
                [LCNPSettings isAnimatedGIFData:data];
        }
        UIImageView *preview = [[UIImageView alloc] init];
        preview.translatesAutoresizingMaskIntoConstraints = NO;
        preview.image = self.customPreviewImage;
        preview.contentMode = UIViewContentModeScaleAspectFill;
        preview.clipsToBounds = YES;
        preview.layer.cornerRadius = 14.0;
        preview.layer.cornerCurve = kCACornerCurveContinuous;
        preview.layer.borderWidth = 2.5;
        preview.layer.borderColor = [UIColor systemBlueColor].CGColor;
        preview.backgroundColor =
            [UIColor secondarySystemGroupedBackgroundColor];
        UILabel *caption = [[UILabel alloc] init];
        caption.translatesAutoresizingMaskIntoConstraints = NO;
        caption.text = self.customPreviewIsGIF
            ? @"已选 GIF · 点按更换" : @"已选图片 · 点按更换";
        caption.font = [UIFont systemFontOfSize:13.0
                                         weight:UIFontWeightSemibold];
        caption.textColor = [UIColor systemBlueColor];
        caption.textAlignment = NSTextAlignmentCenter;
        UIImageView *check = [[UIImageView alloc] initWithImage:
            [UIImage systemImageNamed:@"checkmark.circle.fill"]];
        check.translatesAutoresizingMaskIntoConstraints = NO;
        check.tintColor = [UIColor systemBlueColor];
        check.backgroundColor = [UIColor whiteColor];
        check.layer.cornerRadius = 11.0;
        check.clipsToBounds = YES;
        [cell.contentView addSubview:preview];
        [cell.contentView addSubview:caption];
        [preview addSubview:check];
        [NSLayoutConstraint activateConstraints:@[
            [preview.leadingAnchor constraintEqualToAnchor:
                cell.contentView.leadingAnchor constant:16.0],
            [preview.trailingAnchor constraintEqualToAnchor:
                cell.contentView.trailingAnchor constant:-16.0],
            [preview.topAnchor constraintEqualToAnchor:
                cell.contentView.topAnchor constant:12.0],
            [preview.heightAnchor constraintEqualToConstant:220.0],
            [caption.leadingAnchor constraintEqualToAnchor:
                cell.contentView.leadingAnchor constant:16.0],
            [caption.trailingAnchor constraintEqualToAnchor:
                cell.contentView.trailingAnchor constant:-16.0],
            [caption.topAnchor constraintEqualToAnchor:
                preview.bottomAnchor constant:6.0],
            [check.trailingAnchor constraintEqualToAnchor:
                preview.trailingAnchor constant:-6.0],
            [check.topAnchor constraintEqualToAnchor:
                preview.topAnchor constant:6.0],
            [check.widthAnchor constraintEqualToConstant:22.0],
            [check.heightAnchor constraintEqualToConstant:22.0],
        ]];
        return cell;
    }
    NSInteger actionRow = hasCustom ? indexPath.row - 1 : indexPath.row;
    UITableViewCell *cell = LCNPCell(tableView, @"LCNPThemeActionCell",
                                     UITableViewCellStyleSubtitle);
    cell.accessoryView = nil;
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    if (actionRow == 0) {
        LCNPConfigureNativeCell(cell,
            LCNPSymbolSquareImage(@"photo.on.rectangle.angled",
                [UIColor systemPinkColor]),
            @"从相册选择图片",
            [LCNPSettings hasCustomWallpaper]
                ? @"已设置图片，点按更换" : @"用自己的图片作桌面背景，支持动态 GIF");
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    } else if (actionRow == 1) {
        LCNPConfigureNativeCell(cell,
            LCNPSymbolSquareImage(@"folder",
                [UIColor systemBlueColor]),
            @"从文件选择 GIF",
            @"选动态 GIF 作桌面背景");
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    } else {
        LCNPConfigureNativeCell(cell,
            LCNPSymbolSquareImage(@"arrow.counterclockwise",
                [UIColor systemGrayColor]),
            @"恢复默认背景", @"清除自定义图片、主题与不透明度");
        if (![LCNPSettings hasCustomWallpaper] &&
            [LCNPSettings selectedWallpaperThemeID].length == 0 &&
            [LCNPSettings wallpaperOpacity] >= 0.999) {
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
        }
    }
    return cell;
}

- (void)handleWallpaperOpacityChanged:(UISlider *)sender {
    CGFloat opacity = LCNPClamp(sender.value, 0.2, 1.0);
    [LCNPSettings setWallpaperOpacity:opacity];
    self.wallpaperOpacityValueLabel.text =
        [NSString stringWithFormat:@"%.0f%%", opacity * 100.0];
    [[LCNPDesktopManager sharedManager] applyWallpaperOpacity];
}

- (void)handleRefreshWallpaperBatch {
    [LCNPSettings refreshWallpaperThemes];
    [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:0]
                  withRowAnimation:UITableViewRowAnimationFade];
}

- (void)handleThemeTap:(UIButton *)sender {
    @try {
        NSArray<NSDictionary *> *themes = [LCNPSettings wallpaperThemes];
        if (sender.tag < 0 || sender.tag >= (NSInteger)themes.count) return;
        // 主题与相册图二选一：选主题先清图片，清不掉不假装已换。
        if ([LCNPSettings hasCustomWallpaper] &&
            ![LCNPSettings setCustomWallpaperData:nil]) {
            LCNPShowAlert(self, @"设置失败", @"清除相册图片失败，请重试。");
            return;
        }
        [LCNPSettings setSelectedWallpaperThemeID:
            themes[sender.tag][@"id"]];
        [[LCNPDesktopManager sharedManager] applyModuleSettings];
        [self.tableView reloadData];
    } @catch (NSException *exception) {
        LCNPShowAlert(self, @"设置失败", @"设置主题时出错，请重试。");
    }
}

- (void)tableView:(UITableView *)tableView
didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section != 1) return;
    NSInteger actionRow = [LCNPSettings hasCustomWallpaper]
        ? MAX(0, indexPath.row - 1) : indexPath.row;
    if (actionRow == 0) {
        if (self.photoLoading) return;
        [self showPhotoLoading:@"正在打开相册…"];
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            PHPickerConfiguration *config = [[PHPickerConfiguration alloc] init];
            config.selectionLimit = 1;
            config.filter = [PHPickerFilter imagesFilter];
            config.preferredAssetRepresentationMode =
                PHPickerConfigurationAssetRepresentationModeCompatible;
            PHPickerViewController *picker =
                [[PHPickerViewController alloc] initWithConfiguration:config];
            picker.delegate = weakSelf;
            [weakSelf presentViewController:picker animated:YES completion:^{
                [weakSelf hidePhotoLoading];
            }];
        });
        return;
    }
    if (actionRow == 1) {
        if (self.photoLoading) return;
        [self showPhotoLoading:@"正在打开文件…"];
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            UIDocumentPickerViewController *picker =
                [[UIDocumentPickerViewController alloc]
                    initForOpeningContentTypes:@[UTTypeGIF]
                                        asCopy:YES];
            picker.delegate = weakSelf;
            picker.allowsMultipleSelection = NO;
            [weakSelf presentViewController:picker animated:YES completion:^{
                [weakSelf hidePhotoLoading];
            }];
        });
        return;
    }
    if (![LCNPSettings hasCustomWallpaper] &&
        [LCNPSettings selectedWallpaperThemeID].length == 0 &&
        [LCNPSettings wallpaperOpacity] >= 0.999) return;
    if ([LCNPSettings setCustomWallpaperData:nil]) {
        [LCNPSettings setSelectedWallpaperThemeID:nil];
        [LCNPSettings setWallpaperOpacity:1.0];
        [[LCNPDesktopManager sharedManager] applyModuleSettings];
        [self.tableView reloadData];
    } else {
        LCNPShowAlert(self, @"恢复失败", @"清除自定义背景失败，请重试。");
    }
}

- (void)finishPickedWallpaperSaved:(BOOL)saved
                      failureMessage:(NSString *)failureMessage {
    if (!self.photoProcessing) return;
    self.photoProcessing = NO;
    self.photoPickGeneration++;
    [self hidePhotoLoading];
    if (!saved) {
        LCNPShowAlert(self, @"设置失败", failureMessage);
        return;
    }
    [LCNPSettings setSelectedWallpaperThemeID:nil];
    self.customPreviewImage = nil;
    self.customPreviewDataLength = 0;
    [[LCNPDesktopManager sharedManager] applyModuleSettings];
    [self.tableView reloadData];
}

- (void)processPickedGIFData:(NSData *)data {
    NSUInteger generation = self.photoPickGeneration;
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        BOOL animated = [LCNPSettings isAnimatedGIFData:data];
        BOOL saved = animated &&
            data.length <= 16 * 1024 * 1024 &&
            [LCNPSettings setCustomWallpaperData:data];
        NSString *message = !animated
            ? @"请选择动态 GIF。"
            : @"GIF 太大或无法保存，请换一个（16 MB 以内）。";
        dispatch_async(dispatch_get_main_queue(), ^{
            if (weakSelf.photoPickGeneration != generation) return;
            [weakSelf finishPickedWallpaperSaved:saved
                                  failureMessage:message];
        });
    });
}

- (void)processPickedImage:(UIImage *)image {
    NSUInteger generation = self.photoPickGeneration;
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @try {
            CGFloat longEdge = MAX(image.size.width, image.size.height);
            UIImage *output = image;
            if (longEdge > 1600.0) {
                CGFloat scale = 1600.0 / longEdge;
                CGSize size = CGSizeMake(MAX(1.0, image.size.width * scale),
                                         MAX(1.0, image.size.height * scale));
                UIGraphicsImageRendererFormat *format =
                    [UIGraphicsImageRendererFormat defaultFormat];
                format.scale = 1.0;
                format.opaque = YES;
                UIGraphicsImageRenderer *renderer =
                    [[UIGraphicsImageRenderer alloc] initWithSize:size format:format];
                output = [renderer imageWithActions:
                    ^(UIGraphicsImageRendererContext *context) {
                        [image drawInRect:CGRectMake(0, 0, size.width, size.height)];
                    }];
            }
            NSData *data = UIImageJPEGRepresentation(output, 0.82);
            BOOL saved = data.length > 0 &&
                data.length <= 8 * 1024 * 1024 &&
                [LCNPSettings setCustomWallpaperData:data];
            dispatch_async(dispatch_get_main_queue(), ^{
                if (weakSelf.photoPickGeneration != generation) return;
                [weakSelf finishPickedWallpaperSaved:saved
                    failureMessage:@"图片太大或无法保存，请换一张。"];
            });
        } @catch (NSException *exception) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (weakSelf.photoPickGeneration != generation) return;
                [weakSelf finishPickedWallpaperSaved:NO
                    failureMessage:@"设置背景时出错，请重试。"];
            });
        }
    });
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller
    didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *url = urls.firstObject;
    if (url == nil) { [self hidePhotoLoading]; return; }
    NSUInteger generation = [self beginPhotoProcessing];
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        BOOL scoped = [url startAccessingSecurityScopedResource];
        NSData *data = [NSData dataWithContentsOfURL:url];
        if (scoped) [url stopAccessingSecurityScopedResource];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (weakSelf.photoPickGeneration != generation) return;
            if (data.length == 0) {
                [weakSelf finishPickedWallpaperSaved:NO
                    failureMessage:@"没有读到所选 GIF。"];
                return;
            }
            [weakSelf processPickedGIFData:data];
        });
    });
}

- (void)documentPickerWasCancelled:
    (UIDocumentPickerViewController *)controller {
    [self hidePhotoLoading];
}

- (void)picker:(PHPickerViewController *)picker
didFinishPicking:(NSArray<PHPickerResult *> *)results {
    NSItemProvider *provider = results.firstObject.itemProvider;
    if (provider == nil) {
        [picker dismissViewControllerAnimated:YES completion:nil];
        [self hidePhotoLoading];
        return;
    }
    NSUInteger generation = [self beginPhotoProcessing];
    __weak typeof(self) weakSelf = self;
    [picker dismissViewControllerAnimated:YES completion:^{
        // 处理可能已在关闭动画期间完成并收起转圈：只有仍在处理
        // 才补显，绝不能在完成后把转圈重新挂上（此前卡死根源）。
        if (weakSelf.photoProcessing &&
            weakSelf.photoPickGeneration == generation) {
            [weakSelf showPhotoLoading:@"正在处理图片…"];
        }
    }];
    // 动态 GIF 必须拿原始数据：走 UIImage 再转 JPEG 只剩第一帧。
    NSString *gifType = UTTypeGIF.identifier;
    if ([provider hasItemConformingToTypeIdentifier:gifType]) {
        [provider loadDataRepresentationForTypeIdentifier:gifType
            completionHandler:^(NSData *data, NSError *error) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (weakSelf.photoPickGeneration != generation) return;
                    if (data.length == 0) {
                        [weakSelf finishPickedWallpaperSaved:NO
                            failureMessage:@"没有读到所选 GIF。"];
                        return;
                    }
                    if ([LCNPSettings isAnimatedGIFData:data]) {
                        [weakSelf processPickedGIFData:data];
                        return;
                    }
                    UIImage *image = [UIImage imageWithData:data];
                    if (image == nil) {
                        [weakSelf finishPickedWallpaperSaved:NO
                            failureMessage:@"没有读到所选图片。"];
                        return;
                    }
                    [weakSelf processPickedImage:image];
                });
            }];
        return;
    }
    // 静态图优先拿原始数据自己解码，比 loadObjectOfClass:UIImage
    // 在容器环境里更可靠；拿不到再退回 loadObject 兜底一次。
    [provider loadDataRepresentationForTypeIdentifier:UTTypeImage.identifier
        completionHandler:^(NSData *data, NSError *error) {
            UIImage *image = data.length > 0
                ? [UIImage imageWithData:data] : nil;
            if (image != nil) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (weakSelf.photoPickGeneration != generation) return;
                    [weakSelf processPickedImage:image];
                });
                return;
            }
            if (![provider canLoadObjectOfClass:[UIImage class]]) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (weakSelf.photoPickGeneration != generation) return;
                    [weakSelf finishPickedWallpaperSaved:NO
                        failureMessage:@"没有读到所选图片。"];
                });
                return;
            }
            [provider loadObjectOfClass:[UIImage class]
                      completionHandler:^(id<NSItemProviderReading> object,
                                          NSError *loadError) {
                UIImage *loaded = [object isKindOfClass:[UIImage class]]
                    ? (UIImage *)object : nil;
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (weakSelf.photoPickGeneration != generation) return;
                    if (loaded == nil) {
                        [weakSelf finishPickedWallpaperSaved:NO
                            failureMessage:@"没有读到所选图片。"];
                        return;
                    }
                    [weakSelf processPickedImage:loaded];
                });
            }];
        }];
}

@end

#pragma mark - 悬浮球设置页

@interface LCNPFloatingBallSettingsViewController ()
- (void)applyBallSettings;
- (void)configureBallTripleSwitchCell:(UITableViewCell *)cell;
- (void)configureBallPairCell:(UITableViewCell *)cell
                     leftKind:(NSInteger)leftKind
                    rightKind:(NSInteger)rightKind;
- (void)presentBallOptionKind:(NSInteger)kind
                   sourceView:(UIView *)sourceView
                   sourceRect:(CGRect)sourceRect;
@end

@implementation LCNPFloatingBallSettingsViewController

- (instancetype)init {
    return [super initWithStyle:UITableViewStyleInsetGrouped];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    LCNPApplyNativeTableStyle(self, @"悬浮球");
    [self lcnp_installEdgeSwipeBackWithTarget:nil action:NULL];
    self.navigationItem.largeTitleDisplayMode =
        UINavigationItemLargeTitleDisplayModeAlways;
}

- (void)lcnp_refreshPage { [self.tableView reloadData]; }
- (void)applyBallSettings {
    [[LCNPFloatingBallManager sharedManager] applyEnabledSetting];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 4; }
- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return @[@"开关与手势", @"大小与透明度", @"贴边、闲置与红点", @"宠物形象"][section];
}
- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 3) {
        return @"免费下载宠物形象换悬浮球样子，不选还是默认圆球；单击/双击/长按/拖动手势不变。";
    }
    if (section != 2) return nil;
    return @"闲置隐藏后摸屏幕恢复；红点闪烁为悬浮球中心红点呼吸闪烁。";
}
- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return [@[@6, @1, @2, @1][section] integerValue];
}

- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = LCNPCell(tableView, @"LCNPBallSettingsCell",
                                     UITableViewCellStyleSubtitle);
    cell.accessoryView = nil;
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    [[cell.contentView viewWithTag:9101] removeFromSuperview];
    NSString *title = nil;
    NSString *detail = nil;
    UISwitch *toggle = nil;
    if (indexPath.section == 0) {
        NSArray *rows = @[
            @[@"显示悬浮球", @"桌面、多任务与经典模式都显示"],
            @[@"单击", @"展开/收起竖列（运行应用、首页）"],
            @[@"双击", @"打开应用切换卡，不展开竖列"],
            @[@"长按", @"按住 0.5 秒关闭全部应用并回桌面"],
            @[@"拖动", @"松手按速度吸附左/右/上/下四边"],
            @[@"竖列", @"竖列表点击切换，点首页回桌面。长按图标或红叉关闭该应用！"],
        ];
        title = rows[indexPath.row][0];
        detail = rows[indexPath.row][1];
        if (indexPath.row == 0) {
            toggle = [[UISwitch alloc] init];
            toggle.tag = 100;
            toggle.on = [LCNPSettings floatingBallEnabled];
        }
    }
    // 大小/不透明度一排两列、吸附/隐藏等待一排两列：
    // 不直接显示选项，点左右任一列弹出选择。
    if (indexPath.section == 1) {
        [self configureBallPairCell:cell leftKind:0 rightKind:1];
        return cell;
    }
    if (indexPath.section == 2 && indexPath.row == 0) {
        [self configureBallTripleSwitchCell:cell];
        return cell;
    }
    if (indexPath.section == 2 && indexPath.row == 1) {
        [self configureBallPairCell:cell leftKind:2 rightKind:3];
        return cell;
    }
    if (indexPath.section == 3) {
        NSString *petName = [LCNPPet selectedPetName];
        LCNPConfigureNativeCell(cell,
            LCNPSymbolSquareImage(@"pawprint.fill",
                                  [UIColor systemPinkColor]),
            @"宠物商店",
            petName.length > 0
                ? [NSString stringWithFormat:@"当前形象：%@", petName]
                : @"当前形象：默认圆球，点按免费下载宠物");
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        return cell;
    }
    LCNPConfigureNativeCell(cell,
        LCNPSymbolSquareImage(@"circle.circle.fill",
                              [UIColor systemOrangeColor]), title, detail);
    if (toggle != nil) {
        [toggle addTarget:self action:@selector(handleBallSwitch:)
            forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = toggle;
    }
    return cell;
}

- (void)handleBallSwitch:(UISwitch *)sender {
    switch (sender.tag) {
        case 100: [LCNPSettings setFloatingBallEnabled:sender.isOn]; break;
        case 300: [LCNPSettings setFloatingBallIdleHideEnabled:sender.isOn]; break;
        case 400: [LCNPSettings setFloatingBallEdgeSnapEnabled:sender.isOn]; break;
        default: [LCNPSettings setFloatingBallRedDotBlinkEnabled:sender.isOn]; break;
    }
    [self applyBallSettings];
}


- (void)configureBallPairCell:(UITableViewCell *)cell
                     leftKind:(NSInteger)leftKind
                    rightKind:(NSInteger)rightKind {
    cell.contentConfiguration = nil;
    cell.textLabel.hidden = YES;
    cell.detailTextLabel.hidden = YES;
    cell.imageView.hidden = YES;
    cell.backgroundColor = [UIColor colorWithDynamicProvider:
        ^UIColor *(UITraitCollection *traits) {
        return traits.userInterfaceStyle == UIUserInterfaceStyleDark
            ? [UIColor colorWithWhite:1.0 alpha:0.14]
            : [UIColor colorWithWhite:1.0 alpha:0.62];
    }];

    UIView *container = [[UIView alloc] init];
    container.tag = 9101;
    container.translatesAutoresizingMaskIntoConstraints = NO;
    [cell.contentView addSubview:container];

    // 左右两列等宽：上标题、下当前值带箭头，点列弹出选项。
    NSArray<NSNumber *> *kinds = @[@(leftKind), @(rightKind)];
    NSMutableArray<UIView *> *columns = [NSMutableArray array];
    for (NSNumber *kindNumber in kinds) {
        NSInteger kind = kindNumber.integerValue;
        NSString *title = kind == 0 ? @"大小"
            : kind == 1 ? @"不透明度"
            : kind == 2 ? @"吸附等待" : @"隐藏等待";
        NSString *detail = kind == 0
            ? [NSString stringWithFormat:@"%.0f",
                [LCNPSettings floatingBallDiameter]]
            : kind == 1
            ? [NSString stringWithFormat:@"%.0f%%",
                [LCNPSettings floatingBallOpacity] * 100.0]
            : kind == 2
            ? [NSString stringWithFormat:@"%.0f 秒",
                [LCNPSettings floatingBallEdgeSnapDelay]]
            : [NSString stringWithFormat:@"%.0f 秒",
                [LCNPSettings floatingBallIdleHideDelay]];
        NSMutableAttributedString *text = [[NSMutableAttributedString alloc]
            initWithString:[NSString stringWithFormat:@"%@\n%@ ›",
                title, detail]];
        [text addAttributes:@{
            NSFontAttributeName: [UIFont systemFontOfSize:16.0],
            NSForegroundColorAttributeName: [UIColor labelColor],
        } range:NSMakeRange(0, title.length)];
        [text addAttributes:@{
            NSFontAttributeName: [UIFont systemFontOfSize:14.0],
            NSForegroundColorAttributeName: [UIColor secondaryLabelColor],
        } range:NSMakeRange(title.length + 1,
                            text.length - title.length - 1)];
        UIButton *button = [UIButton buttonWithType:UIButtonTypeCustom];
        button.tag = 210 + kind;
        [button setAttributedTitle:text forState:UIControlStateNormal];
        button.titleLabel.numberOfLines = 2;
        button.titleLabel.textAlignment = NSTextAlignmentCenter;
        button.accessibilityLabel =
            [NSString stringWithFormat:@"%@，%@", title, detail];
        [button addTarget:self action:@selector(handleBallPairTap:)
            forControlEvents:UIControlEventTouchUpInside];
        [columns addObject:button];
    }
    UIStackView *rowStack = [[UIStackView alloc]
        initWithArrangedSubviews:columns];
    rowStack.axis = UILayoutConstraintAxisHorizontal;
    rowStack.alignment = UIStackViewAlignmentCenter;
    rowStack.distribution = UIStackViewDistributionFillEqually;
    rowStack.spacing = 8.0;
    rowStack.translatesAutoresizingMaskIntoConstraints = NO;
    [container addSubview:rowStack];
    [NSLayoutConstraint activateConstraints:@[
        [container.topAnchor constraintEqualToAnchor:cell.contentView.topAnchor
                                            constant:10.0],
        [container.leadingAnchor
            constraintEqualToAnchor:cell.contentView.leadingAnchor
                           constant:16.0],
        [container.trailingAnchor
            constraintEqualToAnchor:cell.contentView.trailingAnchor
                           constant:-16.0],
        [container.bottomAnchor
            constraintEqualToAnchor:cell.contentView.bottomAnchor
                           constant:-12.0],
        [rowStack.topAnchor constraintEqualToAnchor:container.topAnchor],
        [rowStack.leadingAnchor constraintEqualToAnchor:container.leadingAnchor],
        [rowStack.trailingAnchor
            constraintEqualToAnchor:container.trailingAnchor],
        [rowStack.bottomAnchor constraintEqualToAnchor:container.bottomAnchor],
    ]];
}

- (void)handleBallPairTap:(UIButton *)sender {
    [self presentBallOptionKind:sender.tag - 210
                     sourceView:sender
                     sourceRect:sender.bounds];
}

- (void)configureBallTripleSwitchCell:(UITableViewCell *)cell {
    cell.contentConfiguration = nil;
    cell.textLabel.hidden = YES;
    cell.detailTextLabel.hidden = YES;
    cell.imageView.hidden = YES;
    cell.backgroundColor = [UIColor colorWithDynamicProvider:
        ^UIColor *(UITraitCollection *traits) {
        return traits.userInterfaceStyle == UIUserInterfaceStyleDark
            ? [UIColor colorWithWhite:1.0 alpha:0.14]
            : [UIColor colorWithWhite:1.0 alpha:0.62];
    }];

    UIView *container = [[UIView alloc] init];
    container.tag = 9101;
    container.translatesAutoresizingMaskIntoConstraints = NO;
    [cell.contentView addSubview:container];

    // 贴边吸附 / 闲置隐藏 / 红点闪烁三开关一排、等宽三列：
    // 每列上标题下开关居中，沿用原 tag、存值与处理。
    NSArray<NSString *> *titles = @[@"贴边吸附", @"闲置隐藏", @"红点闪烁"];
    NSArray<NSNumber *> *tags = @[@400, @300, @500];
    NSArray<NSNumber *> *states = @[
        @([LCNPSettings floatingBallEdgeSnapEnabled]),
        @([LCNPSettings floatingBallIdleHideEnabled]),
        @([LCNPSettings floatingBallRedDotBlinkEnabled]),
    ];
    NSMutableArray<UIView *> *columns = [NSMutableArray array];
    for (NSInteger i = 0; i < (NSInteger)titles.count; i++) {
        UILabel *label = [[UILabel alloc] init];
        label.text = titles[i];
        label.font = [UIFont systemFontOfSize:15.0];
        label.textColor = [UIColor labelColor];
        label.textAlignment = NSTextAlignmentCenter;
        label.adjustsFontSizeToFitWidth = YES;
        label.minimumScaleFactor = 0.8;
        UISwitch *toggle = [[UISwitch alloc] init];
        toggle.tag = tags[i].integerValue;
        toggle.on = states[i].boolValue;
        toggle.accessibilityLabel = titles[i];
        [toggle addTarget:self action:@selector(handleBallSwitch:)
            forControlEvents:UIControlEventValueChanged];
        UIStackView *column = [[UIStackView alloc]
            initWithArrangedSubviews:@[label, toggle]];
        column.axis = UILayoutConstraintAxisVertical;
        column.alignment = UIStackViewAlignmentCenter;
        column.spacing = 6.0;
        [columns addObject:column];
    }
    UIStackView *rowStack = [[UIStackView alloc]
        initWithArrangedSubviews:columns];
    rowStack.axis = UILayoutConstraintAxisHorizontal;
    rowStack.alignment = UIStackViewAlignmentCenter;
    rowStack.distribution = UIStackViewDistributionFillEqually;
    rowStack.spacing = 8.0;
    rowStack.translatesAutoresizingMaskIntoConstraints = NO;
    [container addSubview:rowStack];
    [NSLayoutConstraint activateConstraints:@[
        [container.topAnchor constraintEqualToAnchor:cell.contentView.topAnchor
                                            constant:10.0],
        [container.leadingAnchor
            constraintEqualToAnchor:cell.contentView.leadingAnchor
                           constant:16.0],
        [container.trailingAnchor
            constraintEqualToAnchor:cell.contentView.trailingAnchor
                           constant:-16.0],
        [container.bottomAnchor
            constraintEqualToAnchor:cell.contentView.bottomAnchor
                           constant:-12.0],
        [rowStack.topAnchor constraintEqualToAnchor:container.topAnchor],
        [rowStack.leadingAnchor constraintEqualToAnchor:container.leadingAnchor],
        [rowStack.trailingAnchor
            constraintEqualToAnchor:container.trailingAnchor],
        [rowStack.bottomAnchor constraintEqualToAnchor:container.bottomAnchor],
    ]];
}

- (void)tableView:(UITableView *)tableView
didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section == 3) {
        LCNPPetStoreViewController *store =
            [[LCNPPetStoreViewController alloc] init];
        [self.navigationController pushViewController:store animated:YES];
    }
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // 从宠物商店回来刷新当前形象行。
    [self.tableView reloadData];
}

- (void)presentBallOptionKind:(NSInteger)kind
                   sourceView:(UIView *)sourceView
                   sourceRect:(CGRect)sourceRect {
    BOOL isSize = (kind == 0);
    BOOL isOpacity = (kind == 1);
    BOOL isEdge = (kind == 2);

    NSString *title = isSize ? @"大小"
        : isOpacity ? @"不透明度"
        : isEdge ? @"吸附等待" : @"隐藏等待";
    NSArray<NSNumber *> *options = isSize
        ? @[@36, @48, @60, @72]
        : isOpacity ? @[@0.30, @0.50, @0.80, @1.0]
        : isEdge ? @[@1, @3, @5, @8, @10]
                 : @[@1, @3, @5, @8, @10];
    CGFloat current = isSize ? [LCNPSettings floatingBallDiameter]
        : isOpacity ? [LCNPSettings floatingBallOpacity]
        : isEdge ? [LCNPSettings floatingBallEdgeSnapDelay]
                 : [LCNPSettings floatingBallIdleHideDelay];
    CGFloat tolerance = isOpacity ? 0.0051 : 0.51;

    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:title message:nil
                  preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    for (NSNumber *option in options) {
        CGFloat value = option.doubleValue;
        NSString *label = isOpacity
            ? [NSString stringWithFormat:@"%.0f%%", value * 100.0]
            : (isSize ? option.stringValue
                      : [NSString stringWithFormat:@"%@秒", option.stringValue]);
        if (fabs(current - value) < tolerance) {
            label = [@"✓ " stringByAppendingString:label];
        }
        [sheet addAction:[UIAlertAction actionWithTitle:label
            style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *action) {
                if (isSize) {
                    [LCNPSettings setFloatingBallDiameter:value];
                } else if (isOpacity) {
                    [LCNPSettings setFloatingBallOpacity:value];
                } else if (isEdge) {
                    [LCNPSettings setFloatingBallEdgeSnapDelay:value];
                } else {
                    [LCNPSettings setFloatingBallIdleHideDelay:value];
                }
                [weakSelf applyBallSettings];
                [weakSelf.tableView reloadData];
            }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消"
        style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = sourceView;
    sheet.popoverPresentationController.sourceRect = sourceRect;
    [self presentViewController:sheet animated:YES completion:nil];
}

@end

#pragma mark - 后台保活设置页（三合一同款）

@interface LCNPKeepAliveSettingsViewController ()
@end

@implementation LCNPKeepAliveSettingsViewController

- (instancetype)init {
    return [super initWithStyle:UITableViewStyleInsetGrouped];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    LCNPApplyNativeTableStyle(self, @"后台保活");
    [self lcnp_installEdgeSwipeBackWithTarget:nil action:NULL];
    self.navigationItem.largeTitleDisplayMode =
        UINavigationItemLargeTitleDisplayModeAlways;
}

- (void)lcnp_refreshPage { [self.tableView reloadData]; }

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 1;
}
- (NSString *)tableView:(UITableView *)tableView
titleForHeaderInSection:(NSInteger)section {
    return @"后台保活";
}
- (NSString *)tableView:(UITableView *)tableView
titleForFooterInSection:(NSInteger)section {
    // 三合一原说明：时长与省电保护的判定口径照搬。
    return @"进后台播放无声音频防回收，回前台自动停播且不打断音乐。"
           @"保活时长点按选择，到时自动停播。最小化省电保护在 LC "
           @"本体判定：任务关完自动停保活；在 App 内（guest）保活"
           @"由该 App 进程播放，关掉该 App 即停止。";
}
- (NSInteger)tableView:(UITableView *)tableView
 numberOfRowsInSection:(NSInteger)section {
    return 3;
}

- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = LCNPCell(tableView, @"LCNPKeepAliveSettingsCell",
                                     UITableViewCellStyleSubtitle);
    cell.accessoryView = nil;
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    NSString *title = nil;
    NSString *detail = nil;
    if (indexPath.row == 0) {
        title = @"后台保活（无声音频）";
        detail = @"功能开关，关掉切后台会被系统回收";
        UISwitch *toggle = [[UISwitch alloc] init];
        toggle.tag = 100;
        toggle.on = [LCNPSettings backgroundKeepAliveEnabled];
        [toggle addTarget:self action:@selector(handleKeepAliveSwitch:)
            forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = toggle;
    } else if (indexPath.row == 1) {
        title = @"保活时长";
        detail = [self keepAliveDurationName:
            [LCNPSettings backgroundKeepAliveMinutes]];
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    } else {
        title = @"最小化省电保护";
        detail = @"LC 本体里任务关完自动停保活";
        UISwitch *toggle = [[UISwitch alloc] init];
        toggle.tag = 101;
        toggle.on = [LCNPSettings backgroundKeepAlivePowerSaveEnabled];
        [toggle addTarget:self action:@selector(handleKeepAliveSwitch:)
            forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = toggle;
    }
    LCNPConfigureNativeCell(cell,
        LCNPSymbolSquareImage(@"bolt.heart.fill",
                              [UIColor systemGreenColor]), title, detail);
    return cell;
}

- (void)handleKeepAliveSwitch:(UISwitch *)sender {
    if (sender.tag == 100) {
        [LCNPSettings setBackgroundKeepAliveEnabled:sender.isOn];
    } else {
        [LCNPSettings setBackgroundKeepAlivePowerSaveEnabled:sender.isOn];
    }
    // 三合一同款：开关/省电保护切换立刻同步（关掉立刻停播）。
    [LCNPGuestManager syncBackgroundKeepAlive];
}

- (NSString *)keepAliveDurationName:(CGFloat)minutes {
    if (minutes <= 0) return @"无限";
    if (minutes == 60) return @"1 小时";
    if (minutes == 120) return @"2 小时";
    if (minutes == 240) return @"4 小时";
    return [NSString stringWithFormat:@"%.0f 分钟", minutes];
}

- (void)tableView:(UITableView *)tableView
didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.row != 1) return;
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:@"保活时长"
                         message:@"进后台后保活多久，到时自动停播"
                  preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    CGFloat current = [LCNPSettings backgroundKeepAliveMinutes];
    for (NSNumber *value in @[@0, @15, @30, @60, @120, @240]) {
        CGFloat minutes = value.doubleValue;
        NSString *title = [self keepAliveDurationName:minutes];
        if (current == minutes) {
            title = [@"✓ " stringByAppendingString:title];
        }
        [sheet addAction:[UIAlertAction actionWithTitle:title
            style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *action) {
                [LCNPSettings setBackgroundKeepAliveMinutes:minutes];
                [LCNPGuestManager syncBackgroundKeepAlive];
                [weakSelf.tableView reloadData];
            }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消"
        style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = tableView;
    sheet.popoverPresentationController.sourceRect =
        [tableView rectForRowAtIndexPath:indexPath];
    [self presentViewController:sheet animated:YES completion:nil];
}

@end

#pragma mark - 清除缓存（设置页·存储区）

// 清理口径（与大哥确认）：设置页「存储」区直接清，不用关
// 插件回 LC 原生设置。只清可再生缓存与卸载留下的空残留：
// 宿主 Library/Caches、tmp、插件图标缓存、源图标/目录缓存、
// 下载目录里已无任务对应的孤儿目录，以及 LC 文件目录下卸载
// 残留的零字节文件与空目录（含无 Info.plist 的空 .app 残骸、
// 无已装应用对应的空数据容器）。严守不删：已装应用本体与
// 数据容器内容、Tweaks 模块、设置/源列表/桌面存档、自定义
// 图标与背景、插件备份、下载任务表与仍有任务（含失败待重试、
// 已下完待安装）的已下分段。拿不准（符号链接、plist/json/
// dylib、非空未知容器）一律不删。

static NSString *LCNPStandardPath(NSURL *url) {
    return url.path.stringByStandardizingPath ?: @"";
}

static BOOL LCNPPathIsSymlink(NSString *path) {
    struct stat info;
    if (path.length == 0 ||
        lstat(path.fileSystemRepresentation, &info) != 0) {
        return NO;
    }
    return S_ISLNK(info.st_mode);
}

/// 递归算大小：符号链接只算链接本身不跟随目标，防把目标
/// 大小算进可清量、更防误删目标内容。
static unsigned long long LCNPPathSize(NSURL *url) {
    @try {
        NSString *path = url.path;
        struct stat info;
        if (path.length == 0 ||
            lstat(path.fileSystemRepresentation, &info) != 0) {
            return 0;
        }
        if (!S_ISDIR(info.st_mode)) {
            return S_ISREG(info.st_mode)
                ? (unsigned long long)MAX(info.st_size, 0) : 0;
        }
        unsigned long long total = 0;
        NSArray<NSURL *> *children = [[NSFileManager defaultManager]
            contentsOfDirectoryAtURL:url
            includingPropertiesForKeys:nil
            options:0 error:NULL];
        for (NSURL *child in children) {
            total += LCNPPathSize(child);
        }
        return total;
    } @catch (NSException *exception) {
        return 0;
    }
}

static void LCNPAddCacheTarget(NSMutableArray<NSURL *> *targets,
                               NSMutableSet<NSString *> *seen,
                               NSURL *url) {
    NSString *path = LCNPStandardPath(url);
    if (path.length == 0 || [seen containsObject:path]) return;
    // 祖先已在清理名单里，子项不用重复登记（大小不重复算）。
    for (NSString *existing in seen) {
        if ([path hasPrefix:[existing stringByAppendingString:@"/"]]) {
            return;
        }
    }
    // 反向：新登记的是祖先时，摘掉先登记的子项，
    // 大小/项数不重复算，删除也不重复报错。
    NSString *prefix = [path stringByAppendingString:@"/"];
    NSMutableArray<NSURL *> *kept = [NSMutableArray array];
    for (NSURL *target in targets) {
        NSString *existing = LCNPStandardPath(target);
        if ([existing hasPrefix:prefix]) {
            [seen removeObject:existing];
        } else {
            [kept addObject:target];
        }
    }
    [targets setArray:kept];
    [seen addObject:path];
    [targets addObject:[NSURL fileURLWithPath:path]];
}

static NSURL *LCNPDocumentsURL(void) {
    return [[[NSFileManager defaultManager]
        URLsForDirectory:NSDocumentDirectory
               inDomains:NSUserDomainMask] firstObject];
}

/// 应用组容器：与 sharedApplicationsURL 同口径反推
/// （group/LiveContainer/Applications 上两级），取不到再问宿主。
static NSURL *LCNPGroupContainerURL(void) {
    NSURL *shared = [LCNPEnv sharedApplicationsURL];
    if (shared != nil) {
        return [[shared URLByDeletingLastPathComponent]
            URLByDeletingLastPathComponent];
    }
    @try {
        NSString *groupID = LCNPStringFromObject(
            LCNPCallObjectClassMethod(@"LCSharedUtils", @"appGroupID"));
        if (groupID.length > 0) {
            return [[NSFileManager defaultManager]
                containerURLForSecurityApplicationGroupIdentifier:groupID];
        }
    } @catch (NSException *exception) {
    }
    return nil;
}

/// 已装应用与数据容器的保护路径集（标准化绝对路径）。
static NSSet<NSString *> *LCNPProtectedPaths(void) {
    NSMutableSet<NSString *> *protectedPaths = [NSMutableSet set];
    NSURL *documents = LCNPDocumentsURL();
    NSURL *group = LCNPGroupContainerURL();
    // Tweaks 模块两处都不碰（原生 Documents 与应用组各一份）。
    if (documents != nil) {
        [protectedPaths addObject:LCNPStandardPath(
            [documents URLByAppendingPathComponent:@"Tweaks"
                                       isDirectory:YES])];
    }
    if (group != nil) {
        [protectedPaths addObject:LCNPStandardPath(
            [group URLByAppendingPathComponent:@"LiveContainer/Tweaks"
                                   isDirectory:YES])];
    }
    // 自定义图标（用户资产，不是缓存）；旧版备份 backup/
    // 同样保护，清缓存/空残留扫描不碰。
    for (NSURL *base in @[documents ?: [NSNull null],
                          group ?: [NSNull null]]) {
        if (![base isKindOfClass:[NSURL class]]) continue;
        [protectedPaths addObject:LCNPStandardPath(
            [base URLByAppendingPathComponent:
                @"LC-iOSNative/CustomIcons" isDirectory:YES])];
        [protectedPaths addObject:LCNPStandardPath(
            [base URLByAppendingPathComponent:
                @"LC-iOSNative/backup" isDirectory:YES])];
    }
    @try {
        for (LCNPAppModel *app in [LCNPEnv scanApps]) {
            if (app.appURL != nil) {
                [protectedPaths addObject:LCNPStandardPath(app.appURL)];
            }
            NSMutableSet<NSString *> *folders = [NSMutableSet set];
            if (app.dataUUID.length > 0) [folders addObject:app.dataUUID];
            for (NSDictionary *container in
                 [LCNPEnv containersForApp:app]) {
                NSString *folder =
                    LCNPStringFromObject(container[@"folderName"]);
                if (folder.length > 0) [folders addObject:folder];
            }
            for (NSString *folder in folders) {
                // 容器名必须是单个路径分量，异常名不拼路径。
                if ([folder containsString:@"/"] ||
                    [folder isEqualToString:@"."] ||
                    [folder isEqualToString:@".."]) {
                    continue;
                }
                if (documents != nil) {
                    [protectedPaths addObject:LCNPStandardPath(
                        [documents URLByAppendingPathComponent:
                            [@"Data/Application"
                                stringByAppendingPathComponent:folder]
                            isDirectory:YES])];
                }
                if (group != nil) {
                    [protectedPaths addObject:LCNPStandardPath(
                        [group URLByAppendingPathComponent:
                            [@"LiveContainer/Data/Application"
                                stringByAppendingPathComponent:folder]
                            isDirectory:YES])];
                }
            }
        }
    } @catch (NSException *exception) {
    }
    return protectedPaths;
}

/// 空残留判定：子树全部是零字节文件/空目录才算空残留，
/// 收集其中的零字节文件与空目录。保护路径、符号链接、
/// plist/json/dylib、非空文件都会让整棵子树判非空不删。
static BOOL LCNPCollectEmptyResidue(NSURL *url, NSInteger depth,
    NSSet<NSString *> *protectedPaths,
    NSMutableArray<NSURL *> *targets, NSMutableSet<NSString *> *seen) {
    @try {
        NSString *path = LCNPStandardPath(url);
        if (path.length == 0 || [protectedPaths containsObject:path] ||
            LCNPPathIsSymlink(path)) {
            return NO;
        }
        struct stat info;
        if (lstat(path.fileSystemRepresentation, &info) != 0) {
            return NO;
        }
        NSString *name = url.lastPathComponent ?: @"";
        if (!S_ISDIR(info.st_mode)) {
            if ([name isEqualToString:@".DS_Store"]) {
                LCNPAddCacheTarget(targets, seen, url);
                return YES;
            }
            if (!S_ISREG(info.st_mode) || info.st_size != 0) return NO;
            NSString *extension = name.pathExtension.lowercaseString;
            if ([extension isEqualToString:@"plist"] ||
                [extension isEqualToString:@"json"] ||
                [extension isEqualToString:@"dylib"]) {
                return NO;
            }
            LCNPAddCacheTarget(targets, seen, url);
            return YES;
        }
        if (depth > 4) return NO;
        // 下载目录整棵不进空残留扫描：任务表与续传分段只由
        // 孤儿判定管，零字节分段/空任务目录也不在这里动。
        if ([name isEqualToString:@"Downloads"] &&
            [LCNPStandardPath([url URLByDeletingLastPathComponent])
                hasSuffix:@"LC-iOSNative/SourceBox"]) {
            return NO;
        }
        // 已装应用包（有 Info.plist）整包不碰；无 Info.plist
        // 且全空的 .app 是卸载残骸，整目录清掉。
        BOOL isAppBundle =
            [name.pathExtension caseInsensitiveCompare:@"app"] ==
                NSOrderedSame;
        if (isAppBundle &&
            [[NSFileManager defaultManager] fileExistsAtPath:
                [path stringByAppendingPathComponent:@"Info.plist"]]) {
            return NO;
        }
        NSArray<NSURL *> *children = [[NSFileManager defaultManager]
            contentsOfDirectoryAtURL:url
            includingPropertiesForKeys:nil options:0 error:NULL];
        if (children == nil) return NO;
        NSMutableArray<NSURL *> *childTargets = [NSMutableArray array];
        NSMutableSet<NSString *> *childSeen =
            [NSMutableSet setWithSet:seen];
        BOOL allEmpty = YES;
        for (NSURL *child in children) {
            if (!LCNPCollectEmptyResidue(child, depth + 1,
                    protectedPaths, childTargets, childSeen)) {
                allEmpty = NO;
            }
        }
        if (!allEmpty) {
            // 子树里有真内容：只清其中确认的空文件/空子目录，
            // 本目录保留。
            for (NSURL *target in childTargets) {
                LCNPAddCacheTarget(targets, seen, target);
            }
            return NO;
        }
        // 整棵全空：只登记本目录一处，删除时整棵带走。
        LCNPAddCacheTarget(targets, seen, url);
        return YES;
    } @catch (NSException *exception) {
        return NO;
    }
}

/// 收集全部可清目标（不删除）。后台队列调用。
static NSArray<NSURL *> *LCNPCollectCacheTargets(void) {
    NSMutableArray<NSURL *> *targets = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    NSFileManager *fileManager = [NSFileManager defaultManager];
    NSURL *documents = LCNPDocumentsURL();
    NSURL *group = LCNPGroupContainerURL();
    NSMutableArray<NSURL *> *cacheDirectories = [NSMutableArray array];
    NSMutableArray<NSURL *> *hostCacheDirectories =
        [NSMutableArray array];
    NSURL *caches = [[fileManager URLsForDirectory:NSCachesDirectory
                                          inDomains:NSUserDomainMask]
        firstObject];
    if (caches != nil) [hostCacheDirectories addObject:caches];
    NSString *temporary = NSTemporaryDirectory();
    if (temporary.length > 0) {
        [hostCacheDirectories addObject:
            [NSURL fileURLWithPath:temporary isDirectory:YES]];
    }
    NSMutableArray<NSURL *> *pluginBases = [NSMutableArray array];
    if (documents != nil) [pluginBases addObject:documents];
    if (group != nil &&
        ![LCNPStandardPath(group) isEqualToString:
            LCNPStandardPath(documents)]) {
        [pluginBases addObject:group];
    }
    for (NSURL *base in pluginBases) {
        for (NSString *relative in @[@"LC-iOSNative/IconCache",
                                     @"LC-iOSNative/SourceBox/Icons",
                                     @"LC-iOSNative/SourceBox/SourceCache"]) {
            [cacheDirectories addObject:
                [base URLByAppendingPathComponent:relative
                                      isDirectory:YES]];
        }
    }
    // 缓存目录只清内容、保留目录本身，宿主/插件下次写入不扑空。
    // 宿主 Caches/tmp 不分归属：近 1 小时内改动过的子项保留，
    // 防清掉宿主进行中的安装/下载临时文件；插件自有缓存照清。
    NSDate *recentCutoff = [NSDate dateWithTimeIntervalSinceNow:-3600];
    for (NSURL *directory in hostCacheDirectories) {
        NSArray<NSURL *> *children = [fileManager
            contentsOfDirectoryAtURL:directory
            includingPropertiesForKeys:@[NSURLContentModificationDateKey]
            options:0 error:NULL];
        for (NSURL *child in children) {
            NSDate *modified = nil;
            [child getResourceValue:&modified
                             forKey:NSURLContentModificationDateKey
                              error:NULL];
            if (modified != nil &&
                [modified compare:recentCutoff] == NSOrderedDescending) {
                continue;
            }
            LCNPAddCacheTarget(targets, seen, child);
        }
    }
    for (NSURL *directory in cacheDirectories) {
        NSArray<NSURL *> *children = [fileManager
            contentsOfDirectoryAtURL:directory
            includingPropertiesForKeys:nil options:0 error:NULL];
        for (NSURL *child in children) {
            LCNPAddCacheTarget(targets, seen, child);
        }
    }
    // 下载孤儿目录：任务表里已无对应任务的目录才清；任务表
    // 读不出就整项跳过，宁可不清也不误删续传分段。
    for (NSURL *base in pluginBases) {
        NSURL *downloads = [base URLByAppendingPathComponent:
            @"LC-iOSNative/SourceBox/Downloads" isDirectory:YES];
        NSData *jobsData = [NSData dataWithContentsOfURL:
            [downloads URLByAppendingPathComponent:@"jobs.json"]];
        id jobs = jobsData.length > 0
            ? [NSJSONSerialization JSONObjectWithData:jobsData
                                              options:0 error:NULL]
            : nil;
        if (![jobs isKindOfClass:[NSArray class]]) continue;
        NSMutableSet<NSString *> *jobIDs = [NSMutableSet set];
        for (id job in (NSArray *)jobs) {
            if ([job isKindOfClass:[NSDictionary class]] &&
                [job[@"id"] isKindOfClass:[NSString class]]) {
                [jobIDs addObject:job[@"id"]];
            }
        }
        NSArray<NSURL *> *children = [fileManager
            contentsOfDirectoryAtURL:downloads
            includingPropertiesForKeys:@[NSURLIsDirectoryKey]
            options:0 error:NULL];
        for (NSURL *child in children) {
            NSNumber *isDirectory = nil;
            [child getResourceValue:&isDirectory
                             forKey:NSURLIsDirectoryKey error:NULL];
            if (isDirectory != nil && !isDirectory.boolValue) continue;
            if ([jobIDs containsObject:child.lastPathComponent]) {
                continue;
            }
            LCNPAddCacheTarget(targets, seen, child);
        }
    }
    // 卸载空残留：Documents 与应用组 LiveContainer 两棵树。
    NSSet<NSString *> *protectedPaths = LCNPProtectedPaths();
    NSMutableArray<NSURL *> *roots = [NSMutableArray array];
    if (documents != nil) [roots addObject:documents];
    if (group != nil) {
        [roots addObject:[group URLByAppendingPathComponent:
            @"LiveContainer" isDirectory:YES]];
        [roots addObject:[group URLByAppendingPathComponent:
            @"LC-iOSNative" isDirectory:YES]];
    }
    for (NSURL *root in roots) {
        NSArray<NSURL *> *children = [fileManager
            contentsOfDirectoryAtURL:root
            includingPropertiesForKeys:nil options:0 error:NULL];
        for (NSURL *child in children) {
            // 下载目录由孤儿判定单独管，空残留扫描不进，
            // 免得动到任务表与续传分段。
            if ([child.lastPathComponent isEqualToString:@"Downloads"] &&
                [LCNPStandardPath([child URLByDeletingLastPathComponent])
                    hasSuffix:@"LC-iOSNative/SourceBox"]) {
                continue;
            }
            LCNPCollectEmptyResidue(child, 1, protectedPaths,
                                    targets, seen);
        }
    }
    return targets;
}

static unsigned long long LCNPcacheTargetsSize(
    NSArray<NSURL *> *targets) {
    unsigned long long total = 0;
    for (NSURL *target in targets) total += LCNPPathSize(target);
    return total;
}

static NSString *LCNPByteCountText(unsigned long long bytes) {
    return [NSByteCountFormatter
        stringFromByteCount:(long long)bytes
                 countStyle:NSByteCountFormatterCountStyleFile];
}


#pragma mark - 数据管理（同一套，不回原生设置）

/// 在用数据文件夹名集合：私有与应用组两处已装应用的
/// LCDataUUID 与 LCContainers 全部登记（同名应用两处都读，
/// 防私有优先去重漏掉共享那份的容器），运行中应用一并保护。
static NSSet<NSString *> *LCNPUsedDataFolderNames(void) {
    NSMutableSet<NSString *> *used = [NSMutableSet set];
    @try {
        for (LCNPAppModel *app in [LCNPEnv scanApps]) {
            if (app.dataUUID.length > 0) [used addObject:app.dataUUID];
            for (NSDictionary *container in
                 [LCNPEnv containersForApp:app]) {
                NSString *folder =
                    LCNPStringFromObject(container[@"folderName"]);
                if (folder.length > 0) [used addObject:folder];
            }
        }
        for (LCNPAppModel *app in
             [[LCNPGuestManager sharedManager]
                 floatingDockRunningApps]) {
            if (app.dataUUID.length > 0) [used addObject:app.dataUUID];
            for (NSDictionary *container in
                 [LCNPEnv containersForApp:app]) {
                NSString *folder =
                    LCNPStringFromObject(container[@"folderName"]);
                if (folder.length > 0) [used addObject:folder];
            }
        }
        // 两处 Applications 原始扫描补登记：同名私有/共享各一份时
        // scanApps 只留一份，另一份的容器不能误判未用。
        for (NSURL *appsURL in @[[LCNPEnv privateApplicationsURL]
                                      ?: [NSNull null],
                                  [LCNPEnv sharedApplicationsURL]
                                      ?: [NSNull null]]) {
            if (![appsURL isKindOfClass:[NSURL class]]) continue;
            NSArray<NSURL *> *entries = [[NSFileManager defaultManager]
                contentsOfDirectoryAtURL:appsURL
                includingPropertiesForKeys:nil options:0 error:NULL];
            for (NSURL *entry in entries) {
                if ([entry.pathExtension
                        caseInsensitiveCompare:@"app"] != NSOrderedSame) {
                    continue;
                }
                NSDictionary *info = [NSDictionary
                    dictionaryWithContentsOfURL:
                        [entry URLByAppendingPathComponent:
                            @"LCAppInfo.plist"]];
                if (![info isKindOfClass:[NSDictionary class]]) continue;
                NSString *uuid =
                    LCNPStringFromObject(info[@"LCDataUUID"]);
                if (uuid.length > 0) [used addObject:uuid];
                id containers = info[@"LCContainers"];
                if ([containers isKindOfClass:[NSArray class]]) {
                    for (id item in (NSArray *)containers) {
                        if (![item isKindOfClass:[NSDictionary class]]) {
                            continue;
                        }
                        NSString *folder = LCNPStringFromObject(
                            ((NSDictionary *)item)[@"folderName"]);
                        if (folder.length > 0) [used addObject:folder];
                    }
                }
            }
        }
    } @catch (NSException *exception) {
    }
    return used;
}

/// 数据文件夹根：私有 Documents/Data/Application 与
/// 应用组 LiveContainer/Data/Application，与宿主同一套。
static NSArray<NSDictionary *> *LCNPDataFolderRoots(void) {
    NSMutableArray<NSDictionary *> *roots = [NSMutableArray array];
    NSURL *documents = LCNPDocumentsURL();
    if (documents != nil) {
        [roots addObject:@{@"title": @"私有",
            @"url": [documents URLByAppendingPathComponent:
                @"Data/Application" isDirectory:YES]}];
    }
    NSURL *group = LCNPGroupContainerURL();
    if (group != nil) {
        [roots addObject:@{@"title": @"应用组",
            @"url": [group URLByAppendingPathComponent:
                @"LiveContainer/Data/Application" isDirectory:YES]}];
    }
    return roots;
}

/// 未用数据文件夹：不在在用集合、非符号链接、单个路径分量。
static NSArray<NSDictionary *> *LCNPCollectUnusedDataFolders(void) {
    NSSet<NSString *> *used = LCNPUsedDataFolderNames();
    NSMutableArray<NSDictionary *> *result = [NSMutableArray array];
    NSFileManager *fileManager = [NSFileManager defaultManager];
    for (NSDictionary *root in LCNPDataFolderRoots()) {
        NSURL *rootURL = root[@"url"];
        NSArray<NSURL *> *children = [fileManager
            contentsOfDirectoryAtURL:rootURL
            includingPropertiesForKeys:@[NSURLIsDirectoryKey]
            options:0 error:NULL];
        for (NSURL *child in children) {
            NSString *name = child.lastPathComponent ?: @"";
            if (name.length == 0 || [used containsObject:name] ||
                [name containsString:@"/"] ||
                [name isEqualToString:@"."] ||
                [name isEqualToString:@".."] ||
                LCNPPathIsSymlink(child.path)) {
                continue;
            }
            NSNumber *isDirectory = nil;
            [child getResourceValue:&isDirectory
                             forKey:NSURLIsDirectoryKey error:NULL];
            if (isDirectory == nil || !isDirectory.boolValue) continue;
            [result addObject:@{@"name": name,
                                @"where": root[@"title"],
                                @"url": child,
                                @"size": @(LCNPPathSize(child))}];
        }
    }
    [result sortUsingComparator:
        ^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            return [b[@"size"] compare:a[@"size"]];
        }];
    return result;
}

@implementation LCNPDataManageViewController

- (instancetype)init {
    return [super initWithStyle:UITableViewStyleInsetGrouped];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"数据管理";
    self.unusedFolders = @[];
    [self reloadUnused];
}

- (void)reloadUnused {
    if (self.loading) return;
    self.loading = YES;
    [self.tableView reloadData];
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(
        QOS_CLASS_UTILITY, 0), ^{
        NSArray<NSDictionary *> *folders =
            LCNPCollectUnusedDataFolders();
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (strongSelf == nil) return;
            strongSelf.loading = NO;
            strongSelf.unusedFolders = folders;
            [strongSelf.tableView reloadData];
        });
    });
}

- (unsigned long long)totalUnusedSize {
    unsigned long long total = 0;
    for (NSDictionary *folder in self.unusedFolders) {
        total += [folder[@"size"] unsignedLongLongValue];
    }
    return total;
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 3;
}

- (NSString *)tableView:(UITableView *)tableView
titleForHeaderInSection:(NSInteger)section {
    if (section == 0) return @"未用数据文件夹";
    if (section == 1) return @"应用组";
    return nil;
}

- (NSString *)tableView:(UITableView *)tableView
titleForFooterInSection:(NSInteger)section {
    if (section == 0) {
        return @"已卸载应用留下的数据文件夹。删除前会再次核对"
            @"是否仍未被任何已装或运行中的应用使用，非空文件夹"
            @"也会在确认时标明大小。";
    }
    if (section == 1) {
        return @"应用组容器位置由宿主签名与系统决定，插件与"
            @"已装应用运行时搬移会让应用、模块与数据路径失效，"
            @"无法安全搬移，因此这里不提供假的移动功能。"
            @"清理未用数据文件夹可直接在本页完成。";
    }
    return nil;
}

- (NSInteger)tableView:(UITableView *)tableView
 numberOfRowsInSection:(NSInteger)section {
    if (section == 0) {
        return MAX(1, (NSInteger)self.unusedFolders.count);
    }
    return 1;
}

- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = LCNPCell(tableView, @"LCNPDataManageCell",
                                     UITableViewCellStyleSubtitle);
    cell.accessoryView = nil;
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    if (indexPath.section == 0) {
        if (self.loading) {
            LCNPConfigureNativeCell(cell,
                LCNPSymbolSquareImage(@"hourglass",
                    [UIColor systemGrayColor]),
                @"正在统计…", nil);
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            return cell;
        }
        if (self.unusedFolders.count == 0) {
            LCNPConfigureNativeCell(cell,
                LCNPSymbolSquareImage(@"checkmark.circle.fill",
                    [UIColor systemGreenColor]),
                @"没有未用数据文件夹", nil);
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            return cell;
        }
        NSDictionary *folder = self.unusedFolders[indexPath.row];
        LCNPConfigureNativeCell(cell,
            LCNPSymbolSquareImage(@"folder.fill",
                [UIColor systemOrangeColor]),
            folder[@"name"],
            [NSString stringWithFormat:@"%@ · %@",
                folder[@"where"],
                LCNPByteCountText(
                    [folder[@"size"] unsignedLongLongValue])]);
        return cell;
    }
    if (indexPath.section == 1) {
        NSURL *group = LCNPGroupContainerURL();
        LCNPConfigureNativeCell(cell,
            LCNPSymbolSquareImage(@"externaldrive.fill",
                [UIColor systemGrayColor]),
            @"应用组位置",
            group.path.length > 0 ? group.path : @"取不到应用组容器");
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        return cell;
    }
    BOOL canClean = !self.loading && !self.busy &&
        self.unusedFolders.count > 0;
    LCNPConfigureNativeCell(cell,
        LCNPSymbolSquareImage(@"trash.fill",
            canClean ? [UIColor systemRedColor]
                     : [UIColor systemGrayColor]),
        self.busy ? @"清理中…" : @"清理全部未用数据文件夹",
        self.unusedFolders.count > 0
            ? [NSString stringWithFormat:@"共 %ld 个 · %@",
                  (long)self.unusedFolders.count,
                  LCNPByteCountText([self totalUnusedSize])]
            : nil);
    if (!canClean) {
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    }
    return cell;
}

/// 删除前复核：仍未用、仍在数据根内、非符号链接才删。
- (void)deleteFolders:(NSArray<NSDictionary *> *)folders {
    if (self.busy || folders.count == 0) return;
    self.busy = YES;
    [self.tableView reloadData];
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(
        QOS_CLASS_UTILITY, 0), ^{
        NSSet<NSString *> *used = LCNPUsedDataFolderNames();
        NSMutableArray<NSString *> *rootPaths = [NSMutableArray array];
        for (NSDictionary *root in LCNPDataFolderRoots()) {
            [rootPaths addObject:
                LCNPStandardPath(root[@"url"])];
        }
        unsigned long long freed = 0;
        NSInteger removed = 0;
        NSInteger skipped = 0;
        NSInteger failed = 0;
        NSFileManager *fileManager = [NSFileManager defaultManager];
        for (NSDictionary *folder in folders) {
            NSURL *url = folder[@"url"];
            NSString *name = folder[@"name"];
            NSString *path = LCNPStandardPath(url);
            BOOL inRoot = NO;
            for (NSString *rootPath in rootPaths) {
                if ([[path stringByDeletingLastPathComponent]
                        isEqualToString:rootPath]) {
                    inRoot = YES;
                    break;
                }
            }
            if (!inRoot || [used containsObject:name] ||
                LCNPPathIsSymlink(path)) {
                skipped += 1;
                continue;
            }
            if (![fileManager fileExistsAtPath:path]) continue;
            unsigned long long size = LCNPPathSize(url);
            NSError *error = nil;
            if ([fileManager removeItemAtURL:url error:&error]) {
                freed += size;
                removed += 1;
            } else {
                failed += 1;
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (strongSelf == nil) return;
            strongSelf.busy = NO;
            [strongSelf reloadUnused];
            NSMutableString *message = [NSMutableString
                stringWithFormat:@"已删除 %ld 个，释放 %@。",
                    (long)removed, LCNPByteCountText(freed)];
            if (skipped > 0) {
                [message appendFormat:
                    @"%ld 个复核时已在用或不安全，已跳过。",
                    (long)skipped];
            }
            if (failed > 0) {
                [message appendFormat:@"%ld 个没删掉，稍后再试。",
                    (long)failed];
            }
            LCNPShowAlert(strongSelf, @"清理完成", message);
        });
    });
}

- (void)confirmDeleteFolders:(NSArray<NSDictionary *> *)folders
                       title:(NSString *)title {
    unsigned long long total = 0;
    for (NSDictionary *folder in folders) {
        total += [folder[@"size"] unsignedLongLongValue];
    }
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:title
        message:[NSString stringWithFormat:
            @"将删除 %ld 个未用数据文件夹，共 %@，删除后不可恢复。"
            @"其中非空文件夹的数据也会一并删除。",
            (long)folders.count, LCNPByteCountText(total)]
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消"
        style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"删除"
        style:UIAlertActionStyleDestructive
        handler:^(UIAlertAction *action) {
            [weakSelf deleteFolders:folders];
        }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)tableView:(UITableView *)tableView
didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (self.loading || self.busy) return;
    if (indexPath.section == 0 &&
        indexPath.row < (NSInteger)self.unusedFolders.count) {
        [self confirmDeleteFolders:
            @[self.unusedFolders[indexPath.row]]
            title:@"删除未用数据文件夹"];
    } else if (indexPath.section == 2 &&
               self.unusedFolders.count > 0) {
        [self confirmDeleteFolders:self.unusedFolders
                             title:@"清理全部未用数据文件夹"];
    }
}

@end

#pragma mark - 原生设置项（集中在「原生设置」子页）

// 多任务、杂项、存储三区全部写 LC 同一 defaults
// （standard 或应用组，键名原样），行定义与读写口径不变，
// 由「原生设置」子页集中承载（动态颜色在主页外观布局区）。
@implementation LCNPSettingsViewController (LCNPMergedNativeSettings)

/// 后台统计可清大小，算完回主线程刷新存储行。
- (void)refreshCacheSize {
    self.cacheDetailText = @"计算中…";
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(
        QOS_CLASS_UTILITY, 0), ^{
        unsigned long long bytes =
            LCNPcacheTargetsSize(LCNPCollectCacheTargets());
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (strongSelf == nil) return;
            strongSelf.cacheDetailText = bytes > 0
                ? [NSString stringWithFormat:@"可清理约 %@",
                      LCNPByteCountText(bytes)]
                : @"暂无可清理的缓存";
            [strongSelf.tableView reloadData];
        });
    });
}

/// 二次确认后后台清理：逐项容错，单个失败不中断，
/// 结果如实报释放大小与失败数。
- (void)confirmClearCache {
    if (self.cacheBusy) return;
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"清除缓存"
        message:@"将清理插件与 LC 的缓存、临时文件、源图标与"
            @"目录缓存、无任务对应的下载残留，以及卸载后留下的"
            @"空文件与空目录。\n\n不会删除已安装应用与数据、"
            @"模块、设置与源列表、自定义图标与背景，也不会动"
            @"正在下载或待重试任务的已下进度，"
            @"近一小时内仍在用的临时文件也会保留。"
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消"
        style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"清除"
        style:UIAlertActionStyleDestructive
        handler:^(UIAlertAction *action) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (strongSelf == nil || strongSelf.cacheBusy) return;
            strongSelf.cacheBusy = YES;
            strongSelf.cacheDetailText = @"清理中…";
            [strongSelf.tableView reloadData];
            dispatch_async(dispatch_get_global_queue(
                QOS_CLASS_UTILITY, 0), ^{
                NSArray<NSURL *> *targets = LCNPCollectCacheTargets();
                // 深路径先删，父目录随后整棵带走不重复报错。
                NSArray<NSURL *> *ordered = [targets
                    sortedArrayUsingComparator:
                    ^NSComparisonResult(NSURL *a, NSURL *b) {
                        return [@(b.path.length)
                            compare:@(a.path.length)];
                    }];
                unsigned long long freed = 0;
                NSInteger removed = 0;
                NSInteger failed = 0;
                NSFileManager *fileManager =
                    [NSFileManager defaultManager];
                for (NSURL *target in ordered) {
                    @try {
                        if (![fileManager
                                fileExistsAtPath:target.path]) {
                            continue;
                        }
                        unsigned long long size =
                            LCNPPathSize(target);
                        NSError *error = nil;
                        if ([fileManager removeItemAtURL:target
                                                   error:&error]) {
                            freed += size;
                            removed += 1;
                        } else {
                            failed += 1;
                        }
                    } @catch (NSException *exception) {
                        failed += 1;
                    }
                }
                dispatch_async(dispatch_get_main_queue(), ^{
                    __strong typeof(weakSelf) innerSelf = weakSelf;
                    if (innerSelf == nil) return;
                    innerSelf.cacheBusy = NO;
                    [innerSelf refreshCacheSize];
                    NSString *message = failed > 0
                        ? [NSString stringWithFormat:
                            @"已释放 %@，清理 %ld 项，%ld 项没清掉"
                            @"（可能正在使用），稍后再试。",
                            LCNPByteCountText(freed),
                            (long)removed, (long)failed]
                        : [NSString stringWithFormat:
                            @"已释放 %@，清理 %ld 项。",
                            LCNPByteCountText(freed), (long)removed];
                    LCNPShowAlert(innerSelf, @"清除完成", message);
                });
            });
        }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (NSUserDefaults *)defaultsForStore:(NSString *)store {
    return [store isEqualToString:@"group"]
        ? [LCNPEnv pluginDefaults]
        : [NSUserDefaults standardUserDefaults];
}
- (BOOL)boolForRow:(NSDictionary *)row {
    id value = [[self defaultsForStore:row[@"store"]]
        objectForKey:row[@"key"]];
    return [value isKindOfClass:[NSNumber class]]
        ? [value boolValue] : [row[@"default"] boolValue];
}
- (void)setValue:(id)value forRow:(NSDictionary *)row {
    NSString *key = row[@"key"];
    // 多任务三键宿主读域各版本不一（standard/应用组都有读的），
    // 只写单域另一域旧值会让开关看起来没反应：多域同步写，
    // 并打用户已设标记，插件启动兜底不再把关闭写回开启。
    static NSSet<NSString *> *multitaskKeys = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        multitaskKeys = [NSSet setWithArray:@[
            @"LCLaunchInMultitaskMode",
            @"LCLaunchMultitaskMaximized", @"LCMultitaskMode"]];
    });
    if ([multitaskKeys containsObject:key]) {
        for (NSUserDefaults *defaults in
             @[[NSUserDefaults standardUserDefaults],
               [LCNPEnv pluginDefaults]]) {
            if (value != nil) [defaults setObject:value forKey:key];
            else [defaults removeObjectForKey:key];
            [defaults synchronize];
        }
        [LCNPEnv markMultitaskSettingUserSetForKey:key];
        [LCNPLog breadcrumb:[NSString stringWithFormat:
            @"高级设置 %@=%@（已标记用户设定，下次启动应用生效）",
            key, value]];
        return;
    }
    NSUserDefaults *defaults = [self defaultsForStore:row[@"store"]];
    if (value != nil) [defaults setObject:value forKey:key];
    else [defaults removeObjectForKey:key];
    [defaults synchronize];
    [LCNPLog breadcrumb:[NSString stringWithFormat:
        @"高级设置 %@=%@", key, value]];
}

- (NSDictionary *)toggleRow:(NSString *)title detail:(NSString *)detail
                        key:(NSString *)key store:(NSString *)store
                    default:(BOOL)defaultValue
                     symbol:(NSString *)symbol color:(UIColor *)color {
    return @{@"kind": @"toggle", @"title": title, @"detail": detail ?: @"",
             @"key": key, @"store": store, @"default": @(defaultValue),
             @"symbol": symbol, @"color": color};
}
- (NSArray<NSDictionary *> *)nativeSections {
    NSMutableArray<NSDictionary *> *sections = [NSMutableArray array];
    // 多任务（LCMultitaskSettingView 逐项，行名/顺序/条件显示
    // 照原生）：多任务模式（仅支持多场景的 iPad 显示）→
    // 默认以多任务模式启动 → 虚拟窗口时才显示其余行：
    // 默认最大化多任务窗口 → 单窗口模式（最大化开时）→
    // 自动结束画中画模式 → 跳过终止提示 →
    // 终止后自动重启应用（跳过终止提示开时）→ 底部窗口栏 →
    // 重定向URL到LiveContainer → 快捷栏宽度。
    // 键名与存域照原生（前两开关 standard、模式与其余 group），
    // 与原生设置同一套数据。用户在此改过的多任务三键打标记，
    // 插件启动兜底尊重选择不再写回；未改过仍默认虚拟窗口/
    // 默认多任务/默认最大化（桌面与切换卡的最佳形态）。
    NSMutableArray<NSDictionary *> *multitaskRows = [NSMutableArray array];
    NSInteger multitaskMode = [[self defaultsForStore:@"group"]
        integerForKey:@"LCMultitaskMode"];
    if ([UIApplication sharedApplication].supportsMultipleScenes) {
        [multitaskRows addObject:@{
            @"kind": @"choice", @"title": @"多任务模式",
            @"detail": multitaskMode == 1 ? @"原生窗口" : @"虚拟窗口",
            @"key": @"LCMultitaskMode", @"store": @"group",
            @"symbol": @"rectangle.3.group",
            @"color": [UIColor systemIndigoColor]}];
    }
    [multitaskRows addObject:[self
        toggleRow:@"默认以多任务模式启动" detail:@""
        key:@"LCLaunchInMultitaskMode" store:@"standard" default:NO
        symbol:@"rectangle.stack" color:[UIColor systemBlueColor]]];
    if (multitaskMode == 0) {
        NSDictionary *maximizedRow = [self
            toggleRow:@"默认最大化多任务窗口" detail:@""
            key:@"LCLaunchMultitaskMaximized" store:@"standard"
            default:NO symbol:@"arrow.up.left.and.arrow.down.right"
            color:[UIColor systemPurpleColor]];
        [multitaskRows addObject:maximizedRow];
        if ([self boolForRow:maximizedRow]) {
            [multitaskRows addObject:[self toggleRow:@"单窗口模式"
                detail:@"" key:@"LCMaxOneAppOnStage" store:@"group"
                default:NO symbol:@"rectangle.on.rectangle"
                color:[UIColor systemPurpleColor]]];
        }
        [multitaskRows addObject:[self toggleRow:@"自动结束画中画模式"
            detail:@"" key:@"LCAutoEndPiP" store:@"group" default:NO
            symbol:@"pip.exit" color:[UIColor systemPinkColor]]];
        NSDictionary *skipRow = [self toggleRow:@"跳过终止提示"
            detail:@"" key:@"LCSkipTerminatedScreen" store:@"group"
            default:NO symbol:@"exclamationmark.triangle"
            color:[UIColor systemOrangeColor]];
        [multitaskRows addObject:skipRow];
        if ([self boolForRow:skipRow]) {
            [multitaskRows addObject:[self
                toggleRow:@"终止后自动重启应用" detail:@""
                key:@"LCRestartTerminatedApp" store:@"group" default:NO
                symbol:@"arrow.clockwise"
                color:[UIColor systemGreenColor]]];
        }
        [multitaskRows addObject:[self toggleRow:@"底部窗口栏"
            detail:@"" key:@"LCMultitaskBottomWindowBar" store:@"group"
            default:NO symbol:@"dock.rectangle"
            color:[UIColor systemTealColor]]];
        [multitaskRows addObject:[self
            toggleRow:@"重定向URL到LiveContainer" detail:@""
            key:@"LCRedirectURLToHost" store:@"group" default:NO
            symbol:@"link" color:[UIColor systemIndigoColor]]];
        [multitaskRows addObject:@{
            @"kind": @"slider", @"title": @"快捷栏宽度",
            @"detail": @"",
            @"key": @"LCDockWidth", @"store": @"group", @"default": @80,
            @"min": @20, @"max": @120, @"symbol": @"sidebar.left",
            @"color": [UIColor systemGrayColor]}];
    }
    [sections addObject:@{
        @"title": @"多任务",
        @"footer": @"通过多任务模式可以同时打开多个 App。",
        @"rows": multitaskRows}];

    [sections addObject:@{
        @"title": @"杂项", @"footer": @"",
        @"rows": @[
            [self toggleRow:@"在App图标外加边框"
                detail:@"在 App 图标外加 LiveContainer 图标边框"
                key:@"LCFrameShortcutIcons" store:@"standard" default:NO
                symbol:@"app.badge" color:[UIColor systemBlueColor]],
            [self toggleRow:@"静默切换App"
                detail:@"切换 App 时不确认，未保存数据会丢失"
                key:@"LCSwitchAppWithoutAsking" store:@"standard"
                default:NO symbol:@"arrow.left.arrow.right"
                color:[UIColor systemOrangeColor]],
            [self toggleRow:@"总是在当前App打开链接"
                detail:@"打开链接时不询问，自动在当前 App 打开"
                key:@"LCOpenWebPageWithoutAsking" store:@"standard"
                default:NO symbol:@"safari" color:[UIColor systemTealColor]],
            [self toggleRow:@"严格隐藏模式"
                detail:@"仅作用于 LC 原生界面，插件桌面双击入口不受影响"
                key:@"LCStrictHiding" store:@"group" default:NO
                symbol:@"eye.slash.fill" color:[UIColor systemGrayColor]],
            [self toggleRow:@"不签名新App"
                detail:@"启用期间安装的 App 保持未签名状态"
                key:@"LCDontSignApp" store:@"group" default:NO
                symbol:@"signature" color:[UIColor systemRedColor]],
        ]}];
    [sections addObject:@{
        @"title": @"存储",
        @"footer": @"清除缓存与卸载残留的空文件，不动应用与数据。",
        @"rows": @[
            @{@"kind": @"action", @"action": @"clearCache",
              @"title": @"清除缓存", @"detail": @"",
              @"symbol": @"trash.fill",
              @"color": [UIColor systemOrangeColor]},
        ]}];
    return sections;
}

- (NSString *)detailForRow:(NSDictionary *)row {
    if ([row[@"kind"] isEqualToString:@"action"]) {
        return self.cacheDetailText ?: @"计算中…";
    }
    NSString *detail = row[@"detail"] ?: @"";
    if ([row[@"kind"] isEqualToString:@"slider"]) {
        double value = [[self defaultsForStore:row[@"store"]]
            objectForKey:row[@"key"]] != nil
            ? [[self defaultsForStore:row[@"store"]]
                doubleForKey:row[@"key"]]
            : [row[@"default"] doubleValue];
        return detail.length > 0
            ? [NSString stringWithFormat:@"%.0fpx · %@", value, detail]
            : [NSString stringWithFormat:@"%.0fpx", value];
    }
    return detail;
}

- (UITableViewCell *)lcnp_nativeCellForTableView:(UITableView *)tableView
                                   nativeSection:(NSInteger)nativeSection
                                             row:(NSInteger)rowIndex {
    UITableViewCell *cell = LCNPCell(tableView, @"LCNPNativeSettingsCell",
                                     UITableViewCellStyleSubtitle);
    cell.accessoryView = nil;
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    NSDictionary *row =
        [self nativeSections][nativeSection][@"rows"][rowIndex];
    LCNPConfigureNativeCell(cell,
        LCNPSymbolSquareImage(row[@"symbol"], row[@"color"]),
        row[@"title"], [self detailForRow:row]);
    if ([row[@"kind"] isEqualToString:@"toggle"]) {
        UISwitch *toggle = [[UISwitch alloc] init];
        toggle.tag = nativeSection * 100 + rowIndex;
        toggle.on = [self boolForRow:row];
        [toggle addTarget:self action:@selector(handleNativeToggle:)
            forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = toggle;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    } else if ([row[@"kind"] isEqualToString:@"slider"]) {
        UISlider *slider =
            [[UISlider alloc] initWithFrame:CGRectMake(0, 0, 140, 31)];
        slider.minimumValue = [row[@"min"] floatValue];
        slider.maximumValue = [row[@"max"] floatValue];
        slider.value = [[self defaultsForStore:row[@"store"]]
            objectForKey:row[@"key"]] != nil
            ? [[self defaultsForStore:row[@"store"]]
                floatForKey:row[@"key"]]
            : [row[@"default"] floatValue];
        slider.tag = nativeSection * 100 + rowIndex;
        [slider addTarget:self action:@selector(handleNativeSlider:)
            forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = slider;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    } else if ([row[@"kind"] isEqualToString:@"action"]) {
        if (self.cacheBusy) {
            UIActivityIndicatorView *spinner =
                [[UIActivityIndicatorView alloc]
                    initWithActivityIndicatorStyle:
                        UIActivityIndicatorViewStyleMedium];
            [spinner startAnimating];
            cell.accessoryView = spinner;
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
        }
    } else {
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    }
    return cell;
}

- (NSDictionary *)rowForTag:(NSInteger)tag {
    NSArray<NSDictionary *> *sections = [self nativeSections];
    NSInteger section = tag / 100;
    NSInteger rowIndex = tag % 100;
    if (section < 0 || section >= (NSInteger)sections.count) return nil;
    NSArray<NSDictionary *> *rows = sections[section][@"rows"];
    if (rowIndex < 0 || rowIndex >= (NSInteger)rows.count) return nil;
    return rows[rowIndex];
}

- (void)handleNativeToggle:(UISwitch *)sender {
    NSDictionary *row = [self rowForTag:sender.tag];
    if (row == nil) return;
    [self setValue:@(sender.isOn) forRow:row];
    // 条件行（终止后重启等）随开关显隐。
    [self.tableView reloadData];
}

- (void)handleNativeSlider:(UISlider *)sender {
    NSDictionary *row = [self rowForTag:sender.tag];
    if (row == nil) return;
    [self setValue:@(sender.value) forRow:row];
    if (!sender.tracking) [self.tableView reloadData];
}

@end

#pragma mark - App 更新页（原生 App Store 风）

/// 商店行名称核对：只认全等——去空白/大小写后全等，或
/// 再去掉标点符号后全等（清洗全等）。包含关系不作确证：
/// 「果多」包含「果」、「有个果」包含「果」都不是同一份，
/// 旧包含匹配会把同包名多份的图标/简介串成一份。
static NSString *LCNPStoreNormalizedName(NSString *name) {
    NSString *value = [[name ?: @""
        componentsSeparatedByCharactersInSet:
            [NSCharacterSet whitespaceAndNewlineCharacterSet]]
        componentsJoinedByString:@""];
    return value.lowercaseString;
}
static NSString *LCNPStoreCleanedName(NSString *name) {
    NSString *value = LCNPStoreNormalizedName(name);
    NSMutableCharacterSet *strip =
        [NSMutableCharacterSet punctuationCharacterSet];
    [strip formUnionWithCharacterSet:
        [NSCharacterSet symbolCharacterSet]];
    return [[value componentsSeparatedByCharactersInSet:strip]
        componentsJoinedByString:@""];
}
static BOOL LCNPStoreNamesMatch(NSString *a, NSString *b) {
    NSString *x = LCNPStoreNormalizedName(a);
    NSString *y = LCNPStoreNormalizedName(b);
    if (x.length == 0 || y.length == 0) return NO;
    if ([x isEqualToString:y]) return YES;
    NSString *cx = LCNPStoreCleanedName(a);
    NSString *cy = LCNPStoreCleanedName(b);
    return cx.length > 0 && [cx isEqualToString:cy];
}

static NSString *LCNPUpdateDateText(NSDate *date) {
    if (date == nil) return @"";
    NSCalendar *calendar = [NSCalendar currentCalendar];
    if ([calendar isDateInToday:date]) return @"今天";
    if ([calendar isDateInYesterday:date]) return @"昨天";
    NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
    formatter.locale = [NSLocale localeWithLocaleIdentifier:@"zh_CN"];
    NSInteger year = [calendar component:NSCalendarUnitYear fromDate:date];
    NSInteger nowYear = [calendar component:NSCalendarUnitYear
                                   fromDate:[NSDate date]];
    formatter.dateFormat = year == nowYear ? @"M月d日" : @"yyyy年M月d日";
    return [formatter stringFromDate:date] ?: @"";
}

static NSDate *LCNPParseSourceDate(NSString *value) {
    if (value.length == 0) return nil;
    static NSArray<NSDateFormatter *> *formatters = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSMutableArray *list = [NSMutableArray array];
        for (NSString *format in @[@"yyyy-MM-dd'T'HH:mm:ssZ",
                                   @"yyyy-MM-dd'T'HH:mm:ss",
                                   @"yyyy-MM-dd HH:mm:ss",
                                   @"yyyy-MM-dd", @"yyyy/MM/dd"]) {
            NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
            formatter.locale =
                [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
            formatter.dateFormat = format;
            [list addObject:formatter];
        }
        formatters = list;
    });
    for (NSDateFormatter *formatter in formatters) {
        NSDate *date = [formatter dateFromString:value];
        if (date != nil) return date;
    }
    return nil;
}

@interface LCNPAppUpdateCell : UITableViewCell
@property (nonatomic, strong) UIView *cardView;
@property (nonatomic, strong) UIImageView *iconView;
@property (nonatomic, strong) UILabel *nameLabel;
@property (nonatomic, strong) UILabel *dateLabel;
@property (nonatomic, strong) UIButton *actionButton;
/// 原生商店式进度圈：点「更新」后原地显示下载进度，不弹框。
@property (nonatomic, strong) UIView *progressView;
@property (nonatomic, strong) CAShapeLayer *progressTrackLayer;
@property (nonatomic, strong) CAShapeLayer *progressLayer;
@property (nonatomic, strong) UIImageView *progressSymbolView;
/// 百分比/排队小字放圈正下方居中对齐，不挡暂停图标。
@property (nonatomic, strong) UILabel *progressPercentLabel;
@property (nonatomic, copy) NSString *actionTitle;
@property (nonatomic, strong) NSDictionary *downloadState;
@property (nonatomic, strong) UILabel *descriptionLabel;
@property (nonatomic, strong) UIButton *moreButton;
@property (nonatomic, strong) UIView *separatorView;
@property (nonatomic, copy) void (^onAction)(void);
@property (nonatomic, copy) void (^onMore)(void);
@property (nonatomic, assign) BOOL expanded;
@property (nonatomic, assign) BOOL needsMore;
/// 0 单行整卡 1 首行 2 中间行 3 末行：一张白卡多行，只首末圆角。
@property (nonatomic, assign) NSInteger cardPosition;
- (void)configureWithIcon:(UIImage *)icon
                     name:(NSString *)name
                     date:(NSString *)date
              description:(NSString *)description
              actionTitle:(NSString *)actionTitle
            downloadState:(NSDictionary *)downloadState
                 expanded:(BOOL)expanded
           showsSeparator:(BOOL)showsSeparator
             cardPosition:(NSInteger)cardPosition;
- (void)setDownloadState:(NSDictionary *)downloadState;
+ (CGFloat)heightForName:(NSString *)name
             description:(NSString *)description
                expanded:(BOOL)expanded
                   width:(CGFloat)width;
@end

@implementation LCNPAppUpdateCell

- (instancetype)initWithStyle:(UITableViewCellStyle)style
              reuseIdentifier:(NSString *)reuseIdentifier {
    self = [super initWithStyle:style reuseIdentifier:reuseIdentifier];
    if (self == nil) return nil;
    self.backgroundColor = [UIColor clearColor];
    self.contentView.backgroundColor = [UIColor clearColor];
    self.selectionStyle = UITableViewCellSelectionStyleNone;

    _cardView = [[UIView alloc] init];
    _cardView.backgroundColor =
        [UIColor secondarySystemGroupedBackgroundColor];
    _cardView.layer.cornerCurve = kCACornerCurveContinuous;
    [self.contentView addSubview:_cardView];

    _iconView = [[UIImageView alloc] init];
    _iconView.contentMode = UIViewContentModeScaleAspectFill;
    _iconView.clipsToBounds = YES;
    _iconView.layer.cornerRadius = 14.0;
    _iconView.layer.cornerCurve = kCACornerCurveContinuous;
    [_cardView addSubview:_iconView];

    _nameLabel = [[UILabel alloc] init];
    _nameLabel.font = [UIFont systemFontOfSize:18.0
                                        weight:UIFontWeightSemibold];
    _nameLabel.numberOfLines = 2;
    [_cardView addSubview:_nameLabel];

    _dateLabel = [[UILabel alloc] init];
    _dateLabel.font = [UIFont systemFontOfSize:15.0];
    _dateLabel.textColor = [UIColor secondaryLabelColor];
    [_cardView addSubview:_dateLabel];

    _actionButton = [UIButton buttonWithType:UIButtonTypeSystem];
    _actionButton.titleLabel.font =
        [UIFont systemFontOfSize:15.0 weight:UIFontWeightBold];
    _actionButton.titleLabel.adjustsFontSizeToFitWidth = YES;
    _actionButton.titleLabel.minimumScaleFactor = 0.75;
    _actionButton.titleLabel.numberOfLines = 1;
    _actionButton.titleLabel.textAlignment = NSTextAlignmentCenter;
    [_actionButton setTitleColor:[UIColor systemBlueColor]
                        forState:UIControlStateNormal];
    _actionButton.backgroundColor = [UIColor tertiarySystemFillColor];
    _actionButton.layer.cornerRadius = 17.0;
    _actionButton.layer.cornerCurve = kCACornerCurveContinuous;
    [_actionButton addTarget:self
                      action:@selector(actionTapped)
            forControlEvents:UIControlEventTouchUpInside];
    [_cardView addSubview:_actionButton];

    _progressView = [[UIView alloc] init];
    _progressView.userInteractionEnabled = NO;
    _progressView.hidden = YES;
    _progressTrackLayer = [CAShapeLayer layer];
    _progressTrackLayer.fillColor = [UIColor clearColor].CGColor;
    _progressTrackLayer.strokeColor =
        [UIColor tertiarySystemFillColor].CGColor;
    _progressTrackLayer.lineWidth = 2.5;
    [_progressView.layer addSublayer:_progressTrackLayer];
    _progressLayer = [CAShapeLayer layer];
    _progressLayer.fillColor = [UIColor clearColor].CGColor;
    _progressLayer.strokeColor = [UIColor systemBlueColor].CGColor;
    _progressLayer.lineWidth = 2.5;
    _progressLayer.lineCap = kCALineCapRound;
    [_progressView.layer addSublayer:_progressLayer];
    _progressSymbolView = [[UIImageView alloc] init];
    _progressSymbolView.contentMode = UIViewContentModeScaleAspectFit;
    _progressSymbolView.tintColor = [UIColor systemBlueColor];
    [_progressView addSubview:_progressSymbolView];
    _progressPercentLabel = [[UILabel alloc] init];
    _progressPercentLabel.font = [UIFont systemFontOfSize:11.0
                                                  weight:UIFontWeightSemibold];
    _progressPercentLabel.textColor = [UIColor systemBlueColor];
    _progressPercentLabel.textAlignment = NSTextAlignmentCenter;
    _progressPercentLabel.adjustsFontSizeToFitWidth = YES;
    _progressPercentLabel.minimumScaleFactor = 0.8;
    _progressPercentLabel.hidden = YES;
    _progressPercentLabel.userInteractionEnabled = NO;
    [_cardView addSubview:_progressView];
    [_cardView addSubview:_progressPercentLabel];

    _descriptionLabel = [[UILabel alloc] init];
    _descriptionLabel.font = [UIFont systemFontOfSize:15.0];
    _descriptionLabel.textColor = [UIColor secondaryLabelColor];
    _descriptionLabel.numberOfLines = 0;
    [_cardView addSubview:_descriptionLabel];

    _moreButton = [UIButton buttonWithType:UIButtonTypeSystem];
    _moreButton.titleLabel.font = [UIFont systemFontOfSize:15.0];
    [_moreButton setTitleColor:[UIColor systemBlueColor]
                      forState:UIControlStateNormal];
    _moreButton.contentHorizontalAlignment =
        UIControlContentHorizontalAlignmentRight;
    [_moreButton addTarget:self
                    action:@selector(moreTapped)
          forControlEvents:UIControlEventTouchUpInside];
    [_cardView addSubview:_moreButton];

    _separatorView = [[UIView alloc] init];
    _separatorView.backgroundColor = [UIColor separatorColor];
    [_cardView addSubview:_separatorView];
    return self;
}

- (void)prepareForReuse {
    [super prepareForReuse];
    self.iconView.image = nil;
    self.nameLabel.text = nil;
    self.dateLabel.text = nil;
    self.descriptionLabel.text = nil;
    [self.actionButton setTitle:nil forState:UIControlStateNormal];
    self.actionTitle = nil;
    [self setDownloadState:nil];
    self.onAction = nil;
    self.onMore = nil;
}

- (void)actionTapped {
    if (self.onAction != nil) self.onAction();
}

- (void)moreTapped {
    if (self.onMore != nil) self.onMore();
}

- (void)configureWithIcon:(UIImage *)icon
                     name:(NSString *)name
                     date:(NSString *)date
              description:(NSString *)description
              actionTitle:(NSString *)actionTitle
            downloadState:(NSDictionary *)downloadState
                 expanded:(BOOL)expanded
           showsSeparator:(BOOL)showsSeparator
             cardPosition:(NSInteger)cardPosition {
    self.iconView.image = icon;
    self.nameLabel.text = name;
    self.dateLabel.text = date;
    self.descriptionLabel.text = description;
    self.actionTitle = actionTitle;
    [self setDownloadState:downloadState];
    self.expanded = expanded;
    self.separatorView.hidden = !showsSeparator;
    self.cardPosition = cardPosition;
    CGFloat descriptionWidth = MAX(120.0,
        CGRectGetWidth(self.bounds) - 64.0);
    CGRect rect = [description ?: @""
        boundingRectWithSize:CGSizeMake(descriptionWidth, 10000.0)
                     options:NSStringDrawingUsesLineFragmentOrigin
                  attributes:@{NSFontAttributeName:
                      [UIFont systemFontOfSize:15.0]}
                     context:nil];
    self.needsMore = ceil(CGRectGetHeight(rect)) > 42.0;
    self.moreButton.hidden = !self.needsMore;
    [self.moreButton setTitle:expanded ? @"收起" : @"更多"
                     forState:UIControlStateNormal];
    [self setNeedsLayout];
}

/// 原生商店式转圈：下载/准备/暂停/安装中显进度圈+百分比
/// （单行，安装中为估算进度），排队/限流圈+小字提示，
/// 不再两行文字按钮。失败原地变「重试」，不弹框。
/// 点圈仍走 onAction（下载中暂停、暂停续传、排队优先，
/// 与源内更新胶囊同一动作）；批量入队逻辑不在此层。
- (void)setDownloadState:(NSDictionary *)downloadState {
    // 必须写 ivar：self.downloadState 会再次调用本 setter 无限递归，
    // 商店一有行配置 cell 就栈溢出闪退。
    _downloadState = downloadState;
    id kindValue = downloadState[@"kind"];
    NSString *kind = [kindValue isKindOfClass:[NSString class]]
        ? kindValue : @"";
    BOOL active = [kind isEqualToString:@"preparing"] ||
        [kind isEqualToString:@"queued"] ||
        [kind isEqualToString:@"downloading"] ||
        [kind isEqualToString:@"paused"] ||
        [kind isEqualToString:@"installing"];
    BOOL failed = [kind isEqualToString:@"downloadFailed"] ||
        [kind isEqualToString:@"installFailed"];
    id progressValue = downloadState[@"progress"];
    double progress = [progressValue isKindOfClass:[NSNumber class]]
        ? MIN(1.0, MAX(0.0, [progressValue doubleValue])) : 0.0;
    NSString *message = [downloadState[@"message"]
        isKindOfClass:[NSString class]] ? downloadState[@"message"] : @"";
    NSString *dispatchState =
        [downloadState[@"dispatchState"] isKindOfClass:[NSString class]]
            ? downloadState[@"dispatchState"] : @"";
    // 主显示原生圈；文字只留百分比或排队/限流小字，单行。
    NSString *statusTitle = nil;
    NSString *accessibility = nil;
    if ([kind isEqualToString:@"downloading"] ||
        [kind isEqualToString:@"paused"] ||
        [kind isEqualToString:@"preparing"] ||
        [kind isEqualToString:@"installing"]) {
        // 下载/准备/安装中圈旁必带百分比：源内已给全程
        // 连续进度（下载 0–90%、安装 90–99%），原样显示，
        // 不再给安装段垫 25% 地板把进度打回去重走。
        double shown = progress;
        // 百分比放圈正下方居中，圈内只留暂停/播放图标可点。
        NSString *percentTitle = [NSString stringWithFormat:@"%ld%%",
            (long)lround(shown * 100.0)];
        if ([kind isEqualToString:@"installing"] &&
            [dispatchState isEqualToString:@"deferred"]) {
            percentTitle = @"等待安装";
        } else if ([kind isEqualToString:@"installing"] &&
            [dispatchState isEqualToString:@"pausedDispatch"]) {
            percentTitle = @"已暂停安装";
        }
        self.progressPercentLabel.text = percentTitle;
        self.progressPercentLabel.textColor = [UIColor systemBlueColor];
        self.progressPercentLabel.hidden = NO;
        statusTitle = nil;
        accessibility = [kind isEqualToString:@"paused"]
            ? [NSString stringWithFormat:@"已暂停 %@", percentTitle]
            : ([kind isEqualToString:@"installing"]
                ? ([dispatchState isEqualToString:@"deferred"] ||
                   [dispatchState isEqualToString:@"pausedDispatch"]
                      ? percentTitle
                      : [NSString stringWithFormat:@"安装中 %@",
                            percentTitle])
                : [NSString stringWithFormat:@"下载中 %@", percentTitle]);
    } else if ([kind isEqualToString:@"queued"]) {
        self.progressPercentLabel.hidden = NO;
        self.progressPercentLabel.textColor =
            [UIColor secondaryLabelColor];
        if ([message hasPrefix:@"服务器限流"]) {
            NSString *seconds = @"";
            NSCharacterSet *digits =
                [NSCharacterSet decimalDigitCharacterSet];
            NSScanner *scanner = [NSScanner scannerWithString:message];
            [scanner scanUpToCharactersFromSet:digits intoString:NULL];
            [scanner scanCharactersFromSet:digits intoString:&seconds];
            self.progressPercentLabel.text = seconds.length > 0
                ? [NSString stringWithFormat:@"限流%@秒", seconds]
                : @"限流";
            statusTitle = nil;
            accessibility = seconds.length > 0
                ? [NSString stringWithFormat:@"限流等待 %@秒", seconds]
                : @"限流等待";
        } else {
            self.progressPercentLabel.text = @"排队";
            statusTitle = nil;
            accessibility = @"排队中";
        }
    }
    self.progressView.hidden = !active;
    if (!active) self.progressPercentLabel.hidden = YES;
    self.actionButton.backgroundColor = active
        ? [UIColor clearColor] : [UIColor tertiarySystemFillColor];
    self.actionButton.titleLabel.font = active
        ? [UIFont systemFontOfSize:13.0 weight:UIFontWeightSemibold]
        : [UIFont systemFontOfSize:15.0 weight:UIFontWeightBold];
    self.actionButton.titleEdgeInsets =
        (active && statusTitle.length > 0)
            ? UIEdgeInsetsMake(0.0, 44.0, 0.0, 0.0) : UIEdgeInsetsZero;
    [self.actionButton setTitle:active ? statusTitle
                                    : (failed ? @"重试" : self.actionTitle)
                       forState:UIControlStateNormal];
    self.actionButton.accessibilityLabel = active
        ? accessibility
        : (failed ? @"重试" : self.actionTitle);
    [self.progressLayer removeAnimationForKey:@"lcnpSpin"];
    if (!active) {
        [self setNeedsLayout];
        return;
    }
    // 排队带已下进度时圈停在该进度，不归零转圈；
    // 一点没下才是不定转圈。
    BOOL indeterminate = progress <= 0.0 &&
        ([kind isEqualToString:@"queued"] ||
         [kind isEqualToString:@"preparing"] ||
         [kind isEqualToString:@"downloading"]);
    double shownProgress = progress;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.progressLayer.strokeEnd = indeterminate
        ? 0.25 : (CGFloat)shownProgress;
    [CATransaction commit];
    if (indeterminate) {
        CABasicAnimation *spin =
            [CABasicAnimation animationWithKeyPath:@"transform.rotation.z"];
        spin.fromValue = @0;
        spin.toValue = @(M_PI * 2.0);
        spin.duration = 0.9;
        spin.repeatCount = HUGE_VALF;
        [self.progressLayer addAnimation:spin forKey:@"lcnpSpin"];
    }
    NSString *symbol = nil;
    if ([kind isEqualToString:@"paused"] ||
        ([kind isEqualToString:@"installing"] &&
         ([dispatchState isEqualToString:@"deferred"] ||
          [dispatchState isEqualToString:@"pausedDispatch"]))) {
        // 待发送/已暂停派发点按催派发/恢复，圈内播放图标。
        symbol = @"play.fill";
    } else if ([kind isEqualToString:@"downloading"] ||
        [kind isEqualToString:@"preparing"] ||
        [kind isEqualToString:@"queued"] ||
        [kind isEqualToString:@"installing"]) {
        // 排队/准备/下载点按暂停；等待确认点按暂停等待。
        symbol = @"pause.fill";
    }
    UIImageSymbolConfiguration *configuration =
        [UIImageSymbolConfiguration configurationWithPointSize:14.0
                                                        weight:UIImageSymbolWeightBold];
    self.progressSymbolView.image = symbol.length > 0
        ? [UIImage systemImageNamed:symbol withConfiguration:configuration]
        : nil;
    [self setNeedsLayout];
}

+ (CGFloat)heightForName:(NSString *)name
             description:(NSString *)description
                expanded:(BOOL)expanded
                   width:(CGFloat)width {
    CGFloat cardWidth = MAX(200.0, width - 32.0);
    CGFloat textWidth = cardWidth - 16.0 - 60.0 - 12.0 - 88.0 - 8.0;
    CGRect nameRect = [name ?: @""
        boundingRectWithSize:CGSizeMake(MAX(80.0, textWidth), 48.0)
                     options:NSStringDrawingUsesLineFragmentOrigin
                  attributes:@{NSFontAttributeName:
                      [UIFont systemFontOfSize:18.0
                                        weight:UIFontWeightSemibold]}
                     context:nil];
    CGFloat headerHeight = MAX(60.0, ceil(CGRectGetHeight(nameRect)) + 22.0);
    CGFloat descriptionWidth = cardWidth - 32.0 - 52.0;
    CGRect descriptionRect = [description ?: @""
        boundingRectWithSize:CGSizeMake(MAX(120.0, descriptionWidth),
                                        expanded ? 10000.0 : 42.0)
                     options:NSStringDrawingUsesLineFragmentOrigin
                  attributes:@{NSFontAttributeName:
                      [UIFont systemFontOfSize:15.0]}
                     context:nil];
    CGFloat descriptionHeight =
        MIN(expanded ? 10000.0 : 42.0, ceil(CGRectGetHeight(descriptionRect)));
    return 16.0 + headerHeight + 10.0 + MAX(20.0, descriptionHeight) + 16.0;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect bounds = self.contentView.bounds;
    self.cardView.frame = CGRectMake(16.0, 0.0,
        MAX(0.0, CGRectGetWidth(bounds) - 32.0), CGRectGetHeight(bounds));
    // 一张白卡多行：只有首行上圆角、末行下圆角，中间行直角相连。
    self.cardView.layer.cornerRadius = LCNPStyleCorner(24.0);
    CACornerMask corners = 0;
    if (self.cardPosition == 0 || self.cardPosition == 1) {
        corners |= kCALayerMinXMinYCorner | kCALayerMaxXMinYCorner;
    }
    if (self.cardPosition == 0 || self.cardPosition == 3) {
        corners |= kCALayerMinXMaxYCorner | kCALayerMaxXMaxYCorner;
    }
    self.cardView.layer.maskedCorners = corners;
    self.cardView.clipsToBounds = YES;
    CGFloat cardWidth = CGRectGetWidth(self.cardView.bounds);
    self.iconView.frame = CGRectMake(16.0, 16.0, 60.0, 60.0);
    // 进度圈居中、暂停/播放图标在圈中央；百分比/排队小字
    // 放圈正下方居中对齐，不再横排圈外、不挡点按。
    // 按钮整块 88x64 置顶吃触摸，圈和文字不吃触摸。
    BOOL progressActive = !self.progressView.hidden;
    self.actionButton.frame = progressActive
        ? CGRectMake(cardWidth - 16.0 - 88.0, 12.0, 88.0, 64.0)
        : CGRectMake(cardWidth - 16.0 - 88.0, 24.0, 88.0, 44.0);
    CGFloat ringSize = 36.0;
    CGFloat ringX = CGRectGetMidX(self.actionButton.frame) - ringSize / 2.0;
    CGFloat ringY = 14.0;
    self.progressView.frame = CGRectMake(ringX, ringY, ringSize, ringSize);
    self.progressTrackLayer.frame = self.progressView.bounds;
    self.progressLayer.frame = self.progressView.bounds;
    UIBezierPath *ring = [UIBezierPath
        bezierPathWithArcCenter:CGPointMake(ringSize / 2.0, ringSize / 2.0)
                         radius:ringSize / 2.0 - 2.0
                     startAngle:-M_PI_2 endAngle:M_PI * 1.5 clockwise:YES];
    self.progressTrackLayer.path = ring.CGPath;
    self.progressLayer.path = ring.CGPath;
    // 暂停/播放图标恢复圈中央（12x12 居中）。
    self.progressSymbolView.frame = CGRectMake(
        (ringSize - 14.0) / 2.0, (ringSize - 14.0) / 2.0, 14.0, 14.0);
    // 百分比/排队小字：圈正下方，宽度与按钮区一致居中对齐圈心。
    self.progressPercentLabel.frame = CGRectMake(
        CGRectGetMinX(self.actionButton.frame),
        ringY + ringSize + 2.0, 88.0, 14.0);
    [self.cardView bringSubviewToFront:self.progressView];
    [self.cardView bringSubviewToFront:self.progressPercentLabel];
    [self.cardView bringSubviewToFront:self.actionButton];
    CGFloat nameX = 88.0;
    CGFloat nameWidth = MAX(80.0, cardWidth - nameX - 88.0 - 24.0);
    CGSize nameSize = [self.nameLabel sizeThatFits:
        CGSizeMake(nameWidth, 48.0)];
    CGFloat nameHeight = MIN(48.0, MAX(23.0, ceil(nameSize.height)));
    self.nameLabel.frame = CGRectMake(nameX, 16.0, nameWidth, nameHeight);
    self.dateLabel.frame =
        CGRectMake(nameX, 16.0 + nameHeight + 1.0, nameWidth, 20.0);
    CGFloat headerBottom = MAX(76.0, 16.0 + nameHeight + 22.0);
    CGFloat descriptionY = headerBottom + 10.0;
    CGFloat descriptionWidth = MAX(120.0,
        cardWidth - 32.0 - (self.needsMore ? 52.0 : 0.0));
    CGSize descriptionSize = [self.descriptionLabel sizeThatFits:
        CGSizeMake(descriptionWidth, self.expanded ? 10000.0 : 42.0)];
    CGFloat descriptionHeight = MIN(self.expanded ? 10000.0 : 42.0,
                                    MAX(20.0, ceil(descriptionSize.height)));
    self.descriptionLabel.frame = CGRectMake(16.0, descriptionY,
                                             descriptionWidth,
                                             descriptionHeight);
    self.moreButton.frame = CGRectMake(cardWidth - 16.0 - 48.0,
        descriptionY + descriptionHeight - 22.0, 48.0, 22.0);
    self.separatorView.frame = CGRectMake(16.0,
        CGRectGetHeight(bounds) - 0.5, cardWidth - 32.0, 0.5);
}

@end

/// 商店页行数据计算队列（串行）：对账/读已发布源信息/组行都在
/// 这里跑，主线程只赋值刷新；串行保证日期格式化器等共享件不并发。
static dispatch_queue_t LCNPAppUpdatesRefreshQueue(void) {
    static dispatch_queue_t queue = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        queue = dispatch_queue_create("LCNPAppUpdatesRefresh",
            dispatch_queue_attr_make_with_qos_class(
                DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
    });
    return queue;
}

/// 商店转交桥：直达共享源管理（同一 store），单行带
/// updateKey/文件夹精确找条目、全部更新一次批量入队。
/// 方法实现在 LCNPSourceBox.m 的 LCNPSourcesViewController，
/// 这里只声明，桥实例不加载界面、只转发给共享 store。
@interface LCNPSourcesViewController (LCNPStoreUpdateBridge)
- (void)performUpdateActionForBundleID:(NSString *)bundleID
                               version:(nullable NSString *)version
                             updateKey:(nullable NSString *)updateKey
                            folderName:(nullable NSString *)folderName
                            completion:(nullable void (^)(
                                NSDictionary *_Nullable state,
                                NSString *_Nullable errorMessage))completion;
- (nullable NSDictionary *)updateDownloadStateForBundleID:(NSString *)bundleID
                                                  version:(nullable NSString *)version
                                                updateKey:(nullable NSString *)updateKey
                                               folderName:(nullable NSString *)folderName;
- (void)enqueueAllVisibleUpdatesWithCompletion:
    (nullable void (^)(NSInteger queued,
                       NSString *_Nullable errorMessage))completion;
- (void)pauseAllVisibleUpdatesWithCompletion:(nullable void (^)(NSInteger paused, NSString *_Nullable errorMessage))completion;
- (NSDictionary *)visibleUpdateActivitySummary; // @{@"active":@n,@"paused":@n}
/// 长按取消：jobID 从桌面安装快照（desktopInstallStatesSnapshot）
/// 按文件夹+包名唯一匹配取得，状态字典本身不带 jobID；
/// 实现在 SourceBox，只取消未交安装的任务。
- (void)cancelUpdateJobID:(nullable NSString *)jobID;
/// 长按忽略/跳过：与源页同一可见候选快照定位条目（带
/// updateKey/文件夹精确找，认不到不动作），completion 回
/// nil 表示已生效、回文案表示没找到。实现在 SourceBox。
- (void)ignoreVisibleUpdateForBundleID:(NSString *)bundleID
                               version:(nullable NSString *)version
                             updateKey:(nullable NSString *)updateKey
                            folderName:(nullable NSString *)folderName
                            completion:(nullable void (^)(
                                NSString *_Nullable errorMessage))completion;
- (void)skipVisibleUpdateForBundleID:(NSString *)bundleID
                             version:(nullable NSString *)version
                           updateKey:(nullable NSString *)updateKey
                          folderName:(nullable NSString *)folderName
                          completion:(nullable void (^)(
                              NSString *_Nullable errorMessage))completion;
@end

@interface LCNPAppUpdatesViewController ()
    <UITableViewDataSource, UITableViewDelegate>
@property (nonatomic, strong) UITableView *tableView;
@property (nonatomic, strong) UIView *topBarView;
@property (nonatomic, strong) NSArray<NSDictionary *> *availableRows;
@property (nonatomic, strong) NSArray<NSDictionary *> *recentRows;
@property (nonatomic, strong) NSMutableSet<NSString *> *expandedKeys;
@property (nonatomic, assign) BOOL refreshing;
@property (nonatomic, assign) BOOL didRefreshOnce;
@property (nonatomic, copy) NSString *refreshStatusText;
/// 点更新后源内入队完成前先原地转圈（按真实包名记）。
@property (nonatomic, strong) NSMutableSet<NSString *> *pendingUpdateBundleIDs;
/// 入队失败原地变「重试」，不弹框。
@property (nonatomic, strong) NSMutableSet<NSString *> *failedUpdateBundleIDs;
/// 失败标记时效（rowKey -> until 时间戳）：时效内失败优先于
/// 旧的非活跃真实状态，不被它盖掉；真实任务一旦活跃
/// （排队/下载/暂停/安装）仍以任务为准。
@property (nonatomic, strong)
    NSMutableDictionary<NSString *, NSNumber *> *failedUpdateUntil;
/// pending 代次：15 秒超时兜底与迟到回调对账，旧回调
/// 不清新一轮 pending、不把已入队的行误标失败。
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *>
    *pendingUpdateTokens;
@property (nonatomic, assign) NSInteger pendingUpdateSequence;
/// 点暂停/续传的乐观状态（rowKey -> kind/progress/until）：
/// 点按立刻变播放/暂停图标，不等快照通知，4 秒过期或
/// 动作回调回来即清，行状态回归任务快照。
@property (nonatomic, strong)
    NSMutableDictionary<NSString *, NSDictionary *> *optimisticStates;
/// 全部更新/全部暂停批量动作进行中：按钮禁用防连点，
/// 15 秒兜底放行。标题由 visibleUpdateActivitySummary
/// 派生（active>0 显示「全部暂停」），点按乐观翻标题。
@property (nonatomic, assign) BOOL allUpdatesInFlight;
@property (nonatomic, assign) NSInteger allUpdatesSequence;
/// header「全部更新/全部暂停」按钮弱引用（tag 7101 兜底查）：
/// 定时器/状态通知只改它标题，不整表 reload。
@property (nonatomic, weak) UIButton *allUpdatesButton;
/// 乐观标题覆盖：0 无 1 显示「全部暂停」2 显示「全部更新」，
/// until 过期后回归 summary 派生，防连点且不长期脱节。
@property (nonatomic, assign) NSInteger allUpdatesOptimisticTitle;
@property (nonatomic, assign) NSTimeInterval allUpdatesOptimisticUntil;
/// 安装中估算百分比/排队限流秒数本地走字：源内进度通知
/// 只在下载时发，安装/排队阶段没通知，页面可见时 1 秒
/// 刷新一次可见行（只查任务快照，不整表重载）。
@property (nonatomic, strong) NSTimer *progressTickTimer;
/// 见过安装中的行 key：状态消失（装完/失败）时整页重组行，
/// 可用更新移出、最近更新出现；只刷进度圈永远不移行。
@property (nonatomic, strong) NSMutableSet<NSString *> *installingRowKeys;
/// 后台组行进行中标记与合并重跑的完成回调（只在主线程读写）。
@property (nonatomic, assign) BOOL refreshInFlight;
/// 商店行远程图标缓存：键带 updateKey/文件夹+iconURL，
/// 同包名多份（抖多/果多/红果）不按包名串图标。
@property (nonatomic, strong) NSMutableDictionary<NSString *, UIImage *>
    *rowIconCache;
@property (nonatomic, strong) NSMutableSet<NSString *> *rowIconLoading;
@property (nonatomic, strong) NSMutableArray *refreshRerunCompletions;
/// 下拉刷新控件（关自动检查更新时摘掉，重开装回）。
@property (nonatomic, strong) UIRefreshControl *pullRefreshControl;
- (void)lcnp_refreshPageWithCompletion:(void (^)(void))completion;
- (void)startUpdateRowsRefreshWithCompletions:(NSArray *)completions;
- (NSDictionary *)computeUpdateRowsForInstalledApps:
    (NSArray<LCNPAppModel *> *)installedApps;
- (void)startUpdateRow:(NSDictionary *)row;
- (UIImage *)iconForRow:(NSDictionary *)row app:(LCNPAppModel *)app;
/// 更新动作统一走 sourceUpdateBridge 直达 SourceBox；
/// 头文件 onPerformSourceUpdate 已废弃、永不调用，
/// 不要再接那条旧回调（口径只有 bundleID，会串行）。
- (LCNPSourcesViewController *)sourceUpdateBridge;
/// 非 locked 可用更新数：角标/顶栏/下拉文案统一口径。
- (NSInteger)availableUpdateCount;
- (NSInteger)lockedUpdateCount;
/// 只更新 header 全部更新/全部暂停按钮标题与可用态。
- (void)updateAllUpdatesButtonTitle;
- (NSString *)allUpdatesButtonTitle;
- (void)markFailedForRowKey:(NSString *)rowKey;
- (void)clearFailedForRowKey:(NSString *)rowKey;
- (void)openRecentRow:(NSDictionary *)row app:(LCNPAppModel *)app;
@end

@implementation LCNPAppUpdatesViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    [self lcnp_installEdgeSwipeBackWithTarget:self
                                       action:@selector(handleBack)];
    self.view.backgroundColor = [UIColor systemGroupedBackgroundColor];
    self.expandedKeys = [NSMutableSet set];
    self.pendingUpdateBundleIDs = [NSMutableSet set];
    self.failedUpdateBundleIDs = [NSMutableSet set];
    self.failedUpdateUntil = [NSMutableDictionary dictionary];
    self.pendingUpdateTokens = [NSMutableDictionary dictionary];
    self.optimisticStates = [NSMutableDictionary dictionary];
    self.installingRowKeys = [NSMutableSet set];
    self.availableRows = @[];
    self.recentRows = @[];
    self.rowIconCache = [NSMutableDictionary dictionary];
    self.rowIconLoading = [NSMutableSet set];

    self.topBarView = [[UIView alloc] initWithFrame:CGRectZero];
    self.topBarView.backgroundColor = [UIColor clearColor];
    [self.view addSubview:self.topBarView];

    UIButton *back = [self glassCircleButtonWithSymbol:@"chevron.backward"
                                                 label:@"返回"];
    [back addTarget:self action:@selector(handleBack)
   forControlEvents:UIControlEventTouchUpInside];
    back.tag = 1;
    [self.topBarView addSubview:back];
    UIButton *close = [self glassCircleButtonWithSymbol:@"xmark"
                                                  label:@"关闭"];
    [close addTarget:self action:@selector(handleBack)
    forControlEvents:UIControlEventTouchUpInside];
    close.tag = 2;
    [self.topBarView addSubview:close];

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectZero];
    title.text = @"App 更新";
    title.font = [UIFont systemFontOfSize:19.0 weight:UIFontWeightSemibold];
    title.textColor = [UIColor labelColor];
    title.textAlignment = NSTextAlignmentCenter;
    title.tag = 3;
    [self.topBarView addSubview:title];

    // 商店角标：可用更新数量，与更新页同一候选口径
    // （availableRows 只认源管理发布的更新候选）。
    UILabel *badge = [[UILabel alloc] initWithFrame:CGRectZero];
    badge.backgroundColor = [UIColor systemRedColor];
    badge.textColor = [UIColor whiteColor];
    badge.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightBold];
    badge.textAlignment = NSTextAlignmentCenter;
    badge.layer.cornerRadius = 9.0;
    badge.clipsToBounds = YES;
    badge.hidden = YES;
    badge.tag = 4;
    [self.topBarView addSubview:badge];

    self.tableView = [[UITableView alloc] initWithFrame:CGRectZero
                                                  style:UITableViewStylePlain];
    self.tableView.backgroundColor = [UIColor clearColor];
    self.tableView.separatorStyle = UITableViewCellSeparatorStyleNone;
    self.tableView.dataSource = self;
    self.tableView.delegate = self;
    self.tableView.alwaysBounceVertical = YES;
    [self.tableView registerClass:[LCNPAppUpdateCell class]
           forCellReuseIdentifier:@"LCNPAppUpdateCell"];
    UIRefreshControl *refresh = [[UIRefreshControl alloc] init];
    [refresh addTarget:self action:@selector(handlePullRefresh:)
      forControlEvents:UIControlEventValueChanged];
    self.pullRefreshControl = refresh;
    self.tableView.refreshControl =
        [LCNPSettingsViewController lcnp_autoCheckUpdateEnabled]
            ? refresh : nil;
    [self.view addSubview:self.tableView];

    [[NSNotificationCenter defaultCenter]
        addObserver:self selector:@selector(lcnp_refreshPage)
               name:@"LCNPSourceVersionsUpdated" object:nil];
    // 源内下载进度变化（节流通知）：只刷新可见行进度圈，不整表重载。
    [[NSNotificationCenter defaultCenter]
        addObserver:self selector:@selector(sourceBoxChanged)
               name:@"LCNPSourceBoxChanged" object:nil];
    [self lcnp_refreshPage];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // 关自动检查更新：下拉刷新隐藏、顶栏角标隐藏；重开恢复。
    BOOL autoCheck =
        [LCNPSettingsViewController lcnp_autoCheckUpdateEnabled];
    self.tableView.refreshControl = autoCheck
        ? self.pullRefreshControl : nil;
    if (!autoCheck) {
        UILabel *badge = (UILabel *)[self.topBarView viewWithTag:4];
        badge.hidden = YES;
    }
    [self.progressTickTimer invalidate];
    __weak typeof(self) weakSelf = self;
    self.progressTickTimer = [NSTimer
        scheduledTimerWithTimeInterval:1.0 repeats:YES
                                 block:^(NSTimer *timer) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf == nil || !strongSelf.isViewLoaded ||
            strongSelf.view.window == nil) return;
        // 每秒对账全部可见行（不只已 active 的）：pending/
        // optimistic/失败时效过期、暂停态、任务在源内被
        // 取消/完成都要回正；只查可见行快照，不整表 reload。
        // header 标题同步按 summary 派生，只改按钮本身。
        [strongSelf refreshVisibleProgressCells];
        [strongSelf updateAllUpdatesButtonTitle];
    }];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self.progressTickTimer invalidate];
    self.progressTickTimer = nil;
}

- (void)dealloc {
    [_progressTickTimer invalidate];
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (UIButton *)glassCircleButtonWithSymbol:(NSString *)symbol
                                    label:(NSString *)label {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    UIVisualEffectView *glass = LCNPStyleGlass(LCNPCreateLiquidGlassView(LCNPStyleCorner(22.0)));
    glass.frame = CGRectMake(0.0, 0.0, 44.0, 44.0);
    glass.userInteractionEnabled = NO;
    [button addSubview:glass];
    UIImageSymbolConfiguration *configuration =
        [UIImageSymbolConfiguration configurationWithPointSize:17.0
                                                        weight:UIImageSymbolWeightSemibold];
    [button setImage:[UIImage systemImageNamed:symbol
                             withConfiguration:configuration]
            forState:UIControlStateNormal];

    // 玻璃层是子视图会盖住按钮图标：图标置顶并用深色，浅底才看得见。
    button.tintColor = [UIColor colorWithWhite:0.15 alpha:1.0];
    if (button.imageView != nil) {
        [button bringSubviewToFront:button.imageView];
    }
    button.accessibilityLabel = label;
    return button;
}

- (void)viewWillLayoutSubviews {
    [super viewWillLayoutSubviews];
    CGRect bounds = self.view.bounds;
    CGFloat top = self.view.safeAreaInsets.top;
    CGFloat barHeight = top + 64.0;
    self.topBarView.frame = CGRectMake(0.0, 0.0,
                                       CGRectGetWidth(bounds), barHeight);
    UIButton *back = (UIButton *)[self.topBarView viewWithTag:1];
    UIButton *close = (UIButton *)[self.topBarView viewWithTag:2];
    UILabel *title = (UILabel *)[self.topBarView viewWithTag:3];
    back.frame = CGRectMake(16.0, top + 10.0, 44.0, 44.0);
    close.frame = CGRectMake(CGRectGetWidth(bounds) - 60.0,
                             top + 10.0, 44.0, 44.0);
    title.frame = CGRectMake(76.0, top + 10.0,
                             CGRectGetWidth(bounds) - 152.0, 44.0);
    UILabel *badge = (UILabel *)[self.topBarView viewWithTag:4];
    badge.frame = CGRectMake(CGRectGetWidth(bounds) / 2.0 + 42.0,
                             top + 12.0, 22.0, 18.0);
    self.tableView.frame = CGRectMake(0.0, barHeight,
                                      CGRectGetWidth(bounds),
                                      CGRectGetHeight(bounds) - barHeight);
}

- (void)handleBack {
    if (self.onBackToDesktop != nil) self.onBackToDesktop();
}

- (void)handlePullRefresh:(UIRefreshControl *)sender {
    if (self.refreshing) return;
    self.refreshing = YES;
    self.refreshStatusText = @"正在检查更新…";
    [self.tableView reloadData];
    if (self.onRefreshSources == nil) {
        self.refreshing = NO;
        [sender endRefreshing];
        [self lcnp_refreshPage];
        return;
    }
    __weak typeof(self) weakSelf = self;
    self.onRefreshSources(^(BOOL success, NSString *errorMessage) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf == nil) return;
        strongSelf.refreshing = NO;
        strongSelf.didRefreshOnce = YES;
        // 首批结果已回来：先收转圈，组行后台算完再刷新列表
        // 与状态文案，不让行组装拖住下拉指示器。
        [sender endRefreshing];
        [strongSelf lcnp_refreshPageWithCompletion:^{
            __strong typeof(weakSelf) doneSelf = weakSelf;
            if (doneSelf == nil) return;
            if (!success) {
                doneSelf.refreshStatusText = errorMessage.length > 0
                    ? [NSString stringWithFormat:@"刷新失败：%@",
                          errorMessage]
                    : @"刷新失败，检查网络后重试";
            } else if ([doneSelf availableUpdateCount] == 0) {
                // 统一口径：可用更新只数非 locked；只有锁定
                // 更新时不说「已是最新」，明说需解锁个数。
                NSInteger locked = [doneSelf lockedUpdateCount];
                NSString *base = locked > 0
                    ? [NSString stringWithFormat:
                          @"暂无可用更新（另有 %ld 个需解锁）",
                          (long)locked]
                    : @"已是最新";
                doneSelf.refreshStatusText = errorMessage.length > 0
                    ? [NSString stringWithFormat:@"%@（%@）",
                          base, errorMessage]
                    : base;
            } else {
                NSInteger count = [doneSelf availableUpdateCount];
                doneSelf.refreshStatusText = errorMessage.length > 0
                    ? [NSString stringWithFormat:@"有 %ld 个可用更新（%@）",
                        (long)count, errorMessage]
                    : [NSString stringWithFormat:@"有 %ld 个可用更新",
                        (long)count];
            }
            [doneSelf.tableView reloadData];
        }];
    });
}

- (LCNPAppModel *)installedAppForRecord:(NSDictionary *)record
                         installedApps:(NSArray<LCNPAppModel *> *)installedApps {
    NSString *bundleId = LCNPStringFromObject(record[@"bundleId"]);
    NSString *folderName = LCNPStringFromObject(record[@"folderName"]);
    NSString *toVersion = LCNPStringFromObject(record[@"toVersion"]);
    // 图标/打开目标只认准这一份：先文件夹名（唯一）；文件夹
    // 对不上时只在同包名仅一份、或同包名+目标版本仅一份时
    // 才认。绝不回落同包名第一份——抖多/果多/红果共用包名
    // 不同文件夹，回落就把图标串成抖多的（真机截图）。
    // record[@"key"] 旧口径只是 bundleId，同样不能作身份。
    NSString *recordNameEarly =
        LCNPStringFromObject(record[@"name"]) ?: @"";
    if (folderName.length > 0) {
        for (LCNPAppModel *app in installedApps) {
            if (app.isPluginPseudoApp ||
                ![app.folderName isEqualToString:folderName]) continue;
            // 文件夹会被宿主复用/替换：包名、名称对不上就不是
            // 记录那份，绝不拿它的图标顶（图标混乱主漏口）。
            if (bundleId.length > 0 && app.bundleId.length > 0 &&
                ![app.bundleId isEqualToString:bundleId]) continue;
            if (recordNameEarly.length > 0 &&
                !LCNPStoreNamesMatch(app.displayName, recordNameEarly)) {
                continue;
            }
            return app;
        }
    }
    if (bundleId.length == 0) return nil;
    NSMutableArray<LCNPAppModel *> *copies = [NSMutableArray array];
    NSMutableArray<LCNPAppModel *> *versionMatches = [NSMutableArray array];
    for (LCNPAppModel *app in installedApps) {
        if (app.isPluginPseudoApp ||
            ![app.bundleId isEqualToString:bundleId]) continue;
        [copies addObject:app];
        if (toVersion.length > 0 &&
            LCNPCompareVersions(app.versionString, toVersion) ==
                NSOrderedSame) {
            [versionMatches addObject:app];
        }
    }
    // 同包名多份再核名称：版本唯一但名称对不上的是另一份
    // （抖多/果多/红果共用包名），认了图标就串。
    NSString *recordName = LCNPStringFromObject(record[@"name"]) ?: @"";
    if (recordName.length > 0) {
        NSMutableArray<LCNPAppModel *> *nameMatches =
            [NSMutableArray array];
        for (LCNPAppModel *app in copies) {
            if (LCNPStoreNamesMatch(app.displayName, recordName)) {
                [nameMatches addObject:app];
            }
        }
        NSMutableArray<LCNPAppModel *> *both =
            [NSMutableArray array];
        for (LCNPAppModel *app in nameMatches) {
            if ([versionMatches containsObject:app]) [both addObject:app];
        }
        if (both.count == 1) return both.firstObject;
        if (nameMatches.count == 1 &&
            (versionMatches.count == 0 ||
             [versionMatches containsObject:nameMatches.firstObject])) {
            return nameMatches.firstObject;
        }
        // 名称一份都对不上：同包名剩下的就是别的软件，
        // 单份/版本唯一也不认，宁可占位不串图标。
        return nil;
    }
    // 记录没名称：同包名多份不靠版本猜哪份。
    if (copies.count == 1) return copies.firstObject;
    return nil;
}

- (void)lcnp_refreshPage {
    [self lcnp_refreshPageWithCompletion:nil];
}

/// 商店页刷新：页面先显示现有列表，对账/读已发布信息/组行挪
/// 后台串行队列，算完回主线程赋值刷新。正在算时新请求不叠加，
/// 合并成算完后再跑一轮（用最新已装列表），完成回调挂在后一轮
/// 上。只读源已发布的更新候选，不在这里重算候选。
- (void)lcnp_refreshPageWithCompletion:(void (^)(void))completion {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self lcnp_refreshPageWithCompletion:completion];
        });
        return;
    }
    if (!self.isViewLoaded) {
        if (completion != nil) completion();
        return;
    }
    if (self.refreshInFlight) {
        if (self.refreshRerunCompletions == nil) {
            self.refreshRerunCompletions = [NSMutableArray array];
        }
        if (completion != nil) {
            [self.refreshRerunCompletions addObject:[completion copy]];
        }
        return;
    }
    [self startUpdateRowsRefreshWithCompletions:
        completion != nil ? @[[completion copy]] : @[]];
}

- (void)startUpdateRowsRefreshWithCompletions:(NSArray *)completions {
    self.refreshInFlight = YES;
    // 已装列表在主线程拍快照，后台只读快照里的模型字段。
    NSArray<LCNPAppModel *> *installedApps =
        [self.installedApps copy] ?: @[];
    dispatch_async(LCNPAppUpdatesRefreshQueue(), ^{
        NSDictionary *result =
            [self computeUpdateRowsForInstalledApps:installedApps];
        dispatch_async(dispatch_get_main_queue(), ^{
            self.refreshInFlight = NO;
            if (result[@"available"] != nil) {
                self.availableRows = result[@"available"];
            }
            if (result[@"recent"] != nil) {
                self.recentRows = result[@"recent"];
            }
            if (self.isViewLoaded) {
                [self.tableView reloadData];
                UILabel *badge =
                    (UILabel *)[self.topBarView viewWithTag:4];
                NSInteger count = [self availableUpdateCount];
                badge.hidden = count <= 0 ||
                    ![LCNPSettingsViewController lcnp_autoCheckUpdateEnabled];
                badge.text = count > 99 ? @"99"
                    : [NSString stringWithFormat:@"%ld", (long)count];
                [self.topBarView bringSubviewToFront:badge];
            }
            for (void (^completion)(void) in completions) {
                completion();
            }
            NSArray *rerun = self.refreshRerunCompletions;
            self.refreshRerunCompletions = nil;
            if (rerun != nil) {
                if (self.refreshInFlight) {
                    // 回调里又触发了新一轮：合并请求挂到它后面再跑。
                    self.refreshRerunCompletions =
                        [NSMutableArray arrayWithArray:rerun];
                } else {
                    [self startUpdateRowsRefreshWithCompletions:rerun];
                }
            }
        });
    });
}

- (NSDictionary *)computeUpdateRowsForInstalledApps:
    (NSArray<LCNPAppModel *> *)installedApps {
    // 后台队列执行：对账、读已发布源信息、遍历已装组行都在这里，
    // 不碰界面；算到哪组算哪组，没算完的那组不回传，页面保留现有列表。
    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    @try {
        LCNPReconcileInstalledAppsForUpdates(installedApps);
        NSDictionary *infos = LCNPStoredSourceAppInfos();
        // 与更新页统一口径：只认源管理发布的更新候选（同包同源比对、
        // 已排除忽略/跳过），不再拿任意源的最高版本自己比一遍。
        // 同包名多份拷贝按候选指定的那份（folderName）判定，
        // 不只按最高版本那份算，低版本拷贝的更新不漏；
        // 同版本新 build 按版本+build 判定，不二次误滤。
        NSMutableDictionary<NSString *, NSMutableArray<LCNPAppModel *> *>
            *copiesByBundle = [NSMutableDictionary dictionary];
        NSMutableSet<NSString *> *seenFolders = [NSMutableSet set];
        for (LCNPAppModel *app in installedApps) {
            // 文件夹代表也是真实已装应用，不因 folderMemberNames
            // 排除，否则候选指定的那份在文件夹里就被商店漏掉；
            // 同一文件夹只收一份防代表/成员重复。
            if (app.isPluginPseudoApp || app.bundleId.length == 0) continue;
            NSString *folderKey = [NSString stringWithFormat:@"%@|%@",
                app.bundleId, app.folderName ?: @""];
            if ([seenFolders containsObject:folderKey]) continue;
            [seenFolders addObject:folderKey];
            if (copiesByBundle[app.bundleId] == nil) {
                copiesByBundle[app.bundleId] = [NSMutableArray array];
            }
            [copiesByBundle[app.bundleId] addObject:app];
        }
        // 候选按 updateKey（包名+文件夹）逐份取：同包名多份
        // 已装各有候选，旧口径按包名遍历 infos 只剩最后一份，
        // 更新页 5 个商店只出被覆盖后剩下的。旧发布数据没有
        // updateKey 时按包名键兜底一份。按发布 order 排序，
        // 与更新页行序一致。
        NSMutableArray<NSDictionary *> *candidateInfos =
            [NSMutableArray array];
        NSMutableSet<NSString *> *seenCandidates = [NSMutableSet set];
        for (NSString *infoKey in infos) {
            NSDictionary *info = infos[infoKey];
            if (![info isKindOfClass:[NSDictionary class]] ||
                ![info[@"isUpdateCandidate"] boolValue]) continue;
            NSString *updateKey =
                LCNPStringFromObject(info[@"updateKey"]) ?: @"";
            // 包名兼容键与 updateKey 键是同一份候选，只认
            // updateKey 键那份，防一行出两次。
            if (updateKey.length > 0 &&
                ![infoKey isEqualToString:updateKey]) continue;
            NSString *dedupeKey = updateKey.length > 0 ? updateKey
                : [NSString stringWithFormat:@"%@|%@",
                      LCNPStringFromObject(info[@"bundleId"]) ?: infoKey,
                      LCNPStringFromObject(info[@"folderName"]) ?: @""];
            if ([seenCandidates containsObject:dedupeKey]) continue;
            [seenCandidates addObject:dedupeKey];
            [candidateInfos addObject:info];
        }
        [candidateInfos sortUsingComparator:
            ^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            NSInteger orderA = [a[@"order"] integerValue];
            NSInteger orderB = [b[@"order"] integerValue];
            if (orderA != orderB) return orderA < orderB
                ? NSOrderedAscending : NSOrderedDescending;
            return [LCNPStringFromObject(a[@"name"]) ?: @""
                localizedCompare:LCNPStringFromObject(b[@"name"]) ?: @""];
        }];
        NSMutableArray *available = [NSMutableArray array];
        for (NSDictionary *info in candidateInfos) {
            NSString *bundleId =
                LCNPStringFromObject(info[@"bundleId"]) ?: @"";
            if (bundleId.length == 0) {
                // 旧发布数据没带 bundleId：updateKey 前段即包名。
                NSString *updateKey =
                    LCNPStringFromObject(info[@"updateKey"]) ?: @"";
                NSRange sep = [updateKey rangeOfString:@"|"];
                bundleId = sep.location != NSNotFound
                    ? [updateKey substringToIndex:sep.location] : updateKey;
            }
            if (bundleId.length == 0) continue;
            NSString *sourceVersion =
                LCNPStringFromObject(info[@"version"]);
            NSString *sourceBuild =
                LCNPStringFromObject(info[@"buildVersion"]) ?: @"";
            NSString *candidateFolder =
                LCNPStringFromObject(info[@"folderName"]) ?: @"";
            NSString *installedVersion =
                LCNPStringFromObject(info[@"installedVersion"]) ?: @"";
            LCNPAppModel *app = nil;
            for (LCNPAppModel *copy in copiesByBundle[bundleId]) {
                if (candidateFolder.length > 0 &&
                    [copy.folderName isEqualToString:candidateFolder]) {
                    app = copy;
                    break;
                }
            }
            NSArray<LCNPAppModel *> *copies =
                copiesByBundle[bundleId] ?: @[];
            // 候选已发布就出 行：已装拷贝一时扫不到（替换中
            // 文件夹变了）也不漏行，商店 available 与源
            // visibleUpdates 同一份候选、计数一致；图标走
            // 条目 iconURL，动作按 updateKey/文件夹精确转交。
            if (app == nil && copies.count == 1) {
                app = copies.firstObject;
            }
            if (app == nil && installedVersion.length > 0) {
                // 文件夹对不上时只认已装版本唯一命中的那份；
                // 多份同版本不猜，图标走条目自身 iconURL。
                LCNPAppModel *match = nil;
                NSInteger matches = 0;
                for (LCNPAppModel *copy in copies) {
                    if (LCNPCompareVersions(copy.versionString,
                                            installedVersion) ==
                        NSOrderedSame) {
                        match = copy;
                        matches++;
                    }
                }
                if (matches == 1) app = match;
            }
            // 绝不回落同包名第一份：暂停/继续后刷新组行，
            // 文件夹一时对不上就把红果/果多图标串成抖多。
            // app 为空时行照常显示，图标认条目 iconURL。
            // 不再二次比版本过滤：候选发布时已判定更新，商店
            // 重比会把 beta 后缀（有个果 0.2.3→0.2.3-beta，
            // 后缀判旧）等候选滤掉，与更新页分叉。版本/来源
            // 直接用候选发布值，与更新页同一份。
            NSComparisonResult byVersion = LCNPCompareVersions(
                sourceVersion,
                app != nil ? app.versionString : installedVersion);
            NSString *sourceName =
                LCNPStringFromObject(info[@"sourceName"]);
            NSDate *date = LCNPParseSourceDate(
                LCNPStringFromObject(info[@"date"]));
            NSString *notes =
                LCNPStringFromObject(info[@"description"]);
            if (notes.length == 0) {
                notes = LCNPStringFromObject(info[@"subtitle"]);
            }
            // 简介第一行固定显示版本号和来源，跟更新页对得上；
            // 同版本新 build 时带上 build，免得看着像没更新。
            NSString *versionLabel = sourceVersion ?: @"";
            if (byVersion == NSOrderedSame && sourceBuild.length > 0) {
                versionLabel = [NSString stringWithFormat:@"%@ (%@)",
                    versionLabel, sourceBuild];
            }
            NSString *headline = sourceName.length > 0
                ? [NSString stringWithFormat:@"版本 %@ · 来源 %@",
                      versionLabel, sourceName]
                : [NSString stringWithFormat:@"版本 %@", versionLabel];
            NSString *description = notes.length > 0
                ? [NSString stringWithFormat:@"%@\n%@", headline, notes]
                : headline;
            NSString *rowName =
                LCNPStringFromObject(info[@"name"]) ?: @"";
            [available addObject:@{
                @"app": app ?: [NSNull null],
                @"name": rowName.length > 0 ? rowName
                    : (app.displayName ?: @"应用"),
                @"iconURL":
                    LCNPStringFromObject(info[@"iconURL"]) ?: @"",
                @"date": date != nil ? LCNPUpdateDateText(date)
                    : (sourceName.length > 0 ? sourceName : headline),
                @"description": description,
                @"action": [info[@"locked"] boolValue]
                    ? @"需解锁" : @"更新",
                @"bundleID": bundleId ?: @"",
                @"version": sourceVersion ?: @"",
                @"updateKey":
                    LCNPStringFromObject(info[@"updateKey"]) ?: @"",
                @"folderName": candidateFolder.length > 0
                    ? candidateFolder : (app.folderName ?: @""),
                @"iconKey": [NSString stringWithFormat:@"%@|%@|%@",
                    LCNPStringFromObject(info[@"updateKey"]) ?: @"",
                    candidateFolder.length > 0 ? candidateFolder
                        : (app.folderName ?: @""),
                    LCNPStringFromObject(info[@"iconURL"]) ?: @""],
                @"info": info ?: @{},
                @"key": [NSString stringWithFormat:@"available-%@",
                    LCNPStringFromObject(info[@"updateKey"]).length > 0
                        ? LCNPStringFromObject(info[@"updateKey"])
                        : [NSString stringWithFormat:@"%@|%@",
                              bundleId ?: @"",
                              candidateFolder.length > 0
                                  ? candidateFolder
                                  : (app.folderName ?: @"")]],
            }];
        }
        result[@"available"] = available;

        NSMutableArray *recent = [NSMutableArray array];
        // 最近更新同一应用只留最新一条：身份=规范名，不带
        // 包名/文件夹/版本号。同一更新显式记录与对账记录
        // 文件夹不同时按文件夹身份会出两行一模一样的（果多
        // 2.0 同来源重复，真机截图）；同名多份拷贝行面也
        // 无法区分，合并成一行。不同名同包名（抖多/果多）
        // 规范名不同，各留一条不互相吞。没名称的旧记录
        // 退回包名+文件夹身份。
        // 记录不保证新在前（旧包重装记录更新），先按身份
        // 选日期最新一条，同日选版本更高一条，再组行。
        NSArray<NSDictionary *> *updateRecords = LCNPUpdateRecords();
        NSMutableDictionary<NSString *, NSDictionary *> *bestRecent =
            [NSMutableDictionary dictionary];
        for (NSDictionary *record in updateRecords) {
            NSString *identityName = LCNPStoreCleanedName(
                LCNPStringFromObject(record[@"name"]));
            NSString *identity = identityName.length > 0
                ? identityName
                : [NSString stringWithFormat:@"%@|%@",
                      LCNPStringFromObject(record[@"bundleId"]) ?: @"",
                      LCNPStringFromObject(record[@"folderName"]) ?: @""];
            NSDictionary *best = bestRecent[identity];
            if (best == nil) {
                bestRecent[identity] = record;
                continue;
            }
            NSDate *date = [record[@"date"] isKindOfClass:[NSDate class]]
                ? record[@"date"] : nil;
            NSDate *bestDate =
                [best[@"date"] isKindOfClass:[NSDate class]]
                    ? best[@"date"] : nil;
            NSComparisonResult dateOrder = [date ?: [NSDate distantPast]
                compare:bestDate ?: [NSDate distantPast]];
            if (dateOrder == NSOrderedDescending ||
                (dateOrder == NSOrderedSame &&
                 LCNPCompareVersions(
                     LCNPStringFromObject(record[@"toVersion"]),
                     LCNPStringFromObject(best[@"toVersion"])) ==
                     NSOrderedDescending)) {
                bestRecent[identity] = record;
            }
        }
        NSMutableSet<NSDictionary *> *chosenRecent =
            [NSMutableSet setWithArray:bestRecent.allValues];
        for (NSDictionary *record in updateRecords) {
            if (![chosenRecent containsObject:record]) continue;
            [chosenRecent removeObject:record];
            LCNPAppModel *app = [self installedAppForRecord:record installedApps:installedApps];
            NSString *recordBundleId =
                LCNPStringFromObject(record[@"bundleId"]) ?: @"";
            NSString *recordFolder =
                LCNPStringFromObject(record[@"folderName"]) ?: @"";
            if (app == nil) {
                // 同包名一份都不剩才是真删了；还有同包名多份
                // 只是认不准哪份时行保留，图标走条目 iconURL，
                // 不串第一份的图标。
                BOOL anyCopy = NO;
                for (LCNPAppModel *copy in installedApps) {
                    if (!copy.isPluginPseudoApp &&
                        [copy.bundleId isEqualToString:recordBundleId]) {
                        anyCopy = YES;
                        break;
                    }
                }
                if (!anyCopy) continue;
            }
            // 源信息按包名+文件夹认，包名键只在它记的正是
            // 这一份（或没记文件夹）时才用，防简介/图标串行。
            NSString *recordUpdateKey = [NSString stringWithFormat:
                @"%@|%@", recordBundleId, recordFolder];
            NSDictionary *info = infos[recordUpdateKey];
            NSString *recordName =
                LCNPStringFromObject(record[@"name"]) ?: @"";
            // 源信息必须核身份才用图标：名称对得上，或它记的
            // 文件夹正是记录文件夹。包名键/全目录最高版信息
            // 是同包名另一份时名称对不上，直接弃用不串图。
            if (info != nil &&
                !LCNPStoreNamesMatch(
                    LCNPStringFromObject(info[@"name"]), recordName) &&
                ![LCNPStringFromObject(info[@"folderName"])
                    isEqualToString:recordFolder]) {
                info = nil;
            }
            if (info == nil && recordBundleId.length > 0) {
                NSDictionary *byBundle = infos[recordBundleId];
                NSString *infoFolder =
                    LCNPStringFromObject(byBundle[@"folderName"]) ?: @"";
                if (LCNPStoreNamesMatch(
                        LCNPStringFromObject(byBundle[@"name"]),
                        recordName) &&
                    (infoFolder.length == 0 ||
                     [infoFolder isEqualToString:recordFolder])) {
                    info = byBundle;
                }
            }
            NSString *description =
                LCNPStringFromObject(record[@"description"]);
            if (description.length == 0 && info != nil &&
                LCNPCompareVersions(LCNPStringFromObject(info[@"version"]),
                    LCNPStringFromObject(record[@"toVersion"])) ==
                    NSOrderedSame) {
                description = LCNPStringFromObject(info[@"description"]);
            }
            NSString *toVersion =
                LCNPStringFromObject(record[@"toVersion"]) ?: @"";
            NSString *recentSource =
                LCNPStringFromObject(record[@"sourceName"]) ?: @"";
            if (recentSource.length == 0 && info != nil &&
                LCNPCompareVersions(LCNPStringFromObject(info[@"version"]),
                                    toVersion) == NSOrderedSame) {
                recentSource = LCNPStringFromObject(info[@"sourceName"]) ?: @"";
            }
            NSString *headline = recentSource.length > 0
                ? [NSString stringWithFormat:@"版本 %@ · 来源 %@",
                      toVersion, recentSource]
                : [NSString stringWithFormat:@"版本 %@", toVersion];
            description = description.length > 0
                ? [NSString stringWithFormat:@"%@\n%@", headline, description]
                : headline;
            NSDate *date = [record[@"date"] isKindOfClass:[NSDate class]]
                ? record[@"date"] : nil;
            [recent addObject:@{
                @"app": app ?: [NSNull null],
                @"name": LCNPStringFromObject(record[@"name"]).length > 0
                    ? LCNPStringFromObject(record[@"name"])
                    : (app.displayName ?: @"应用"),
                @"bundleID": recordBundleId,
                @"folderName": recordFolder,
                @"updateKey": recordUpdateKey,
                @"iconURL":
                    LCNPStringFromObject(info[@"iconURL"]) ?: @"",
                @"iconKey": [NSString stringWithFormat:@"%@|%@|%@|%@",
                    recordUpdateKey, recordFolder,
                    LCNPStringFromObject(record[@"name"]) ?: @"",
                    LCNPStringFromObject(info[@"iconURL"]) ?: @""],
                @"date": LCNPUpdateDateText(date),
                @"sortDate": date ?: [NSDate distantPast],
                @"sortVersion": toVersion,
                @"description": description,
                // app 认不准哪份时不留「打开」死按钮：显
                // 「已更新」，点按重新解析唯一拷贝，认不准
                // 弹提示说明，不无反应。
                @"action": app != nil ? @"打开" : @"已更新",
                @"info": info ?: @{},
                @"key": [NSString stringWithFormat:@"recent-%@-%@-%@-%lld",
                    recordUpdateKey,
                    LCNPStringFromObject(record[@"name"]) ?: @"",
                    LCNPStringFromObject(record[@"toVersion"]) ?: @"",
                    (long long)(date != nil
                        ? [date timeIntervalSince1970] : 0)],
            }];
        }
        // 最近更新行序：日期降序，同日版本降序，再按名称
        // 稳定排序；不按记录原始顺序（旧包重装记录会插队）。
        [recent sortUsingComparator:
            ^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            NSDate *dateA = [a[@"sortDate"] isKindOfClass:[NSDate class]]
                ? a[@"sortDate"] : [NSDate distantPast];
            NSDate *dateB = [b[@"sortDate"] isKindOfClass:[NSDate class]]
                ? b[@"sortDate"] : [NSDate distantPast];
            NSComparisonResult byDate = [dateB compare:dateA];
            if (byDate != NSOrderedSame) return byDate;
            NSComparisonResult byVersion = LCNPCompareVersions(
                LCNPStringFromObject(b[@"sortVersion"]),
                LCNPStringFromObject(a[@"sortVersion"]));
            if (byVersion != NSOrderedSame) return byVersion;
            return [LCNPStringFromObject(a[@"name"]) ?: @""
                localizedCompare:LCNPStringFromObject(b[@"name"]) ?: @""];
        }];
        result[@"recent"] = recent;
    } @catch (NSException *exception) {
        // 已算完的那组照常回传，没算完的保留页面现有列表。
    }
    return result;
}

- (NSArray<NSDictionary *> *)rowsForSection:(NSInteger)section {
    return section == 0 ? self.availableRows : self.recentRows;
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 2;
}

- (NSInteger)tableView:(UITableView *)tableView
 numberOfRowsInSection:(NSInteger)section {
    NSArray *rows = [self rowsForSection:section];
    return MAX(1, (NSInteger)rows.count);
}

- (UIView *)tableView:(UITableView *)tableView
viewForHeaderInSection:(NSInteger)section {
    UIView *header = [[UIView alloc] initWithFrame:
        CGRectMake(0.0, 0.0, CGRectGetWidth(tableView.bounds), 44.0)];
    UILabel *label = [[UILabel alloc] initWithFrame:
        CGRectMake(20.0, 8.0, CGRectGetWidth(tableView.bounds) - 40.0, 30.0)];
    label.font = [UIFont systemFontOfSize:20.0 weight:UIFontWeightSemibold];
    label.textColor = [UIColor secondaryLabelColor];
    if (section == 0) {
        label.text = self.refreshStatusText.length > 0
            ? [NSString stringWithFormat:@"可用更新 · %@",
                  self.refreshStatusText]
            : @"可用更新";
    } else {
        label.text = @"最近更新";
    }
    [header addSubview:label];
    if (section == 0) {
        // 「可用更新」右侧蓝色按钮在「全部更新/全部暂停」
        // 间切换：有活跃任务显「全部暂停」，否则「全部更新」
        // 一键入队（锁定跳过）。无可下载更新且无活跃任务
        // 时不显示；批量动作进行中禁用防连点。
        BOOL hasDownloadable = [self availableUpdateCount] > 0;
        NSString *title = [self allUpdatesButtonTitle];
        BOOL hasActive = [title isEqualToString:@"全部暂停"];
        // paused-only 也显示全部更新，点按续传暂停任务。
        NSDictionary *summary = nil;
        LCNPSourcesViewController *bridge = [self sourceUpdateBridge];
        if ([bridge respondsToSelector:
                @selector(visibleUpdateActivitySummary)]) {
            summary = [bridge visibleUpdateActivitySummary];
        }
        BOOL hasPaused = [summary[@"paused"] integerValue] > 0;
        if (hasDownloadable || hasActive || hasPaused) {
            CGFloat width = CGRectGetWidth(tableView.bounds);
            label.frame = CGRectMake(20.0, 8.0, width - 130.0, 30.0);
            UIButton *allButton = [UIButton
                buttonWithType:UIButtonTypeSystem];
            allButton.tag = 7101;
            allButton.frame = CGRectMake(width - 100.0, 4.0, 84.0, 36.0);
            allButton.autoresizingMask =
                UIViewAutoresizingFlexibleLeftMargin;
            [allButton setTitle:title
                       forState:UIControlStateNormal];
            [allButton setTitleColor:[UIColor systemBlueColor]
                            forState:UIControlStateNormal];
            [allButton setTitleColor:[UIColor tertiaryLabelColor]
                            forState:UIControlStateDisabled];
            allButton.titleLabel.font =
                [UIFont systemFontOfSize:17.0];
            allButton.contentHorizontalAlignment =
                UIControlContentHorizontalAlignmentRight;
            allButton.enabled = !self.allUpdatesInFlight;
            allButton.accessibilityLabel = title;
            [allButton addTarget:self
                          action:@selector(startAllUpdates)
                forControlEvents:UIControlEventTouchUpInside];
            [header addSubview:allButton];
            self.allUpdatesButton = allButton;
        } else {
            self.allUpdatesButton = nil;
        }
    }
    return header;
}

/// 非 locked 可用更新数：角标/顶栏状态/下拉文案/全部更新
/// 入口统一这一口径，locked 只算需解锁、不算可用更新。
- (NSInteger)availableUpdateCount {
    NSInteger count = 0;
    for (NSDictionary *row in self.availableRows) {
        if ([row[@"info"][@"locked"] boolValue]) continue;
        if ([row[@"action"] isEqualToString:@"需解锁"]) continue;
        count++;
    }
    return count;
}

- (NSInteger)lockedUpdateCount {
    NSInteger count = 0;
    for (NSDictionary *row in self.availableRows) {
        if ([row[@"info"][@"locked"] boolValue] ||
            [row[@"action"] isEqualToString:@"需解锁"]) {
            count++;
        }
    }
    return count;
}

/// header 按钮标题派生：乐观覆盖未过期先用乐观值（点按
/// 立刻翻标题防连点），否则 summary active>0 显
/// 「全部暂停」，其余显「全部更新」。
- (NSString *)allUpdatesButtonTitle {
    if (self.allUpdatesOptimisticTitle != 0 &&
        self.allUpdatesOptimisticUntil >
            [NSDate date].timeIntervalSince1970) {
        return self.allUpdatesOptimisticTitle == 1
            ? @"全部暂停" : @"全部更新";
    }
    self.allUpdatesOptimisticTitle = 0;
    NSDictionary *summary = nil;
    LCNPSourcesViewController *bridge = [self sourceUpdateBridge];
    if ([bridge respondsToSelector:
            @selector(visibleUpdateActivitySummary)]) {
        summary = [bridge visibleUpdateActivitySummary];
    }
    NSInteger active = [summary[@"active"] integerValue];
    return active > 0 ? @"全部暂停" : @"全部更新";
}

/// 只更新 header 按钮标题/可用态（弱引用优先，tag 兜底），
/// 定时器与状态通知走这里，不整表 reload、不重建 header。
- (void)updateAllUpdatesButtonTitle {
    if (!self.isViewLoaded) return;
    UIButton *button = self.allUpdatesButton;
    if (button == nil) {
        UIView *header = [self.tableView headerViewForSection:0];
        button = (UIButton *)[header viewWithTag:7101];
        if (![button isKindOfClass:[UIButton class]]) return;
        self.allUpdatesButton = button;
    }
    NSString *title = [self allUpdatesButtonTitle];
    if (![[button titleForState:UIControlStateNormal]
            isEqualToString:title]) {
        [button setTitle:title forState:UIControlStateNormal];
        button.accessibilityLabel = title;
    }
    button.enabled = !self.allUpdatesInFlight;
}

- (void)markFailedForRowKey:(NSString *)rowKey {
    if (rowKey.length == 0) return;
    [self.failedUpdateBundleIDs addObject:rowKey];
    self.failedUpdateUntil[rowKey] =
        @([NSDate date].timeIntervalSince1970 + 20.0);
}

- (void)clearFailedForRowKey:(NSString *)rowKey {
    if (rowKey.length == 0) return;
    [self.failedUpdateBundleIDs removeObject:rowKey];
    [self.failedUpdateUntil removeObjectForKey:rowKey];
}

/// 商店全部更新⇄全部暂停 toggle：标题由 summary 派生，
/// active>0 点按走 pauseAllVisibleUpdates，否则走原
/// enqueueAllVisibleUpdates 一次批量入队（跳锁定、已有
/// 任务去重），不逐行连点单行切换动作。点按先乐观翻
/// 标题并禁用按钮防连点；回调/15 秒兜底后只更新 header
/// 按钮与可见行，不整表 reload。乐观标题 6 秒过期后
/// 回归 summary 派生，定时器每秒对账。
- (void)startAllUpdates {
    if (self.allUpdatesInFlight) return;
    NSDictionary *summary = nil;
    LCNPSourcesViewController *bridge = [self sourceUpdateBridge];
    if ([bridge respondsToSelector:
            @selector(visibleUpdateActivitySummary)]) {
        summary = [bridge visibleUpdateActivitySummary];
    }
    BOOL pausing = [summary[@"active"] integerValue] > 0;
    // paused-only（只有暂停任务、无活跃）点全部更新要续传
    // 暂停任务：可用计数为 0（锁定行）时有 paused 也放行，
    // 与源更新页同一批量作用域。
    if (!pausing && [self availableUpdateCount] == 0 &&
        [summary[@"paused"] integerValue] == 0) {
        [self updateAllUpdatesButtonTitle];
        return;
    }
    self.allUpdatesInFlight = YES;
    NSInteger sequence = ++self.allUpdatesSequence;
    self.allUpdatesOptimisticTitle = pausing ? 2 : 1;
    self.allUpdatesOptimisticUntil =
        [NSDate date].timeIntervalSince1970 + 6.0;
    [self updateAllUpdatesButtonTitle];
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(15.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf == nil || !strongSelf.allUpdatesInFlight ||
            strongSelf.allUpdatesSequence != sequence) return;
        strongSelf.allUpdatesInFlight = NO;
        strongSelf.allUpdatesOptimisticTitle = 0;
        [strongSelf updateAllUpdatesButtonTitle];
        [strongSelf refreshVisibleProgressCells];
    });
    if (pausing) {
        if (![bridge respondsToSelector:
                @selector(pauseAllVisibleUpdatesWithCompletion:)]) {
            self.allUpdatesInFlight = NO;
            self.allUpdatesOptimisticTitle = 0;
            [self updateAllUpdatesButtonTitle];
            LCNPShowAlert(self, @"全部暂停失败",
                @"当前版本暂不支持全部暂停，可逐行点进度圈暂停。");
            return;
        }
        [bridge pauseAllVisibleUpdatesWithCompletion:
            ^(NSInteger paused, NSString *errorMessage) {
            dispatch_async(dispatch_get_main_queue(), ^{
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (strongSelf == nil) return;
                if (strongSelf.allUpdatesSequence == sequence) {
                    strongSelf.allUpdatesInFlight = NO;
                }
                if (errorMessage.length > 0) {
                    strongSelf.allUpdatesOptimisticTitle = 0;
                    [strongSelf updateAllUpdatesButtonTitle];
                    [strongSelf refreshVisibleProgressCells];
                    LCNPShowAlert(strongSelf, @"全部暂停失败",
                        errorMessage);
                    return;
                }
                // 暂停已生效：乐观标题再撑几秒等 summary
                // 对账，行状态刷成暂停态。
                strongSelf.allUpdatesOptimisticTitle = 2;
                strongSelf.allUpdatesOptimisticUntil =
                    [NSDate date].timeIntervalSince1970 + 4.0;
                [strongSelf updateAllUpdatesButtonTitle];
                [strongSelf refreshVisibleProgressCells];
            });
        }];
        return;
    }
    [bridge enqueueAllVisibleUpdatesWithCompletion:
            ^(NSInteger queued, NSString *errorMessage) {
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (strongSelf == nil) return;
            if (strongSelf.allUpdatesSequence == sequence) {
                strongSelf.allUpdatesInFlight = NO;
            }
            if (errorMessage.length > 0) {
                strongSelf.allUpdatesOptimisticTitle = 0;
                // 批量没跑起来：可下载行标失败可逐行重试，
                // 不留一排转圈。
                for (NSDictionary *row in strongSelf.availableRows) {
                    if (![row[@"action"] isEqualToString:@"更新"]) {
                        continue;
                    }
                    NSString *rowKey =
                        LCNPStringFromObject(row[@"key"]) ?:
                        LCNPStringFromObject(row[@"bundleID"]);
                    if (rowKey.length > 0 &&
                        ![strongSelf.pendingUpdateBundleIDs
                            containsObject:rowKey]) {
                        [strongSelf markFailedForRowKey:rowKey];
                    }
                }
            } else {
                // 已批量入队/已有任务去重：清掉旧失败标记，
                // 行状态按任务快照显排队中/进度；确有入队
                // 时乐观标题保持「全部暂停」等 summary 对账，
                // 一行都没入队则立刻回归派生标题。
                for (NSDictionary *row in strongSelf.availableRows) {
                    NSString *rowKey =
                        LCNPStringFromObject(row[@"key"]) ?:
                        LCNPStringFromObject(row[@"bundleID"]);
                    [strongSelf clearFailedForRowKey:rowKey];
                }
                if (queued > 0) {
                    strongSelf.allUpdatesOptimisticTitle = 1;
                    strongSelf.allUpdatesOptimisticUntil =
                        [NSDate date].timeIntervalSince1970 + 4.0;
                } else {
                    strongSelf.allUpdatesOptimisticTitle = 0;
                }
            }
            [strongSelf updateAllUpdatesButtonTitle];
            [strongSelf refreshVisibleProgressCells];
        });
    }];
}

- (LCNPSourcesViewController *)sourceUpdateBridge {
    static LCNPSourcesViewController *bridge = nil;
    if (bridge == nil) {
        // 不加载界面：桥方法只转发共享 store，不建四页 UI。
        bridge = [[LCNPSourcesViewController alloc] init];
    }
    return bridge;
}

- (CGFloat)tableView:(UITableView *)tableView
heightForHeaderInSection:(NSInteger)section {
    return 44.0;
}

- (CGFloat)tableView:(UITableView *)tableView
heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    NSArray *rows = [self rowsForSection:indexPath.section];
    if (rows.count == 0) return 64.0;
    NSDictionary *row = rows[indexPath.row];
    BOOL expanded = [self.expandedKeys containsObject:row[@"key"]];
    return [LCNPAppUpdateCell heightForName:row[@"name"]
                                description:row[@"description"]
                                   expanded:expanded
                                      width:CGRectGetWidth(tableView.bounds)];
}

- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    NSArray *rows = [self rowsForSection:indexPath.section];
    if (rows.count == 0) {
        UITableViewCell *cell = [[UITableViewCell alloc]
            initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
        cell.backgroundColor = [UIColor clearColor];
        cell.contentView.backgroundColor = [UIColor clearColor];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        // 空卡也留 16 边距，不贴边裁切。
        UIView *card = [[UIView alloc] initWithFrame:CGRectMake(16.0, 0.0,
            MAX(0.0, CGRectGetWidth(tableView.bounds) - 32.0), 64.0)];
        card.backgroundColor =
            [UIColor secondarySystemGroupedBackgroundColor];
        card.layer.cornerRadius = LCNPStyleCorner(24);
        card.layer.cornerCurve = kCACornerCurveContinuous;
        card.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        [cell.contentView addSubview:card];
        UILabel *emptyLabel = [[UILabel alloc] initWithFrame:
            CGRectMake(16.0, 0.0, CGRectGetWidth(card.bounds) - 32.0, 64.0)];
        emptyLabel.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        emptyLabel.text = indexPath.section == 0
            ? (self.refreshing ? @"正在检查更新…"
                : (self.didRefreshOnce ? @"已是最新" : @"暂无可用更新，下拉刷新检查"))
            : @"暂无最近更新记录";
        emptyLabel.textColor = [UIColor secondaryLabelColor];
        emptyLabel.font = [UIFont systemFontOfSize:16.0];
        [card addSubview:emptyLabel];
        return cell;
    }
    NSDictionary *row = rows[indexPath.row];
    LCNPAppModel *app = [row[@"app"] isKindOfClass:[LCNPAppModel class]]
        ? row[@"app"] : nil;
    LCNPAppUpdateCell *cell = [tableView
        dequeueReusableCellWithIdentifier:@"LCNPAppUpdateCell"
                             forIndexPath:indexPath];
    BOOL expanded = [self.expandedKeys containsObject:row[@"key"]];
    [cell configureWithIcon:[self iconForRow:row app:app]
                       name:row[@"name"]
                       date:row[@"date"]
                description:row[@"description"]
                actionTitle:row[@"action"]
              downloadState:[self downloadStateForRow:row
                                              section:indexPath.section]
                   expanded:expanded
             showsSeparator:indexPath.row < (NSInteger)rows.count - 1
             cardPosition:rows.count == 1 ? 0
                 : (indexPath.row == 0 ? 1
                 : (indexPath.row == (NSInteger)rows.count - 1 ? 3 : 2))];
    __weak typeof(self) weakSelf = self;
    __weak LCNPAppUpdateCell *weakCell = cell;
    NSString *key = row[@"key"];
    cell.onMore = ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        LCNPAppUpdateCell *strongCell = weakCell;
        if (strongSelf == nil || strongCell == nil) return;
        // 按 cell 当前位置定位，行重组后不作用于旧行。
        NSIndexPath *currentPath =
            [strongSelf.tableView indexPathForCell:strongCell];
        if (currentPath == nil) return;
        NSArray *currentRows =
            [strongSelf rowsForSection:currentPath.section];
        if (currentPath.row >= (NSInteger)currentRows.count) return;
        NSString *currentKey = currentRows[currentPath.row][@"key"];
        if (currentKey.length == 0) currentKey = key;
        if ([strongSelf.expandedKeys containsObject:currentKey]) {
            [strongSelf.expandedKeys removeObject:currentKey];
        } else {
            [strongSelf.expandedKeys addObject:currentKey];
        }
        [strongSelf.tableView reloadRowsAtIndexPaths:@[currentPath]
                                    withRowAnimation:UITableViewRowAnimationAutomatic];
    };
    // locked / 已更新行弱化按钮样式（灰字），但保持可点：
    // 点按弹提示说明，不做无反馈的死按钮。configure 里的
    // setDownloadState 已定标题/底色，这里只改字色。
    BOOL lockedRow = indexPath.section == 0 &&
        ([row[@"info"][@"locked"] boolValue] ||
         [row[@"action"] isEqualToString:@"需解锁"]);
    BOOL updatedRow = indexPath.section == 1 && app == nil;
    [cell.actionButton
        setTitleColor:(lockedRow || updatedRow)
            ? [UIColor secondaryLabelColor]
            : [UIColor systemBlueColor]
             forState:UIControlStateNormal];
    if (lockedRow) {
        cell.actionButton.accessibilityLabel =
            @"需解锁，去源解锁后可更新";
    }
    cell.onAction = ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        LCNPAppUpdateCell *strongCell = weakCell;
        if (strongSelf == nil || strongCell == nil) return;
        NSIndexPath *currentPath =
            [strongSelf.tableView indexPathForCell:strongCell];
        if (currentPath == nil) return;
        NSArray *currentRows =
            [strongSelf rowsForSection:currentPath.section];
        if (currentPath.row >= (NSInteger)currentRows.count) return;
        NSDictionary *currentRow = currentRows[currentPath.row];
        if (currentPath.section == 0) {
            [strongSelf startUpdateRow:currentRow];
        } else {
            LCNPAppModel *currentApp =
                [currentRow[@"app"]
                    isKindOfClass:[LCNPAppModel class]]
                    ? currentRow[@"app"] : nil;
            [strongSelf openRecentRow:currentRow app:currentApp];
        }
    };
    return cell;
}

/// 最近更新点按：认准的那份直接打开；app=nil 时按当前
/// 已装列表重新解析——文件夹精确命中、或同包名仅一份、
/// 或名称全等仅一份才打开，认不准弹提示，不留死按钮。
- (void)openRecentRow:(NSDictionary *)row app:(LCNPAppModel *)app {
    if (app != nil) {
        if (self.onOpenApp != nil) self.onOpenApp(app);
        return;
    }
    NSString *bundleID = LCNPStringFromObject(row[@"bundleID"]) ?: @"";
    NSString *folderName =
        LCNPStringFromObject(row[@"folderName"]) ?: @"";
    NSString *name = LCNPStringFromObject(row[@"name"]) ?: @"";
    NSMutableArray<LCNPAppModel *> *copies = [NSMutableArray array];
    LCNPAppModel *folderMatch = nil;
    NSMutableArray<LCNPAppModel *> *nameMatches = [NSMutableArray array];
    for (LCNPAppModel *copy in self.installedApps) {
        if (copy.isPluginPseudoApp ||
            ![copy.bundleId isEqualToString:bundleID]) {
            continue;
        }
        [copies addObject:copy];
        // 文件夹会被复用：名称对不上不认这一份，防打开错应用。
        if (folderName.length > 0 &&
            [copy.folderName isEqualToString:folderName] &&
            (name.length == 0 ||
             LCNPStoreNamesMatch(copy.displayName, name))) {
            folderMatch = copy;
        }
        if (LCNPStoreNamesMatch(copy.displayName, name)) {
            [nameMatches addObject:copy];
        }
    }
    LCNPAppModel *target = folderMatch;
    if (target == nil && nameMatches.count == 1) {
        target = nameMatches.firstObject;
    }
    if (target == nil && copies.count == 1) {
        target = copies.firstObject;
    }
    if (target != nil && self.onOpenApp != nil) {
        self.onOpenApp(target);
        return;
    }
    LCNPShowAlert(self, @"已更新",
        copies.count == 0
            ? @"该应用已不在已装列表中，无法打开。"
            : @"同包名有多份应用，无法确定打开哪一份，请从桌面打开对应应用。");
}

/// 商店长按行菜单：可用更新行都给「跳过此版本/忽略此
/// 应用」（走 SourceBox 桥，与源页同一可见候选定位与
/// 身份键记录，成功后整页重组行、该行移出可用更新）；
/// 有进行中任务时另给暂停/继续（走现有
/// performUpdateAction 语义）与取消更新，此时忽略/跳过
/// 禁用防任务与候选脱节（先取消再忽略/跳过）。状态字典
/// 不带 jobID，取消靠桌面安装快照按文件夹+包名唯一匹配
/// jobID 再走桥 cancelUpdateJobID；匹配不唯一时取消项
/// 禁用并说明，不硬造取消。安装中不给取消（已交宿主）。
- (UIContextMenuConfiguration *)tableView:(UITableView *)tableView
    contextMenuConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath
                                        point:(CGPoint)point {
    if (indexPath.section != 0) return nil;
    NSArray<NSDictionary *> *rows = [self rowsForSection:0];
    if (indexPath.row >= (NSInteger)rows.count) return nil;
    NSDictionary *row = rows[indexPath.row];
    NSDictionary *state = [self downloadStateForRow:row section:0];
    NSString *kind = LCNPStringFromObject(state[@"kind"]) ?: @"";
    NSString *dispatchState =
        LCNPStringFromObject(state[@"dispatchState"]) ?: @"";
    BOOL cancellable = [kind isEqualToString:@"queued"] ||
        [kind isEqualToString:@"preparing"] ||
        [kind isEqualToString:@"downloading"] ||
        [kind isEqualToString:@"paused"] ||
        ([kind isEqualToString:@"installing"] &&
         ([dispatchState isEqualToString:@"deferred"] ||
          [dispatchState isEqualToString:@"pausedDispatch"]));
    NSString *bundleID = LCNPStringFromObject(row[@"bundleID"]) ?: @"";
    // 没包名又没进行中任务：忽略/跳过无从定位，不出空菜单。
    if (!cancellable && bundleID.length == 0) return nil;
    NSString *folderName =
        LCNPStringFromObject(row[@"folderName"]) ?: @"";
    NSString *version = LCNPStringFromObject(row[@"version"]) ?: @"";
    NSString *updateKey =
        LCNPStringFromObject(row[@"updateKey"]) ?: @"";
    NSMutableArray<NSString *> *jobIDs = [NSMutableArray array];
    NSArray<NSDictionary *> *snapshot = cancellable
        ? ([LCNPSourcesViewController desktopInstallStatesSnapshot] ?: @[])
        : @[];
    for (NSDictionary *item in snapshot) {
        NSString *itemFolder =
            LCNPStringFromObject(item[@"folderName"]) ?: @"";
        NSString *itemBundle =
            LCNPStringFromObject(item[@"bundleId"]) ?: @"";
        NSString *itemSourceBundle =
            LCNPStringFromObject(item[@"sourceBundleId"]) ?: @"";
        BOOL bundleMatches = [itemBundle isEqualToString:bundleID] ||
            [itemSourceBundle isEqualToString:bundleID];
        if (!bundleMatches) continue;
        // 名称核对：同包名多份任务名称对不上不认领取消，
        // 文件夹精确对上时名称可不同（改名包）。
        NSString *itemName =
            LCNPStringFromObject(item[@"appName"]) ?: @"";
        NSString *rowName =
            LCNPStringFromObject(row[@"name"]) ?: @"";
        if (folderName.length == 0 && itemName.length > 0 &&
            rowName.length > 0 &&
            !LCNPStoreNamesMatch(itemName, rowName)) {
            continue;
        }
        if (folderName.length > 0) {
            if (![itemFolder isEqualToString:folderName]) continue;
        } else if (version.length > 0 &&
                   ![LCNPStringFromObject(item[@"version"])
                       isEqualToString:version]) {
            continue;
        }
        NSString *jobID = LCNPStringFromObject(item[@"jobID"]) ?: @"";
        if (jobID.length > 0) [jobIDs addObject:jobID];
    }
    NSString *jobID = jobIDs.count == 1 ? jobIDs.firstObject : nil;
    __weak typeof(self) weakSelf = self;
    return [UIContextMenuConfiguration
        configurationWithIdentifier:nil
                    previewProvider:nil
                     actionProvider:^UIMenu *(
                         NSArray<UIMenuElement *> *suggestedActions) {
        NSMutableArray<UIMenuElement *> *actions =
            [NSMutableArray array];
        if (cancellable) {
            BOOL paused = [kind isEqualToString:@"paused"] ||
                [dispatchState isEqualToString:@"pausedDispatch"] ||
                [dispatchState isEqualToString:@"deferred"];
            [actions addObject:[UIAction
                actionWithTitle:paused ? @"继续更新" : @"暂停更新"
                          image:[UIImage systemImageNamed:
                                     paused ? @"play.fill" : @"pause.fill"]
                     identifier:nil
                        handler:^(UIAction *action) {
                [weakSelf startUpdateRow:row];
            }]];
            UIAction *cancel = [UIAction
                actionWithTitle:@"取消更新"
                          image:[UIImage systemImageNamed:@"xmark.circle"]
                     identifier:nil
                        handler:^(UIAction *action) {
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (strongSelf == nil || jobID.length == 0) return;
                [[strongSelf sourceUpdateBridge] cancelUpdateJobID:jobID];
                NSString *rowKey = LCNPStringFromObject(row[@"key"]) ?:
                    bundleID;
                [strongSelf.pendingUpdateBundleIDs removeObject:rowKey];
                [strongSelf.pendingUpdateTokens removeObjectForKey:rowKey];
                [strongSelf.optimisticStates removeObjectForKey:rowKey];
                [strongSelf clearFailedForRowKey:rowKey];
                [strongSelf refreshVisibleProgressCells];
                [strongSelf updateAllUpdatesButtonTitle];
                for (NSNumber *delay in @[@0.4, @1.2]) {
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                        (int64_t)([delay doubleValue] * NSEC_PER_SEC)),
                        dispatch_get_main_queue(), ^{
                        __strong typeof(weakSelf) delayedSelf = weakSelf;
                        [delayedSelf refreshVisibleProgressCells];
                        [delayedSelf updateAllUpdatesButtonTitle];
                    });
                }
            }];
            cancel.attributes = UIMenuElementAttributesDestructive |
                (jobID.length > 0 ? 0 : UIMenuElementAttributesDisabled);
            if (jobID.length == 0) {
                cancel.subtitle = @"无法确定对应任务，请到源页取消";
            }
            [actions addObject:cancel];
        }
        // 跳过/忽略与源页同文案同图标；进行中禁用（见上方
        // 注释），空闲时带版本/updateKey/文件夹精确转交桥，
        // 同包名多份不串。成功整页重组行（候选发布通知到
        // 时还会再重组一轮），失败弹桥回的文案不假装生效。
        BOOL ignoreSkipEnabled = !cancellable && bundleID.length > 0;
        void (^finishIgnoreSkip)(NSString *, NSString *) =
            ^(NSString *title, NSString *errorMessage) {
            dispatch_async(dispatch_get_main_queue(), ^{
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (strongSelf == nil) return;
                if (errorMessage.length > 0) {
                    LCNPShowAlert(strongSelf, title, errorMessage);
                    return;
                }
                NSString *rowKey =
                    LCNPStringFromObject(row[@"key"]) ?: bundleID;
                [strongSelf.pendingUpdateBundleIDs removeObject:rowKey];
                [strongSelf.pendingUpdateTokens removeObjectForKey:rowKey];
                [strongSelf.optimisticStates removeObjectForKey:rowKey];
                [strongSelf clearFailedForRowKey:rowKey];
                // 立刻移行给反馈：派生重算发布前商店 infos 还是
                // 旧轮，此刻 lcnp_refreshPage 会把行又组回来，
                // 看着像点了没反应。先本地移行+更新角标，派生
                // 发布通知到时再整页重组确认。
                NSMutableArray *kept = [NSMutableArray array];
                for (NSDictionary *item in strongSelf.availableRows) {
                    if (![LCNPStringFromObject(item[@"key"])
                            isEqualToString:rowKey]) {
                        [kept addObject:item];
                    }
                }
                strongSelf.availableRows = [kept copy];
                [strongSelf.tableView reloadData];
                UILabel *badge = (UILabel *)[strongSelf.topBarView
                    viewWithTag:4];
                NSInteger count = [strongSelf availableUpdateCount];
                badge.hidden = count <= 0 ||
                    ![LCNPSettingsViewController lcnp_autoCheckUpdateEnabled];
                badge.text = count > 99 ? @"99"
                    : [NSString stringWithFormat:@"%ld", (long)count];
                [strongSelf updateAllUpdatesButtonTitle];
            });
        };
        UIAction *skip = [UIAction
            actionWithTitle:@"跳过此版本"
                      image:[UIImage systemImageNamed:@"forward.end"]
                 identifier:nil
                    handler:^(UIAction *action) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (strongSelf == nil) return;
            [[strongSelf sourceUpdateBridge]
                skipVisibleUpdateForBundleID:bundleID
                                     version:version.length > 0
                                                 ? version : nil
                                   updateKey:updateKey.length > 0
                                                 ? updateKey : nil
                                  folderName:folderName.length > 0
                                                 ? folderName : nil
                                  completion:^(NSString *errorMessage) {
                finishIgnoreSkip(@"无法跳过此版本", errorMessage);
            }];
        }];
        UIAction *ignore = [UIAction
            actionWithTitle:@"忽略此应用"
                      image:[UIImage systemImageNamed:@"eye.slash"]
                 identifier:nil
                    handler:^(UIAction *action) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (strongSelf == nil) return;
            [[strongSelf sourceUpdateBridge]
                ignoreVisibleUpdateForBundleID:bundleID
                                       version:version.length > 0
                                                   ? version : nil
                                     updateKey:updateKey.length > 0
                                                   ? updateKey : nil
                                    folderName:folderName.length > 0
                                                   ? folderName : nil
                                    completion:^(NSString *errorMessage) {
                finishIgnoreSkip(@"无法忽略此应用", errorMessage);
            }];
        }];
        if (!ignoreSkipEnabled) {
            skip.attributes = UIMenuElementAttributesDisabled;
            ignore.attributes = UIMenuElementAttributesDisabled;
            if (cancellable) {
                skip.subtitle = @"更新进行中，请先取消更新";
                ignore.subtitle = @"更新进行中，请先取消更新";
            }
        }
        [actions addObject:skip];
        [actions addObject:ignore];
        return [UIMenu menuWithTitle:@"" children:actions];
    }];
}

/// 商店行图标：app 精确命中（文件夹/版本/名称已核）时
/// 只用已装那份自己的图标，源图标绝不覆盖——源图可能是
/// 同包名另一份的，覆盖就串图。源 iconURL 只在 app=nil
/// 或已装只有占位图时异步加载，缓存键带
/// updateKey/文件夹，同包名多份不串。回来只刷对应行。
- (UIImage *)iconForRow:(NSDictionary *)row app:(LCNPAppModel *)app {
    UIImage *appIcon = nil;
    if (app != nil) {
        UIImage *icon = [app cachedIconImage] ?: [app iconImage];
        if (icon != nil && icon != [app placeholderIconImage]) {
            appIcon = icon;
        }
    }
    if (appIcon != nil) return appIcon;
    NSString *iconURL = LCNPStringFromObject(row[@"iconURL"]) ?: @"";
    NSString *iconKey = LCNPStringFromObject(row[@"iconKey"]) ?: @"";
    if (iconKey.length == 0) {
        iconKey = [NSString stringWithFormat:@"%@|%@|%@",
            LCNPStringFromObject(row[@"updateKey"]) ?: @"",
            LCNPStringFromObject(row[@"folderName"]) ?: @"", iconURL];
    }
    // 走到这里只有 app=nil 或已装占位图：源图缓存/异步
    // 加载，加载中先显占位不闪空白。
    UIImage *cached = self.rowIconCache[iconKey];
    if (cached != nil) return cached;
    NSURL *url = iconURL.length > 0 ? [NSURL URLWithString:iconURL] : nil;
    NSString *scheme = url.scheme.lowercaseString ?: @"";
    if (url != nil && ([scheme isEqualToString:@"https"] ||
                       [scheme isEqualToString:@"http"]) &&
        ![self.rowIconLoading containsObject:iconKey]) {
        [self.rowIconLoading addObject:iconKey];
        NSString *rowKey = LCNPStringFromObject(row[@"key"]) ?: @"";
        __weak typeof(self) weakSelf = self;
        NSURLSessionDataTask *task = [[NSURLSession sharedSession]
            dataTaskWithURL:url
          completionHandler:^(NSData *data, NSURLResponse *response,
                              NSError *error) {
            NSInteger status = [response isKindOfClass:
                [NSHTTPURLResponse class]]
                ? ((NSHTTPURLResponse *)response).statusCode : 0;
            UIImage *image = nil;
            if (error == nil && status >= 200 && status < 300 &&
                data.length > 0 && data.length <= 12 * 1024 * 1024) {
                image = [UIImage imageWithData:data];
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (strongSelf == nil) return;
                [strongSelf.rowIconLoading removeObject:iconKey];
                if (image == nil) return;
                if (strongSelf.rowIconCache.count > 200) {
                    [strongSelf.rowIconCache removeAllObjects];
                }
                strongSelf.rowIconCache[iconKey] = image;
                if (!strongSelf.isViewLoaded) return;
                // 回来核对行身份：只刷 iconKey 仍一致的行
                // （同图标多行全刷），行已换内容不刷防串图。
                NSMutableArray<NSIndexPath *> *paths =
                    [NSMutableArray array];
                for (NSInteger section = 0; section < 2; section++) {
                    NSArray<NSDictionary *> *rows =
                        [strongSelf rowsForSection:section];
                    for (NSInteger i = 0; i < (NSInteger)rows.count; i++) {
                        NSString *rowIconKey =
                            LCNPStringFromObject(rows[i][@"iconKey"]) ?: @"";
                        if ([rowIconKey isEqualToString:iconKey] ||
                            (rowIconKey.length == 0 &&
                             [LCNPStringFromObject(rows[i][@"key"])
                                 isEqualToString:rowKey])) {
                            [paths addObject:
                                [NSIndexPath indexPathForRow:i
                                                   inSection:section]];
                        }
                    }
                }
                if (paths.count > 0) {
                    [strongSelf.tableView reloadRowsAtIndexPaths:paths
                        withRowAnimation:UITableViewRowAnimationNone];
                }
            });
        }];
        [task resume];
    }
    if (app != nil) return [app placeholderIconImage];
    UIImageSymbolConfiguration *configuration =
        [UIImageSymbolConfiguration configurationWithPointSize:28.0
                                                        weight:UIImageSymbolWeightRegular];
    return [UIImage systemImageNamed:@"app.fill"
                   withConfiguration:configuration];
}

/// 该行当前下载状态：入队中先转圈，失败变重试，其余查源内同一任务。
- (NSDictionary *)downloadStateForRow:(NSDictionary *)row
                              section:(NSInteger)section {
    if (section != 0) return nil;
    NSString *bundleID = LCNPStringFromObject(row[@"bundleID"]);
    if (bundleID.length == 0) return nil;
    // 同包名多行（抖多/果多）转圈/失败按行记，不串行。
    NSString *rowKey = LCNPStringFromObject(row[@"key"]) ?: bundleID;
    NSDictionary *optimistic = self.optimisticStates[rowKey];
    if (optimistic != nil) {
        if ([optimistic[@"until"] doubleValue] >
            [NSDate date].timeIntervalSince1970) {
            return optimistic;
        }
        [self.optimisticStates removeObjectForKey:rowKey];
    }
    // 带 updateKey/文件夹精确查这一份的状态，同包名多行
    // 不串状态；桥不可用时退回旧转交查询。真实任务状态
    // 优先于 pending：入队回调没回时任务可能已在下载，
    // pending 盖住会只剩转圈、百分比不显示。
    NSDictionary *state = [[self sourceUpdateBridge]
        updateDownloadStateForBundleID:bundleID
                               version:LCNPStringFromObject(row[@"version"])
                             updateKey:LCNPStringFromObject(row[@"updateKey"])
                            folderName:LCNPStringFromObject(row[@"folderName"])];
    NSString *stateKind = LCNPStringFromObject(state[@"kind"]) ?: @"";
    BOOL stateActive = [stateKind isEqualToString:@"preparing"] ||
        [stateKind isEqualToString:@"queued"] ||
        [stateKind isEqualToString:@"downloading"] ||
        [stateKind isEqualToString:@"paused"] ||
        [stateKind isEqualToString:@"installing"];
    if (stateActive) {
        // 真实任务已活跃：失败标记作废，任务状态为准。
        [self clearFailedForRowKey:rowKey];
        return state;
    }
    if ([self.pendingUpdateBundleIDs containsObject:rowKey]) {
        return @{@"kind": @"preparing", @"progress": @0};
    }
    if ([self.failedUpdateBundleIDs containsObject:rowKey]) {
        // 失败时效内优先于旧的非活跃真实状态，不被它盖掉
        // 变回「更新」看着像没失败；时效过后若真实状态
        // 仍在，清标记回归真实状态，无真实状态保留「重试」。
        double until = [self.failedUpdateUntil[rowKey] doubleValue];
        if (until > [NSDate date].timeIntervalSince1970 ||
            state == nil) {
            return @{@"kind": @"downloadFailed"};
        }
        [self clearFailedForRowKey:rowKey];
    }
    if (state != nil) return state;
    if (LCNPStringFromObject(row[@"updateKey"]).length > 0 ||
        LCNPStringFromObject(row[@"folderName"]).length > 0) {
        return nil;
    }
    if (self.onQuerySourceUpdateState == nil) return nil;
    return self.onQuerySourceUpdateState(
        bundleID, LCNPStringFromObject(row[@"version"]));
}

- (void)refreshVisibleProgressCells {
    if (!self.isViewLoaded) return;
    for (UITableViewCell *cell in self.tableView.visibleCells) {
        if (![cell isKindOfClass:[LCNPAppUpdateCell class]]) continue;
        NSIndexPath *indexPath = [self.tableView indexPathForCell:cell];
        if (indexPath == nil) continue;
        NSArray<NSDictionary *> *rows = [self rowsForSection:indexPath.section];
        if (indexPath.row >= (NSInteger)rows.count) continue;
        [(LCNPAppUpdateCell *)cell
            setDownloadState:[self downloadStateForRow:rows[indexPath.row]
                                              section:indexPath.section]];
    }
}

- (void)sourceBoxChanged {
    // 进度变化只刷可见行；安装中行状态消失说明装完/失败，
    // 整页重组行让它移出可用更新、进最近更新。
    BOOL finishedInstalling = NO;
    for (NSDictionary *row in self.availableRows) {
        NSString *rowKey = LCNPStringFromObject(row[@"key"]) ?:
            LCNPStringFromObject(row[@"bundleID"]) ?: @"";
        NSDictionary *state = [self downloadStateForRow:row section:0];
        NSString *kind = LCNPStringFromObject(state[@"kind"]) ?: @"";
        if ([kind isEqualToString:@"installing"]) {
            [self.installingRowKeys addObject:rowKey];
        } else if ([self.installingRowKeys containsObject:rowKey] &&
                   ![kind isEqualToString:@"downloading"] &&
                   ![kind isEqualToString:@"preparing"] &&
                   ![kind isEqualToString:@"queued"] &&
                   ![kind isEqualToString:@"paused"]) {
            [self.installingRowKeys removeObject:rowKey];
            finishedInstalling = YES;
        }
    }
    [self refreshVisibleProgressCells];
    [self updateAllUpdatesButtonTitle];
    if (finishedInstalling) [self lcnp_refreshPage];
}

/// 点「更新」就是源「更新」页同一条目：转交源内同一下载安装
/// 流程（分段下载、断点续传、下载后交 LC 安装），不另拼 LC 链接、
/// 不弹确认框；按钮原地变进度圈，点圈暂停、暂停后点圈续传，
/// 失败原地变「重试」。
- (void)startUpdateRow:(NSDictionary *)row {
    NSString *bundleID = LCNPStringFromObject(row[@"bundleID"]);
    if (bundleID.length == 0) return;
    NSString *rowKey = LCNPStringFromObject(row[@"key"]) ?: bundleID;
    // 已有任务（下载/准备/排队/暂停）点按是暂停/续传切换，
    // 不能走入队 pending：pending 会把行盖成准备转圈、且
    // pending 期间再点直接 return，看着就是点暂停没反应。
    // 清掉残留 pending，乐观状态立刻刷新，动作直达源内。
    NSDictionary *current = [self downloadStateForRow:row section:0];
    NSString *currentKind = LCNPStringFromObject(current[@"kind"]) ?: @"";
    BOOL toggling = [currentKind isEqualToString:@"downloading"] ||
        [currentKind isEqualToString:@"preparing"] ||
        [currentKind isEqualToString:@"queued"] ||
        [currentKind isEqualToString:@"installing"] ||
        [currentKind isEqualToString:@"paused"];
    if (toggling) {
        [self.pendingUpdateBundleIDs removeObject:rowKey];
        [self.pendingUpdateTokens removeObjectForKey:rowKey];
        [self clearFailedForRowKey:rowKey];
        NSString *dispatchState =
            LCNPStringFromObject(current[@"dispatchState"]) ?: @"";
        // 待发送/已暂停派发点按是催派发/恢复，乐观状态保持
        // 等待安装的 90%，不误显暂停；等待确认点按才是暂停等待。
        BOOL urgingDispatch =
            [currentKind isEqualToString:@"installing"] &&
            ([dispatchState isEqualToString:@"deferred"] ||
             [dispatchState isEqualToString:@"pausedDispatch"]);
        BOOL pausing = ![currentKind isEqualToString:@"paused"] &&
            !urgingDispatch;
        double progress = [current[@"progress"] doubleValue];
        self.optimisticStates[rowKey] = @{
            @"kind": urgingDispatch ? @"installing"
                : (pausing ? @"paused" : @"downloading"),
            @"dispatchState": urgingDispatch ? @"deferred"
                : dispatchState,
            @"progress": @(urgingDispatch ? 0.90 : progress),
            @"until": @([NSDate date].timeIntervalSince1970 + 4.0),
        };
        [self refreshVisibleProgressCells];
        __weak typeof(self) weakToggle = self;
        [[self sourceUpdateBridge]
            performUpdateActionForBundleID:bundleID
                                   version:LCNPStringFromObject(row[@"version"])
                                 updateKey:LCNPStringFromObject(row[@"updateKey"])
                                folderName:LCNPStringFromObject(row[@"folderName"])
                                completion:^(NSDictionary *state,
                                             NSString *errorMessage) {
            dispatch_async(dispatch_get_main_queue(), ^{
                __strong typeof(weakToggle) strongSelf = weakToggle;
                if (strongSelf == nil) return;
                [strongSelf.optimisticStates removeObjectForKey:rowKey];
                if (errorMessage.length > 0 &&
                    ![errorMessage isEqualToString:@"已是最新"]) {
                    [strongSelf markFailedForRowKey:rowKey];
                }
                [strongSelf refreshVisibleProgressCells];
            });
        }];
        // 快照通知可能晚到：0.4/1.2 秒再对账刷新一次，
        // 乐观状态过期后行状态与任务快照一致。
        for (NSNumber *delay in @[@0.4, @1.2]) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                (int64_t)([delay doubleValue] * NSEC_PER_SEC)),
                dispatch_get_main_queue(), ^{
                __strong typeof(weakToggle) strongSelf = weakToggle;
                [strongSelf refreshVisibleProgressCells];
            });
        }
        return;
    }
    // locked 行不走入队：源未解锁下载不了，点按弹提示
    // 说明去源解锁，界面有反馈，不做死按钮。已有
    // 任务的暂停/续传上面已处理，不受此门影响。
    if ([row[@"info"][@"locked"] boolValue] ||
        [row[@"action"] isEqualToString:@"需解锁"]) {
        NSString *sourceName =
            LCNPStringFromObject(row[@"info"][@"sourceName"]) ?: @"";
        LCNPShowAlert(self, @"需解锁",
            sourceName.length > 0
                ? [NSString stringWithFormat:
                      @"该更新来自锁定源「%@」，请先到「源页」中解锁该源，再回来更新。",
                      sourceName]
                : @"该更新来自锁定源，请先到「源页」中解锁该源，再回来更新。");
        return;
    }
    if ([self.pendingUpdateBundleIDs containsObject:rowKey]) return;
    [self clearFailedForRowKey:rowKey];
    [self.pendingUpdateBundleIDs addObject:rowKey];
    NSInteger token = ++self.pendingUpdateSequence;
    self.pendingUpdateTokens[rowKey] = @(token);
    [self refreshVisibleProgressCells];
    __weak typeof(self) weakSelf = self;
    // pending 15 秒超时兜底：入队回调迟迟不回（目录加载/
    // 重建卡住等）清掉转圈标失败可重试，不永久转圈。
    // 迟到回调成功仍会清失败标记，行状态按任务快照走。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(15.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf == nil) return;
        if (![strongSelf.pendingUpdateBundleIDs containsObject:rowKey] ||
            [strongSelf.pendingUpdateTokens[rowKey] integerValue] != token) {
            return;
        }
        [strongSelf.pendingUpdateBundleIDs removeObject:rowKey];
        [strongSelf.pendingUpdateTokens removeObjectForKey:rowKey];
        // 已有任务状态（排队/下载）就不标失败，照常显示；
        // 查不到任务才标失败变「重试」。
        if ([strongSelf downloadStateForRow:row section:0] == nil) {
            [strongSelf markFailedForRowKey:rowKey];
        }
        [strongSelf refreshVisibleProgressCells];
    });
    void (^completion)(NSDictionary *, NSString *) =
        ^(NSDictionary *state, NSString *errorMessage) {
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (strongSelf == nil) return;
            BOOL isCurrent =
                [strongSelf.pendingUpdateTokens[rowKey] integerValue] ==
                    token;
            if (!isCurrent &&
                [strongSelf.pendingUpdateBundleIDs containsObject:rowKey]) {
                // 已超时重试的新一轮在 pending：旧回调不插手。
                return;
            }
            [strongSelf.pendingUpdateBundleIDs removeObject:rowKey];
            if (isCurrent) {
                [strongSelf.pendingUpdateTokens removeObjectForKey:rowKey];
            }
            if (errorMessage.length > 0) {
                if ([errorMessage isEqualToString:@"已是最新"]) {
                    [strongSelf clearFailedForRowKey:rowKey];
                    [strongSelf lcnp_refreshPage];
                    return;
                }
                [strongSelf markFailedForRowKey:rowKey];
            } else {
                [strongSelf clearFailedForRowKey:rowKey];
            }
            [strongSelf refreshVisibleProgressCells];
        });
    };
    // 带 updateKey/文件夹精确转交这一份，单行暂停/续传/
    // 排队优先动作不变，只是不再回落同包名第一条。
    [[self sourceUpdateBridge]
        performUpdateActionForBundleID:bundleID
                               version:LCNPStringFromObject(row[@"version"])
                             updateKey:LCNPStringFromObject(row[@"updateKey"])
                            folderName:LCNPStringFromObject(row[@"folderName"])
                            completion:completion];
}

@end

#pragma mark - 模块页

/// 模块签名状态：优先调 LC 本体的 checkCodeSignature（照 LC 原生「已签名」
/// 徽标口径），符号不在时退回查 Mach-O 是否带 LC_CODE_SIGNATURE。
static BOOL LCNPModuleFileSigned(NSString *path) {
    if (path.length == 0) return NO;
    @try {
        typedef bool (*LCNPCheckSignatureFn)(const char *);
        static LCNPCheckSignatureFn checkFn = NULL;
        static dispatch_once_t onceToken;
        dispatch_once(&onceToken, ^{
            checkFn = (LCNPCheckSignatureFn)dlsym(RTLD_DEFAULT,
                                                  "checkCodeSignature");
        });
        if (checkFn != NULL) {
            return checkFn(path.fileSystemRepresentation);
        }
        NSData *data = [NSData dataWithContentsOfFile:path
                                              options:NSDataReadingMappedIfSafe
                                                error:NULL];
        if (data.length < 32) return NO;
        const uint8_t *bytes = data.bytes;
        uint32_t magic = 0;
        memcpy(&magic, bytes, 4);
        // 只处理常见的 64 位 Mach-O（arm64 dylib）；fat 取第一个切片。
        NSUInteger offset = 0;
        if (magic == 0xCAFEBABE || magic == 0xBEBAFECA) {
            if (data.length < 48) return NO;
            uint32_t sliceOffset = 0;
            memcpy(&sliceOffset, bytes + 8 + 8, 4);
            offset = NSSwapBigIntToHost(sliceOffset);
            if (offset + 32 > data.length) return NO;
            memcpy(&magic, bytes + offset, 4);
        }
        if (magic != 0xFEEDFACF && magic != 0xCFFAEDFE) return NO;
        uint32_t commandCount = 0;
        memcpy(&commandCount, bytes + offset + 16, 4);
        if (magic == 0xCFFAEDFE) commandCount = NSSwapInt(commandCount);
        NSUInteger cursor = offset + 32;
        for (uint32_t i = 0; i < commandCount && cursor + 8 <= data.length; i++) {
            uint32_t type = 0, size = 0;
            memcpy(&type, bytes + cursor, 4);
            memcpy(&size, bytes + cursor + 4, 4);
            if (magic == 0xCFFAEDFE) {
                type = NSSwapInt(type);
                size = NSSwapInt(size);
            }
            if (type == 0x1D) return YES; // LC_CODE_SIGNATURE
            if (size < 8) break;
            cursor += size;
        }
    } @catch (NSException *exception) {
        return NO;
    }
    return NO;
}

static BOOL LCNPModuleSignedUncached(NSString *path, BOOL isFolder) {
    if (!isFolder) return LCNPModuleFileSigned(path);
    // 文件夹：里面模块全签了才算已签名；framework 查主二进制。
    @try {
        NSFileManager *fileManager = [NSFileManager defaultManager];
        NSArray<NSString *> *entries =
            [fileManager contentsOfDirectoryAtPath:path error:NULL];
        BOOL found = NO;
        for (NSString *name in entries) {
            NSString *base = [name hasSuffix:@".disabled"]
                ? [name substringToIndex:name.length - @".disabled".length]
                : name;
            NSString *entryPath = [path stringByAppendingPathComponent:name];
            if ([base hasSuffix:@".dylib"]) {
                found = YES;
                if (!LCNPModuleFileSigned(entryPath)) return NO;
            } else if ([base hasSuffix:@".framework"]) {
                found = YES;
                NSString *binary = [base stringByDeletingPathExtension];
                NSString *binaryPath =
                    [entryPath stringByAppendingPathComponent:binary];
                if (!LCNPModuleFileSigned(binaryPath)) return NO;
            }
        }
        return found;
    } @catch (NSException *exception) {
        return NO;
    }
}

/// 签名状态缓存（路径+mtime+大小）：reloadModules 在主线程
/// 逐个验签，模块没变时不重复调宿主验签/读文件。
static BOOL LCNPModuleSigned(NSString *path, BOOL isFolder) {
    static NSMutableDictionary<NSString *, NSNumber *> *cache = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ cache = [NSMutableDictionary dictionary]; });
    NSString *key = nil;
    @try {
        NSDictionary *attrs = [[NSFileManager defaultManager]
            attributesOfItemAtPath:path error:NULL];
        NSDate *modified = attrs[NSFileModificationDate];
        NSNumber *size = attrs[NSFileSize];
        if (path.length > 0 && modified != nil) {
            key = [NSString stringWithFormat:@"%@|%d|%.3f|%@",
                   path, isFolder ? 1 : 0,
                   modified.timeIntervalSince1970, size ?: @0];
        }
    } @catch (NSException *exception) {}
    if (key != nil) {
        @synchronized (cache) {
            NSNumber *cached = cache[key];
            if (cached != nil) return cached.boolValue;
        }
    }
    BOOL signedValue = LCNPModuleSignedUncached(path, isFolder);
    if (key != nil) {
        @synchronized (cache) {
            if (cache.count >= 256) [cache removeAllObjects];
            cache[key] = @(signedValue);
        }
    }
    return signedValue;
}

/// 左上 SideStore 图标照 LC 原版：用内置 SideStore 的真图标
/// （BuiltInSideStoreAppInfo.iconIsDarkIcon：Frameworks/SideStoreApp.framework
/// 的应用图标，缓存 Documents/SideStore/Library/Caches/
/// BuiltInSideStoreIconCache/LCAppIcon{Light,Dark}.png），不是双箭头符号。
static UIImage *LCNPSideStoreIconImage(void) {
    static UIImage *cached = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        @try {
            BOOL dark = NO;
            dark = UITraitCollection.currentTraitCollection
                       .userInterfaceStyle == UIUserInterfaceStyleDark;

            NSURL *documents = [NSFileManager.defaultManager
                URLsForDirectory:NSDocumentDirectory
                       inDomains:NSUserDomainMask].firstObject;
            NSString *cacheDir = [documents.path
                stringByAppendingPathComponent:
                    @"SideStore/Library/Caches/BuiltInSideStoreIconCache"];
            for (NSString *name in @[dark ? @"LCAppIconDark.png"
                                          : @"LCAppIconLight.png",
                                     @"LCAppIconLight.png",
                                     @"LCAppIconDark.png"]) {
                UIImage *image = [UIImage imageWithContentsOfFile:
                    [cacheDir stringByAppendingPathComponent:name]];
                if (image != nil) { cached = image; return; }
            }
            NSURL *frameworkURL = [NSBundle.mainBundle.bundleURL
                URLByAppendingPathComponent:
                    @"Frameworks/SideStoreApp.framework"];
            // 原版 generateIconForBundleURL:style:hasBorder: 生成图标。
            SEL genSel = NSSelectorFromString(
                @"generateIconForBundleURL:style:hasBorder:");
            Method genMethod = class_getClassMethod([UIImage class], genSel);
            if (genMethod != NULL &&
                LCNPTypeEncodingMatches(method_getTypeEncoding(genMethod),
                                        "@@:@qB|@@:@qc")) {
                cached = ((UIImage *(*)(id, SEL, NSURL *, NSInteger, BOOL))
                    objc_msgSend)((id)UIImage.class, genSel, frameworkURL,
                                  dark ? 1 : 0, YES);
                if (cached != nil) return;
            }
            // 退回 framework 包内图标文件（Assets.car 读不到时找 png）。
            NSBundle *framework = [NSBundle bundleWithURL:frameworkURL];
            NSDictionary *icons = framework.infoDictionary[@"CFBundleIcons"];
            NSArray *files = icons[@"CFBundlePrimaryIcon"][@"CFBundleIconFiles"];
            for (NSString *file in files.reverseObjectEnumerator) {
                for (NSString *suffix in @[@"@3x.png", @"@2x.png", @".png"]) {
                    NSString *path = [frameworkURL.path
                        stringByAppendingPathComponent:
                            [file stringByAppendingString:suffix]];
                    UIImage *image = [UIImage imageWithContentsOfFile:path];
                    if (image != nil) { cached = image; return; }
                }
            }
            for (NSString *file in @[@"AppIcon60x60@3x.png",
                                     @"AppIcon60x60@2x.png"]) {
                UIImage *image = [UIImage imageWithContentsOfFile:
                    [frameworkURL.path stringByAppendingPathComponent:file]];
                if (image != nil) { cached = image; return; }
            }
        } @catch (NSException *exception) {
            cached = nil;
        }
    });
    return cached;
}

/// 模块镜像同步队列（串行）：哈希/复制都在这里跑，主线程只
/// 刷新列表；串行保证两轮同步不互相覆盖应用组副本。
static dispatch_queue_t LCNPModuleSyncQueue(void) {
    static dispatch_queue_t queue = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        queue = dispatch_queue_create("LCNPModuleSync",
            dispatch_queue_attr_make_with_qos_class(
                DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
    });
    return queue;
}

/// 本插件带版本与不带版本是同一模块：手动把
/// LC-iOSNative_v1.2.dylib 改名成 LC-iOSNative.dylib 后，另一目录
/// 的旧名副本不能再被同步认回来，导入也不能再添第二份。
static NSString *LCNPModuleBaseName(NSString *name) {
    return [name hasSuffix:@".disabled"]
        ? [name substringToIndex:name.length - @".disabled".length]
        : (name ?: @"");
}

static BOOL LCNPIsSelfModuleName(NSString *name) {
    NSString *base = LCNPModuleBaseName(name);
    NSString *lower = base.lowercaseString;
    if ([lower isEqualToString:@"lc-iosnative.dylib"]) return YES;
    if (![lower hasPrefix:@"lc-iosnative_v"] ||
        ![lower hasSuffix:@".dylib"]) {
        return NO;
    }
    NSUInteger start = @"lc-iosnative_v".length;
    NSUInteger length = lower.length - start - @".dylib".length;
    if (length == 0) return NO;
    NSString *version = [lower substringWithRange:NSMakeRange(start, length)];
    NSCharacterSet *allowed = [NSCharacterSet
        characterSetWithCharactersInString:@"0123456789."];
    return [version rangeOfCharacterFromSet:allowed.invertedSet].location ==
               NSNotFound &&
           [NSCharacterSet.decimalDigitCharacterSet
               characterIsMember:[version characterAtIndex:0]] &&
           [NSCharacterSet.decimalDigitCharacterSet
               characterIsMember:[version characterAtIndex:version.length - 1]];
}

static NSString *LCNPModuleIdentityKey(NSString *name) {
    return LCNPIsSelfModuleName(name) ? @"LC-iOSNative.dylib"
                                      : LCNPModuleBaseName(name);
}

@interface LCNPModulesViewController () <UIDocumentPickerDelegate>
/// 文件夹子页的相对路径分量（Tweaks 下逐级文件夹名，不带 .disabled）；
/// nil/空为模块根页。点文件夹推入同类子页，照 LC 原生进文件夹，
/// 不再只弹内容列表。
@property (nonatomic, copy) NSArray<NSString *> *folderComponents;
@property (nonatomic, strong) NSArray<NSDictionary *> *modules;
@property (nonatomic, assign) BOOL signingModules;
/// 后台同步进行中标记与合并重跑的完成回调（只在主线程读写）。
@property (nonatomic, assign) BOOL moduleSyncInFlight;
@property (nonatomic, strong) NSMutableArray *moduleSyncRerunCompletions;
- (void)reloadModules;
- (NSArray<NSURL *> *)tweakDirectoryURLs;
- (void)installModuleBarButtons;
- (void)handleModuleBack;
- (void)handleOpenSideStore;
- (void)handleSignAllModules;
- (NSArray<NSURL *> *)moduleFilesToSign;
- (void)handleImportModule;
- (void)handleNewModuleFolder;
- (NSURL *)primaryTweakDirectoryURL;
- (void)syncModuleMirrorsAsyncWithCompletion:
    (void (^)(NSArray<NSString *> *syncFailed))completion;
- (void)startModuleSyncWithCompletions:(NSArray *)completions;
- (NSArray<NSString *> *)performSyncModuleMirrors;
- (void)syncSelfPluginToGlobalFolders:(NSArray<NSURL *> *)directories;
- (BOOL)alignModuleFolderContentsNativeURL:(NSURL *)nativeURL
                                sharedURL:(NSURL *)sharedURL;
- (BOOL)syncModuleFoldersNativeDirectory:(NSURL *)nativeDirectory
                        sharedDirectory:(NSURL *)sharedDirectory
                                   failed:(NSMutableArray<NSString *> *)failed;
- (BOOL)dedupeSelfModuleAliasesInDirectories:(NSArray<NSURL *> *)directories
                               forcedEnabled:(NSNumber *)forcedEnabled;
- (void)signModuleFiles:(NSArray<NSURL *> *)files
             completion:(void (^)(BOOL success, NSString * _Nullable errorMessage))completion;
- (void)patchImportedModuleAtURL:(NSURL *)url;
@end

@implementation LCNPModulesViewController

+ (void)syncModuleMirrorsAtHostStartup {
    static LCNPModulesViewController *startupSyncController = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        startupSyncController = [[LCNPModulesViewController alloc] init];
    });
    // 延后启动同步，不与宿主启动/桌面建立抢主线程与文件锁。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(2.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [startupSyncController syncModuleMirrorsAsyncWithCompletion:nil];
    });
}

- (instancetype)init {
    return [super initWithStyle:UITableViewStyleInsetGrouped];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    LCNPApplyNativeTableStyle(self,
        self.folderComponents.count > 0
            ? self.folderComponents.lastObject : @"模块");
    [self lcnp_installEdgeSwipeBackWithTarget:self
                                       action:@selector(handleModuleBack)];
    UIRefreshControl *refresh = [[UIRefreshControl alloc] init];
    [refresh addTarget:self
                action:@selector(handlePullRefresh:)
      forControlEvents:UIControlEventValueChanged];
    self.refreshControl = refresh;
    [self installModuleBarButtons];
    [self reloadModules];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // 设置推入时也要显示右上角入口；每次出现都重装。
    [self installModuleBarButtons];
    // 先显示现有列表，镜像同步（哈希/复制）挪后台串行队列，
    // 同步完回主线程刷新；页面已离开就不刷新/弹窗，
    // 下次出现时 viewWillAppear 会再刷再同步。
    [self reloadModules];
    __weak typeof(self) weakSelf = self;
    [self syncModuleMirrorsAsyncWithCompletion:
        ^(NSArray<NSString *> *syncFailed) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf == nil || !strongSelf.isViewLoaded ||
            strongSelf.view.window == nil) {
            return;
        }
        [strongSelf reloadModules];
        if (syncFailed.count > 0) {
            LCNPShowAlert(strongSelf, @"模块同步失败",
                [NSString stringWithFormat:
                    @"这些模块双目录没对齐，共享客体可能加载旧版或已删模块：%@。",
                    [syncFailed componentsJoinedByString:@"、"]]);
        }
    }];
}

- (void)handleModuleBack {
    // 桌面「模块」伪应用进入：直接回桌面，不回设置。
    if (self.onBackToDesktop != nil) {
        self.onBackToDesktop();
        return;
    }
    if (self.navigationController.viewControllers.count > 1) {
        [self.navigationController popViewControllerAnimated:YES];
    } else {
        [self dismissViewControllerAnimated:YES completion:nil];
    }
}

- (void)installModuleBarButtons {
    // 左上：返回桌面 + SideStore 小圆图标并排；右上签名 + 加号小胶囊。
    // 不放更多/刷新。签名必须常驻（没证书点按给中文提示），签名中转圈。
    // 图标必须预缩放并锁尺寸：真图标原图很大，只设 frame 时 iOS 26
    // 导航栏会按原图固有尺寸把胶囊撑成巨大长条并拉伸图标。
    UIImageSymbolConfiguration *barSymbol =
        [UIImageSymbolConfiguration configurationWithPointSize:17.0
                                                       weight:UIImageSymbolWeightSemibold];
    UIBarButtonItem *back = [[UIBarButtonItem alloc]
        initWithImage:[[UIImage systemImageNamed:@"chevron.backward"]
                          imageByApplyingSymbolConfiguration:barSymbol]
                style:UIBarButtonItemStylePlain
               target:self
               action:@selector(handleModuleBack)];
    back.accessibilityLabel =
        self.folderComponents.count > 0 ? @"返回" : @"返回桌面";

    // 图标 28×28 放在 42×34 容器里：左右上下都留内边距，
    // 不挨胶囊描边（34 图标正好顶满胶囊高度、右边贴边）。
    UIView *sideStoreContainer = [[UIView alloc]
        initWithFrame:CGRectMake(0.0, 0.0, 42.0, 34.0)];
    sideStoreContainer.translatesAutoresizingMaskIntoConstraints = NO;
    [NSLayoutConstraint activateConstraints:@[
        [sideStoreContainer.widthAnchor constraintEqualToConstant:42.0],
        [sideStoreContainer.heightAnchor constraintEqualToConstant:34.0],
    ]];
    UIButton *sideStoreButton = [UIButton buttonWithType:UIButtonTypeCustom];
    sideStoreButton.frame = CGRectMake(4.0, 3.0, 28.0, 28.0);
    sideStoreButton.clipsToBounds = YES;
    sideStoreButton.layer.cornerRadius = 7.0;
    [sideStoreContainer addSubview:sideStoreButton];
    UIImage *sideStoreIcon = LCNPSideStoreIconImage();
    if (sideStoreIcon != nil) {
        // 预缩到 28×28 再上按钮，aspect fit 不拉伸。
        UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc]
            initWithSize:CGSizeMake(28.0, 28.0)];
        UIImage *smallIcon = [renderer
            imageWithActions:^(UIGraphicsImageRendererContext *context) {
                CGSize size = sideStoreIcon.size;
                CGFloat scale = MIN(28.0 / MAX(size.width, 1.0),
                                    28.0 / MAX(size.height, 1.0));
                CGSize drawSize = CGSizeMake(size.width * scale,
                                             size.height * scale);
                CGRect drawRect = CGRectMake((28.0 - drawSize.width) / 2.0,
                                             (28.0 - drawSize.height) / 2.0,
                                             drawSize.width, drawSize.height);
                [sideStoreIcon drawInRect:drawRect];
            }];
        [sideStoreButton setImage:smallIcon
                         forState:UIControlStateNormal];
        sideStoreButton.imageView.contentMode =
            UIViewContentModeScaleAspectFit;
        sideStoreButton.imageView.clipsToBounds = YES;
        sideStoreButton.imageView.layer.cornerRadius = 7.0;
        sideStoreButton.imageView.layer.masksToBounds = YES;
    } else {
        // 读不到真图标（无二合一）时蓝底白 S，不用双箭头冒充。
        sideStoreButton.backgroundColor = [UIColor systemBlueColor];
        sideStoreButton.layer.masksToBounds = YES;
        [sideStoreButton setTitle:@"S" forState:UIControlStateNormal];
        [sideStoreButton setTitleColor:[UIColor whiteColor]
                              forState:UIControlStateNormal];
        sideStoreButton.titleLabel.font =
            [UIFont boldSystemFontOfSize:17.0];
    }
    [sideStoreButton addTarget:self
                        action:@selector(handleOpenSideStore)
              forControlEvents:UIControlEventTouchUpInside];
    sideStoreButton.accessibilityLabel = @"SideStore";
    UIBarButtonItem *sideStore =
        [[UIBarButtonItem alloc] initWithCustomView:sideStoreContainer];
    self.navigationItem.leftBarButtonItems = @[back, sideStore];
    self.navigationItem.hidesBackButton = YES;

    // 签名不用 signature 符号（小尺寸糊成乱画），换清晰的印章对勾；
    // 同样放进带内边距的容器，不挨胶囊描边，签名中转圈同尺寸不跳动。
    UIView *signContainer = [[UIView alloc]
        initWithFrame:CGRectMake(0.0, 0.0, 40.0, 34.0)];
    signContainer.translatesAutoresizingMaskIntoConstraints = NO;
    [NSLayoutConstraint activateConstraints:@[
        [signContainer.widthAnchor constraintEqualToConstant:40.0],
        [signContainer.heightAnchor constraintEqualToConstant:34.0],
    ]];
    if (self.signingModules) {
        UIActivityIndicatorView *spinner = [[UIActivityIndicatorView alloc]
            initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
        spinner.center = CGPointMake(22.0, 17.0);
        [spinner startAnimating];
        [signContainer addSubview:spinner];
    } else {
        UIButton *signButton = [UIButton buttonWithType:UIButtonTypeSystem];
        signButton.frame = CGRectMake(8.0, 3.0, 28.0, 28.0);
        [signButton setImage:[[UIImage systemImageNamed:@"checkmark.seal"]
                                 imageByApplyingSymbolConfiguration:
                                     [UIImageSymbolConfiguration
                                         configurationWithPointSize:17.0
                                                             weight:UIImageSymbolWeightSemibold]]
                    forState:UIControlStateNormal];
        signButton.tintColor = [UIColor labelColor];
        [signButton addTarget:self
                       action:@selector(handleSignAllModules)
             forControlEvents:UIControlEventTouchUpInside];
        signButton.accessibilityLabel = @"全部签名";
        [signContainer addSubview:signButton];
    }
    UIBarButtonItem *sign =
        [[UIBarButtonItem alloc] initWithCustomView:signContainer];
    sign.accessibilityLabel = @"全部签名";

    UIBarButtonItem *add = nil;
    __weak typeof(self) weakSelf = self;
    UIMenu *addMenu = [UIMenu menuWithTitle:@"" children:@[
        [UIAction actionWithTitle:@"导入模块"
                            image:[UIImage systemImageNamed:
                                       @"square.and.arrow.down"]
                       identifier:nil
                          handler:^(UIAction *action) {
            [weakSelf handleImportModule];
        }],
        [UIAction actionWithTitle:@"新建文件夹"
                            image:[UIImage systemImageNamed:@"folder.badge.plus"]
                       identifier:nil
                          handler:^(UIAction *action) {
            [weakSelf handleNewModuleFolder];
        }],
    ]];
    add = [[UIBarButtonItem alloc]
        initWithImage:[[UIImage systemImageNamed:@"plus"]
                          imageByApplyingSymbolConfiguration:barSymbol]
                style:UIBarButtonItemStylePlain
               target:nil action:nil];
    add.menu = addMenu;
    add.accessibilityLabel = @"添加模块";

    self.navigationItem.rightBarButtonItems = @[add, sign];
}

- (void)handleOpenSideStore {
    // 根因（对照 LC 源码）：拼 livecontainer-launch?bundle-name=
    // builtinSideStore 走 launchAppWithBundleId，runApp 没带
    // bundleIdOverride，selected 被写成 BuiltInSideStoreAppInfo 的
    // relativeBundlePath（nil），客体 bootstrap 判不出 isSideStore，
    // 起的是 LC 界面不是 SideStore——黑屏→原生列表→插件桌面。
    // 桌面点 SideStore 图标成功的是已安装的 SideStore 应用，
    // 与内置 SS 不是同一条路。
    // 换方法：走 LC 原生 sidestore:// 入口，handleURL 直接调
    // LCUtils.openSideStore（runApp 带 bundleIdOverride=
    // builtinSideStore，selected 正确），不再拼 launch URL、
    // 不走桌面打开动画。已开/保活的 SS 先唤回原客体不重启。
    NSURL *frameworkURL = [NSBundle.mainBundle.bundleURL
        URLByAppendingPathComponent:@"Frameworks/SideStoreApp.framework"];
    BOOL builtinExists = [[NSFileManager defaultManager]
        fileExistsAtPath:frameworkURL.path];
    __weak typeof(self) weakSelf = self;
    if (!builtinExists) {
        NSURL *url = [NSURL URLWithString:@"sidestore://"];
        [[UIApplication sharedApplication] openURL:url options:@{}
            completionHandler:^(BOOL opened) {
                if (!opened) {
                    [[LCNPDesktopManager sharedManager] reclaimKeyWindow];
                    LCNPShowAlert(weakSelf, @"打不开 SideStore",
                        @"当前 LC 没有 SideStore 入口，请回 LC 原生界面切换。");
                }
            }];
        return;
    }
    LCNPAppModel *sideStore = [[LCNPAppModel alloc] init];
    sideStore.folderName = @"builtinSideStore";
    sideStore.displayName = @"SideStore";
    sideStore.bundleId = @"";
    sideStore.versionString = @"";
    sideStore.appURL = frameworkURL;
    sideStore.dataUUID = @"";
    sideStore.folderMemberNames = @[];
    // 解除桌面锁定并清 SS 最小化标记，轮询随后按真实客体藏桌面。
    [[LCNPDesktopManager sharedManager] prepareForGuestLaunch:sideStore];
    if ([[LCNPGuestManager sharedManager]
            activateRunningGuestForApp:sideStore]) {
        [[LCNPGuestManager sharedManager]
            minimizeVisibleGuestsExceptApp:sideStore];
        return;
    }
    [[LCNPGuestManager sharedManager]
        minimizeVisibleGuestsExceptApp:sideStore];
    if ([[LCNPGuestManager sharedManager]
            restoreHiddenGuestForApp:sideStore iconFrame:CGRectZero]) {
        return;
    }
    // 内置 SS 未单独指定多任务时跟随全局开关：插件默认多任务，
    // 先打开再走原生入口，SS 与其他客体保活共存不关已有应用。
    NSUserDefaults *standard = [NSUserDefaults standardUserDefaults];
    if (![standard boolForKey:@"LCLaunchInMultitaskMode"]) {
        [standard setBool:YES forKey:@"LCLaunchInMultitaskMode"];
        [standard synchronize];
    }
    // key 还给 LC 原生窗口，多任务客体父 VC 才挂对；桌面仍盖在
    // 上面，SS 客体一可见轮询就藏桌面，不闪原生列表。
    [[LCNPDesktopManager sharedManager] resignKeyToNativeWindow];
    NSURL *url = [NSURL URLWithString:@"sidestore://"];
    [[UIApplication sharedApplication] openURL:url options:@{}
        completionHandler:^(BOOL opened) {
            if (!opened) {
                [[LCNPDesktopManager sharedManager] reclaimKeyWindow];
                LCNPShowAlert(weakSelf, @"打不开 SideStore",
                    @"SideStore 入口没有响应，请回 LC 原生界面切换。");
            }
        }];
}

- (NSArray<NSURL *> *)moduleFilesToSign {
    // 照 LCUtils.signTweaks 收集顶层 .dylib 与 .framework 主二进制
    // （含 .disabled 的，force 全签），但只签原生目录已知模块的
    // 双份副本；应用组独有的陌生模块不签、不显形。
    NSMutableArray<NSURL *> *files = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    NSMutableSet<NSString *> *nativeBases = [NSMutableSet set];
    NSFileManager *fileManager = [NSFileManager defaultManager];
    NSArray<NSURL *> *directories = [self tweakDirectoryURLs];
    for (NSUInteger directoryIndex = 0;
         directoryIndex < directories.count; directoryIndex++) {
        NSURL *directory = directories[directoryIndex];
        NSArray<NSURL *> *entries = [fileManager
            contentsOfDirectoryAtURL:directory
          includingPropertiesForKeys:@[NSURLIsDirectoryKey]
                             options:0 error:NULL];
        for (NSURL *entry in entries) {
            NSString *name = entry.lastPathComponent;
            if ([name hasPrefix:@".lc-sign-"]) continue;
            NSString *base = [name hasSuffix:@".disabled"]
                ? [name substringToIndex:name.length - @".disabled".length]
                : name;
            if (directoryIndex == 0) {
                [nativeBases addObject:base];
            } else if (![nativeBases containsObject:base] &&
                       self.folderComponents.count == 0) {
                // 根页应用组独有陌生模块不签；文件夹子页双目录
                // 都签（文件夹可能只在应用组一边）。
                continue;
            }
            NSNumber *isDirectory = nil;
            [entry getResourceValue:&isDirectory
                             forKey:NSURLIsDirectoryKey error:NULL];
            NSURL *file = nil;
            if ([isDirectory boolValue] &&
                [base.lowercaseString hasSuffix:@".framework"]) {
                NSBundle *bundle = [NSBundle bundleWithURL:entry];
                file = bundle.executableURL;
                if (file == nil) {
                    file = [entry URLByAppendingPathComponent:
                        [base stringByDeletingPathExtension]];
                }
            } else if (![isDirectory boolValue] &&
                       [base.lowercaseString hasSuffix:@".dylib"]) {
                file = entry;
            }
            NSString *resolved = file.URLByResolvingSymlinksInPath.path
                ?: file.path;
            if (file != nil && resolved.length > 0 &&
                ![seen containsObject:resolved] &&
                [fileManager fileExistsAtPath:file.path]) {
                [seen addObject:resolved];
                [files addObject:file];
            }
        }
    }
    return files;
}

/// 共用签名入口（全部签名与导入自动签名都走这里）：照 LC 原版
/// certificatePassword() != nil 才有签名（空字符串也是合法密码），
/// 签名前补 ARM64e 修复，调宿主 LCUtils signFilesWithURLs:。
/// completion 必在主线程回调；签名后核实文件还在，缺失按失败报。
- (void)signModuleFiles:(NSArray<NSURL *> *)files
             completion:(void (^)(BOOL success,
                                   NSString * _Nullable errorMessage))completion {
    __block BOOL finished = NO;
    void (^finish)(BOOL, NSString *) = ^(BOOL success, NSString *message) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (finished) return;
            finished = YES;
            if (completion != nil) completion(success, message);
        });
    };
    if (files.count == 0) {
        finish(NO, @"Tweaks 目录里没有 .dylib / .framework 模块。");
        return;
    }
    id password = nil;
    id certificateData = nil;
    @try {
        Class sharedClass = NSClassFromString(@"LCSharedUtils");
        SEL passwordSelector = NSSelectorFromString(@"certificatePassword");
        if (LCNPClassMethodSignatureMatches(sharedClass, passwordSelector,
                                            "@@:")) {
            password = ((id (*)(id, SEL))objc_msgSend)(
                (id)sharedClass, passwordSelector);
        }
        Class utilsClass = NSClassFromString(@"LCUtils");
        SEL dataSelector = NSSelectorFromString(@"certificateData");
        if (LCNPClassMethodSignatureMatches(utilsClass, dataSelector,
                                            "@@:")) {
            certificateData = ((id (*)(id, SEL))objc_msgSend)(
                (id)utilsClass, dataSelector);
        }
    } @catch (NSException *exception) {
        password = nil;
        certificateData = nil;
    }
    if (password == nil || certificateData == nil) {
        finish(NO, @"还没导入签名证书。请回 LC 原生设置导入证书后再签名。");
        return;
    }
    // signTweaks 是 Swift async 扩展方法、没有 ObjC 选择器；它内部
    // 最终调宿主 ObjC 入口 LCUtils signFilesWithURLs:completionHandler:。
    Class utilsClass = NSClassFromString(@"LCUtils");
    SEL signSelector =
        NSSelectorFromString(@"signFilesWithURLs:completionHandler:");
    if (utilsClass == Nil ||
        ![utilsClass respondsToSelector:signSelector]) {
        // 旧宿主签名入口兜底（照自更新路径）。
        signSelector = NSSelectorFromString(
            @"signFilesWithZSignWithURLs:completionHandler:");
    }
    // block 参数类型编码是 @?，漏写 ? 会把存在的入口误判没有。
    if (!LCNPClassMethodSignatureMatches(utilsClass, signSelector,
                                         "@@:@@?|@@:@@|v@:@@?|v@:@@")) {
        finish(NO, @"当前 LC 没有签名入口，请回 LC 原生模块页点签名图标。");
        return;
    }
    @try {
        typedef void (*LCNPFixupFn)(NSURL *);
        LCNPFixupFn fixup = (LCNPFixupFn)dlsym(
            RTLD_DEFAULT, "LCPatchAppBundleFixupARM64eSlice");
        if (fixup != NULL) {
            for (NSURL *file in files) fixup(file);
        }
    } @catch (NSException *exception) {
    }
    void (^signCompletion)(BOOL, NSError *) =
        ^(BOOL success, NSError *error) {
        if (!success) {
            finish(NO, error.localizedDescription.length > 0
                ? error.localizedDescription
                : @"签名时出错，请回 LC 原生模块页点签名图标重试。");
            return;
        }
        // 签名成功也要核实文件还在（宿主签名是复制后 rename 覆盖，
        // 缺失说明落盘/目录出了问题，不能假报成功）。
        NSFileManager *fileManager = [NSFileManager defaultManager];
        for (NSURL *file in files) {
            if (![fileManager fileExistsAtPath:file.path]) {
                finish(NO, [NSString stringWithFormat:
                    @"签名后 %@ 不见了，请重新导入。", file.lastPathComponent]);
                return;
            }
        }
        finish(YES, nil);
    };
    // 看门狗：宿主永不回调时 120 秒超时复位（照自更新口径），
    // finish 防重复回调，迟到回调不再二次报结果。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
        (int64_t)(120 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        finish(NO, @"签名超时，宿主没有返回结果。请回 LC 原生模块页点签名图标重试。");
    });
    @try {
        ((id (*)(id, SEL, NSArray *, id))objc_msgSend)(
            (id)utilsClass, signSelector, files, (id)signCompletion);
    } @catch (NSException *exception) {
        finish(NO, @"签名时出错，请回 LC 原生模块页点签名图标重试。");
    }
}

- (void)handleSignAllModules {
    if (self.signingModules) return;
    self.signingModules = YES;
    [self installModuleBarButtons];
    __weak typeof(self) weakSelf = self;
    // 签名前先把原生目录模块同步到应用组，两份一起签；应用组里
    // 原生目录没有的陌生模块不回同步、不参与签名。同步在后台
    // 跑，同步完才收集文件开签，不挡主线程哈希/复制。
    [self syncModuleMirrorsAsyncWithCompletion:
        ^(NSArray<NSString *> *preSyncFailed) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf == nil) return;
        NSMutableArray<NSString *> *syncFailed =
            [preSyncFailed mutableCopy] ?: [NSMutableArray array];
        NSArray<NSURL *> *files = [strongSelf moduleFilesToSign];
        if (files.count == 0) {
            strongSelf.signingModules = NO;
            [strongSelf installModuleBarButtons];
            LCNPShowAlert(strongSelf, @"没有可签名的模块",
                @"Tweaks 目录里没有 .dylib / .framework 模块。");
            return;
        }
        [strongSelf signModuleFiles:files
                         completion:^(BOOL success, NSString *errorMessage) {
            __strong typeof(weakSelf) signingSelf = weakSelf;
            if (signingSelf == nil) return;
            // 签名后两份内容都变了，再后台同步一轮对齐应用组
            // 副本，同步完才报结果，失败名单合并上报。
            [signingSelf syncModuleMirrorsAsyncWithCompletion:
                ^(NSArray<NSString *> *postSyncFailed) {
                __strong typeof(weakSelf) doneSelf = weakSelf;
                if (doneSelf == nil) return;
                doneSelf.signingModules = NO;
                [doneSelf installModuleBarButtons];
                for (NSString *name in postSyncFailed) {
                    if (![syncFailed containsObject:name]) {
                        [syncFailed addObject:name];
                    }
                }
                [doneSelf reloadModules];
                NSString *syncText = syncFailed.count > 0
                    ? [NSString stringWithFormat:
                        @"\n这些模块双目录没对齐：%@。",
                        [syncFailed componentsJoinedByString:@"、"]] : @"";
                if (success) {
                    LCNPShowAlert(doneSelf, @"已全部签名",
                        [NSString stringWithFormat:
                            @"%lu 个模块已重新签名，下次打开 LC 或进应用时加载。%@",
                            (unsigned long)files.count, syncText]);
                } else {
                    LCNPShowAlert(doneSelf, @"签名失败",
                        [NSString stringWithFormat:@"%@%@",
                            errorMessage.length > 0 ? errorMessage
                                : @"签名时出错，请回 LC 原生模块页点签名图标重试。",
                            syncText]);
                }
            }];
        }];
    }];
}

- (NSURL *)primaryTweakDirectoryURL {
    NSURL *directory = [self tweakDirectoryURLs].firstObject;
    if (directory != nil) {
        [[NSFileManager defaultManager] createDirectoryAtURL:directory
                                 withIntermediateDirectories:YES
                                                  attributes:nil
                                                       error:NULL];
    }
    return directory;
}

- (void)handleImportModule {
    if (self.presentedViewController != nil) return;
    if ([self primaryTweakDirectoryURL] == nil) {
        LCNPShowAlert(self, @"导入不了",
                      @"没找到 Tweaks 目录，请回 LC 原生模块页导入。");
        return;
    }
    NSMutableArray<UTType *> *types = [NSMutableArray array];
    UTType *dylib = [UTType typeWithFilenameExtension:@"dylib"];
    if (dylib != nil) [types addObject:dylib];
    UTType *framework = [UTType typeWithFilenameExtension:@"framework"
                                              conformingToType:UTTypePackage];
    if (framework != nil) [types addObject:framework];
    if (types.count == 0) [types addObject:UTTypeData];
    UIDocumentPickerViewController *picker =
        [[UIDocumentPickerViewController alloc]
            initForOpeningContentTypes:types asCopy:YES];
    picker.delegate = self;
    picker.allowsMultipleSelection = YES;
    picker.shouldShowFileExtensions = YES;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller
    didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSArray<NSURL *> *directories = [self tweakDirectoryURLs];
    NSURL *directory = directories.firstObject;
    if (directory == nil) {
        LCNPShowAlert(self, @"导入失败",
                      @"没找到 Tweaks 目录，请回 LC 原生模块页导入。");
        return;
    }
    NSFileManager *fileManager = [NSFileManager defaultManager];
    for (NSURL *dir in directories) {
        [fileManager createDirectoryAtURL:dir
              withIntermediateDirectories:YES attributes:nil error:NULL];
    }
    NSMutableArray<NSString *> *imported = [NSMutableArray array];
    NSMutableArray<NSString *> *failed = [NSMutableArray array];
    NSMutableArray<NSURL *> *filesToSign = [NSMutableArray array];
    for (NSURL *url in urls) {
        NSString *name = url.lastPathComponent;
        NSString *lower = name.lowercaseString;
        BOOL isFramework = [lower hasSuffix:@".framework"];
        if (![lower hasSuffix:@".dylib"] && !isFramework) {
            [failed addObject:name];
            continue;
        }
        // 扩展名统一小写：原生页/加载器按 .dylib/.framework 小写后缀
        // 判定，大写扩展名导入了也看不见、加载不了。
        NSString *storedName = [[name stringByDeletingPathExtension]
            stringByAppendingPathExtension:isFramework ? @"framework"
                                                        : @"dylib"];
        NSURL *destination =
            [directory URLByAppendingPathComponent:storedName];
        // 双目录都查重（含 .disabled）：应用组独有的同名陌生模块
        // 也算已存在，绝不为了导入把它静默删掉。本插件带版本与
        // 不带版本按同一模块查重，已有一份就不再导入第二份。
        BOOL nameTaken = NO;
        for (NSURL *dir in directories) {
            if (LCNPIsSelfModuleName(storedName)) {
                NSArray<NSString *> *entries =
                    [fileManager contentsOfDirectoryAtPath:dir.path
                                                     error:NULL];
                for (NSString *entry in entries) {
                    if (LCNPIsSelfModuleName(entry)) {
                        nameTaken = YES;
                        break;
                    }
                }
            } else {
                NSURL *candidate =
                    [dir URLByAppendingPathComponent:storedName];
                nameTaken = [fileManager fileExistsAtPath:candidate.path] ||
                    [fileManager fileExistsAtPath:
                        [candidate.path
                            stringByAppendingString:@".disabled"]];
            }
            if (nameTaken) break;
        }
        if (nameTaken) {
            [failed addObject:[NSString stringWithFormat:@"%@（已存在）", name]];
            continue;
        }
        BOOL scoped = [url startAccessingSecurityScopedResource];
        NSError *error = nil;
        BOOL copied = [fileManager copyItemAtURL:url
                                           toURL:destination
                                           error:&error];
        if (scoped) [url stopAccessingSecurityScopedResource];
        if (!copied) {
            [failed addObject:name];
            continue;
        }
        // 落原生目录补 rpath 后双写应用组一份（同一份已补 rpath 的
        // 文件复制过去），重启/容器变化/共享客体都还在。
        [self patchImportedModuleAtURL:destination];
        NSMutableArray<NSURL *> *copies = [NSMutableArray arrayWithObject:destination];
        if (directories.count > 1) {
            NSURL *mirror = [directories[1]
                URLByAppendingPathComponent:storedName];
            // 上面已双目录查重，mirror 必然不存在，直接复制；
            // 复制失败计入 failed 提示，不静默当双写成功。
            if ([fileManager copyItemAtURL:destination
                                     toURL:mirror error:NULL]) {
                [copies addObject:mirror];
            } else {
                [fileManager removeItemAtURL:mirror error:NULL];
                [failed addObject:[NSString stringWithFormat:
                    @"%@（应用组副本没写上）", name]];
            }
        }
        for (NSURL *copy in copies) {
            NSURL *file = copy;
            if (isFramework) {
                NSBundle *bundle = [NSBundle bundleWithURL:copy];
                file = bundle.executableURL ?:
                    [copy URLByAppendingPathComponent:
                        [storedName stringByDeletingPathExtension]];
            }
            if (file != nil &&
                [fileManager fileExistsAtPath:file.path]) {
                [filesToSign addObject:file];
            }
        }
        [imported addObject:storedName];
    }
    [self reloadModules];
    if (imported.count == 0) {
        LCNPShowAlert(self, @"导入失败",
            failed.count > 0
                ? [NSString stringWithFormat:@"没导入：%@。同名模块先在 LC 原生模块页处理。",
                      [failed componentsJoinedByString:@"、"]]
                : @"没有选中可导入的 .dylib / .framework 模块。");
        return;
    }
    // 导入自动签名，不用再手动点右上角签名；导入与签名全成功不提示，
    // 列表刷新即反馈，只有失败才中文报错。
    self.signingModules = YES;
    [self installModuleBarButtons];
    __weak typeof(self) weakSelf = self;
    [self signModuleFiles:filesToSign
               completion:^(BOOL success, NSString *errorMessage) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf == nil) return;
        // 签名后后台同步一轮对齐应用组副本，同步完才报结果。
        [strongSelf syncModuleMirrorsAsyncWithCompletion:
            ^(NSArray<NSString *> *syncFailed) {
            __strong typeof(weakSelf) doneSelf = weakSelf;
            if (doneSelf == nil) return;
            doneSelf.signingModules = NO;
            [doneSelf installModuleBarButtons];
            for (NSString *name in syncFailed) {
                [failed addObject:[NSString stringWithFormat:
                    @"%@（双目录没对齐）", name]];
            }
            [doneSelf reloadModules];
            if (!success) {
                NSMutableString *message =
                    [NSMutableString stringWithFormat:
                        @"%@ 已导入。",
                        [imported componentsJoinedByString:@"、"]];
                if (failed.count > 0) {
                    [message appendFormat:@"\n没导入：%@。",
                        [failed componentsJoinedByString:@"、"]];
                }
                [message appendFormat:@"\n自动签名失败：%@\n模块还在，可点右上角签名图标重试。",
                    errorMessage.length > 0 ? errorMessage : @"签名时出错。"];
                LCNPShowAlert(doneSelf, @"已导入，签名失败", message);
            } else if (failed.count > 0) {
                LCNPShowAlert(doneSelf, @"部分没导入",
                    [NSString stringWithFormat:@"没导入：%@。",
                        [failed componentsJoinedByString:@"、"]]);
            }
        }];
    }];
}

- (void)handleNewModuleFolder {
    if (self.presentedViewController != nil) return;
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"新建文件夹"
                         message:self.folderComponents.count > 0
                             ? @"在此文件夹里新建文件夹。"
                             : @"在 Tweaks 目录里新建文件夹。"
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *textField) {
        textField.placeholder = @"文件夹名称";
        textField.autocapitalizationType = UITextAutocapitalizationTypeNone;
        textField.autocorrectionType = UITextAutocorrectionTypeNo;
    }];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"创建"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        NSString *name = [alert.textFields.firstObject.text
            stringByTrimmingCharactersInSet:
                [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (name.length == 0 || [name containsString:@"/"]) {
            LCNPShowAlert(weakSelf, @"创建不了", @"文件夹名称不对。");
            return;
        }
        // 双目录一起建：只建原生一边，共享客体那边没有这个
        // 文件夹，开关/导入都对不齐（数据不同步）。
        NSArray<NSURL *> *directories = [weakSelf tweakDirectoryURLs];
        NSError *error = nil;
        BOOL created = directories.count > 0;
        NSMutableArray<NSURL *> *made = [NSMutableArray array];
        for (NSURL *directory in directories) {
            [[NSFileManager defaultManager]
                createDirectoryAtURL:directory
         withIntermediateDirectories:YES attributes:nil error:NULL];
            NSURL *destination = [directory
                URLByAppendingPathComponent:name isDirectory:YES];
            NSURL *disabled = [directory URLByAppendingPathComponent:
                [name stringByAppendingString:@".disabled"]
                isDirectory:YES];
            if ([[NSFileManager defaultManager]
                    fileExistsAtPath:destination.path] ||
                [[NSFileManager defaultManager]
                    fileExistsAtPath:disabled.path]) {
                continue;
            }
            NSError *makeError = nil;
            if ([[NSFileManager defaultManager]
                    createDirectoryAtURL:destination
             withIntermediateDirectories:NO
                              attributes:nil
                                   error:&makeError]) {
                [made addObject:destination];
            } else {
                created = NO;
                error = makeError;
            }
        }
        if (made.count == 0) created = NO;
        if (!created) {
            LCNPShowAlert(weakSelf, @"创建失败",
                error.localizedDescription.length > 0
                    ? error.localizedDescription
                    : @"请回 LC 原生模块页创建。");
            return;
        }
        [weakSelf reloadModules];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消"
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)lcnp_refreshPage {
    [self reloadModules];
}

- (void)handlePullRefresh:(UIRefreshControl *)sender {
    [self reloadModules];
    [sender endRefreshing];
}

/// 全局 Tweaks 目录：原生 Documents/Tweaks 在前、应用组
/// LiveContainer/Tweaks 在后。LC 原生模块页（LCTweaksView）只认
/// Documents/Tweaks（LCPath.tweakPath），宿主自加载也走这里；但共享
/// 客体的全局模块目录是应用组那份，且 LC 容器重签/重装后 Documents
/// 可能换新、应用组还在。只落一份就会出现「添加签名成功、重启模块
/// 没了/不加载」：导入必须双写，打开模块页只把原生目录同步到
/// 应用组（见 performSyncModuleMirrors）。普通模块以原生目录为准：
/// 应用组里原生目录没有的副本视为已在原生目录手动删除，同步时
/// 清理应用组残留，绝不回同步/进列表/签名，避免删掉的模块被
/// 另一份副本补回来、共享客体还继续加载。本插件例外，保留
/// 应用组副本回补原生目录（自更新/重签恢复）；已在原生目录的
/// 模块启停/删除仍双目录一起处理。
- (NSArray<NSURL *> *)tweakDirectoryURLs {
    NSArray<NSURL *> *roots = LCNPSettingsTweakDirectoryURLs();
    if (self.folderComponents.count == 0) return roots;
    // 文件夹子页：双目录各 append 同一相对路径。逐级解析实际
    // 目录名：停用文件夹带 .disabled 后缀、两边启停可能不一致，
    // 哪边存在用哪边，都不存在用不带后缀名（导入/新建时创建）。
    NSMutableArray<NSURL *> *directories = [NSMutableArray array];
    NSFileManager *fileManager = [NSFileManager defaultManager];
    for (NSURL *root in roots) {
        NSURL *directory = root;
        for (NSString *component in self.folderComponents) {
            NSURL *enabled = [directory
                URLByAppendingPathComponent:component isDirectory:YES];
            NSURL *disabled = [directory URLByAppendingPathComponent:
                [component stringByAppendingString:@".disabled"]
                isDirectory:YES];
            BOOL enabledExists =
                [fileManager fileExistsAtPath:enabled.path];
            directory = (!enabledExists &&
                         [fileManager fileExistsAtPath:disabled.path])
                ? disabled : enabled;
        }
        [directories addObject:directory];
    }
    return directories;
}

/// 照 LC 原生导入（LCTweaksView.startInstallTweak）：落盘后给模块
/// 补 @executable_path/../../Tweaks 的 rpath，依赖同目录模块时才
/// 找得到。宿主符号在才调，找不到不拦导入。
- (void)patchImportedModuleAtURL:(NSURL *)url {
    @try {
        NSURL *file = url;
        NSString *base = url.lastPathComponent;
        if ([base hasSuffix:@".disabled"]) {
            base = [base substringToIndex:base.length - @".disabled".length];
        }
        if ([base hasSuffix:@".framework"]) {
            NSBundle *bundle = [NSBundle bundleWithURL:url];
            file = bundle.executableURL ?:
                [url URLByAppendingPathComponent:
                    [base stringByDeletingPathExtension]];
        }
        LCNPSettingsPatchRPathAtFileURL(file);
    } @catch (NSException *exception) {
    }
}

/// 流式把文件内容喂给哈希：分块读，不整份读进内存
/// （大 dylib/framework 主二进制整份读入会顶内存峰值）。
/// 读不到/读出错返回 NO，空文件返回 YES（哈希为空内容）。
- (BOOL)updateModuleHash:(CC_SHA256_CTX *)context
           withFileAtURL:(NSURL *)url {
    NSInputStream *stream = [NSInputStream inputStreamWithURL:url];
    if (stream == nil) return NO;
    [stream open];
    const NSUInteger chunkSize = 256 * 1024;
    uint8_t *buffer = malloc(chunkSize);
    if (buffer == NULL) {
        [stream close];
        return NO;
    }
    BOOL ok = YES;
    while (YES) {
        NSInteger read = [stream read:buffer maxLength:chunkSize];
        if (read < 0) {
            ok = NO;
            break;
        }
        if (read == 0) break;
        CC_SHA256_Update(context, buffer, (CC_LONG)read);
    }
    if (stream.streamError != nil) ok = NO;
    free(buffer);
    [stream close];
    return ok;
}

/// 模块内容哈希：普通文件流式哈希内容；framework 目录按相对
/// 路径排序后逐文件流式哈希（路径+内容）。读不到返回 nil。
- (NSString *)moduleContentHashAtURL:(NSURL *)url {
    @try {
        NSFileManager *fileManager = [NSFileManager defaultManager];
        BOOL isDirectory = NO;
        if (![fileManager fileExistsAtPath:url.path
                               isDirectory:&isDirectory]) {
            return nil;
        }
        CC_SHA256_CTX context;
        CC_SHA256_Init(&context);
        if (!isDirectory) {
            if (![self updateModuleHash:&context withFileAtURL:url]) {
                return nil;
            }
        } else {
            NSMutableArray<NSString *> *relativePaths =
                [NSMutableArray array];
            NSDirectoryEnumerator<NSURL *> *enumerator =
                [fileManager enumeratorAtURL:url
                  includingPropertiesForKeys:@[NSURLIsRegularFileKey]
                                     options:0 errorHandler:nil];
            for (NSURL *entry in enumerator) {
                NSNumber *regular = nil;
                [entry getResourceValue:&regular
                                 forKey:NSURLIsRegularFileKey error:NULL];
                if (![regular boolValue]) continue;
                NSString *relative = [entry.path
                    substringFromIndex:url.path.length];
                [relativePaths addObject:relative];
            }
            [relativePaths sortUsingSelector:@selector(compare:)];
            for (NSString *relative in relativePaths) {
                NSData *pathData =
                    [relative dataUsingEncoding:NSUTF8StringEncoding];
                CC_SHA256_Update(&context, pathData.bytes,
                                 (CC_LONG)pathData.length);
                if (![self updateModuleHash:&context
                              withFileAtURL:[url
                    URLByAppendingPathComponent:relative]]) {
                    return nil;
                }
            }
        }
        unsigned char digest[CC_SHA256_DIGEST_LENGTH];
        CC_SHA256_Final(digest, &context);
        NSMutableString *hex = [NSMutableString string];
        for (NSInteger i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) {
            [hex appendFormat:@"%02x", digest[i]];
        }
        return hex;
    } @catch (NSException *exception) {
        return nil;
    }
}

/// 两份模块内容是否一致：先比类型与大小，普通文件大小+修改
/// 时间都一样就免哈希；其余情况哈希确认（同名新版大小相同
/// 也能查出来）。
- (BOOL)moduleContentEqualAtURL:(NSURL *)first
                         andURL:(NSURL *)second {
    @try {
        NSFileManager *fileManager = [NSFileManager defaultManager];
        BOOL firstIsDirectory = NO, secondIsDirectory = NO;
        if (![fileManager fileExistsAtPath:first.path
                               isDirectory:&firstIsDirectory] ||
            ![fileManager fileExistsAtPath:second.path
                               isDirectory:&secondIsDirectory] ||
            firstIsDirectory != secondIsDirectory) {
            return NO;
        }
        if (!firstIsDirectory) {
            NSDictionary *firstAttrs =
                [fileManager attributesOfItemAtPath:first.path error:NULL];
            NSDictionary *secondAttrs =
                [fileManager attributesOfItemAtPath:second.path error:NULL];
            if (firstAttrs == nil || secondAttrs == nil) return NO;
            if (![firstAttrs[NSFileSize]
                    isEqualToNumber:secondAttrs[NSFileSize]]) {
                return NO;
            }
            NSDate *firstDate = firstAttrs[NSFileModificationDate];
            NSDate *secondDate = secondAttrs[NSFileModificationDate];
            if (firstDate != nil && secondDate != nil &&
                fabs(firstDate.timeIntervalSince1970 -
                     secondDate.timeIntervalSince1970) < 1.0) {
                return YES;
            }
        }
        NSString *firstHash = [self moduleContentHashAtURL:first];
        NSString *secondHash = [self moduleContentHashAtURL:second];
        return firstHash.length > 0 &&
            [firstHash isEqualToString:secondHash];
    } @catch (NSException *exception) {
        return NO;
    }
}

/// 把原生模块原子替换到应用组：先复制到应用组内临时名，
/// 再 rename 覆盖目标，失败时旧镜像原样保留。目标是
/// framework 目录时先把旧目录改名让位、新目录就位后再删
/// 旧目录，中途失败改回原名。oldName 是应用组旧启停名
/// （与 name 不同时替换成功后清掉）。
- (BOOL)replaceModuleMirrorFromURL:(NSURL *)source
                       toDirectory:(NSURL *)directory
                              name:(NSString *)name
                           oldName:(NSString *)oldName {
    NSFileManager *fileManager = [NSFileManager defaultManager];
    NSURL *destination = [directory URLByAppendingPathComponent:name];
    NSURL *temporary = [directory URLByAppendingPathComponent:
        [NSString stringWithFormat:@".lc-sync-%@-%@",
            [NSUUID UUID].UUIDString, name]];
    if (![fileManager copyItemAtURL:source toURL:temporary error:NULL]) {
        [fileManager removeItemAtURL:temporary error:NULL];
        return NO;
    }
    // 复制期间原生那份被删/改名（开关/删除在主线程并发发生）：
    // 这份镜像已过期，丢弃临时副本不落盘，免得删掉的模块在
    // 应用组复活；新状态由后续同步对齐，不算同步失败。
    if (![fileManager fileExistsAtPath:source.path]) {
        [fileManager removeItemAtURL:temporary error:NULL];
        return YES;
    }
    BOOL destinationIsDirectory = NO;
    BOOL destinationExists = [fileManager
        fileExistsAtPath:destination.path
             isDirectory:&destinationIsDirectory];
    BOOL replaced = NO;
    if (destinationExists && destinationIsDirectory) {
        NSURL *backup = [directory URLByAppendingPathComponent:
            [NSString stringWithFormat:@".lc-sync-old-%@",
                [NSUUID UUID].UUIDString]];
        if (rename(destination.path.fileSystemRepresentation,
                   backup.path.fileSystemRepresentation) == 0) {
            replaced = rename(temporary.path.fileSystemRepresentation,
                              destination.path.fileSystemRepresentation) == 0;
            if (replaced) {
                [fileManager removeItemAtURL:backup error:NULL];
            } else {
                rename(backup.path.fileSystemRepresentation,
                       destination.path.fileSystemRepresentation);
            }
        }
    } else {
        replaced = rename(temporary.path.fileSystemRepresentation,
                          destination.path.fileSystemRepresentation) == 0;
    }
    if (!replaced) {
        [fileManager removeItemAtURL:temporary error:NULL];
        return NO;
    }
    if (oldName.length > 0 && ![oldName isEqualToString:name]) {
        NSURL *old = [directory URLByAppendingPathComponent:oldName];
        if ([fileManager fileExistsAtPath:old.path] &&
            ![fileManager removeItemAtURL:old error:NULL]) {
            return NO;
        }
    }
    return YES;
}

/// 镜像同步入口：哈希/复制在后台串行队列跑，完成回调回
/// 主线程。正在同步时新请求不叠加：合并成当前轮结束后再跑
/// 一轮，回调挂在后一轮上，拿到的是最新目录状态的结果
/// （开关/签名刚改完文件时尤其重要）。
- (void)syncModuleMirrorsAsyncWithCompletion:
    (void (^)(NSArray<NSString *> *syncFailed))completion {
    if (self.folderComponents.count > 0) {
        // 文件夹子页不单独跑根页镜像同步：文件夹双目录对齐
        // 由根页 syncModuleFolders 递归处理；子页内启停走
        // renameModuleAtPath 双目录改名+缺边补齐，导入双写、
        // 删除双删，当下即对齐。
        if (completion != nil) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(@[]);
            });
        }
        return;
    }
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self syncModuleMirrorsAsyncWithCompletion:completion];
        });
        return;
    }
    if (self.moduleSyncInFlight) {
        if (self.moduleSyncRerunCompletions == nil) {
            self.moduleSyncRerunCompletions = [NSMutableArray array];
        }
        if (completion != nil) {
            [self.moduleSyncRerunCompletions addObject:[completion copy]];
        }
        return;
    }
    [self startModuleSyncWithCompletions:
        completion != nil ? @[[completion copy]] : @[]];
}

- (void)startModuleSyncWithCompletions:(NSArray *)completions {
    self.moduleSyncInFlight = YES;
    dispatch_async(LCNPModuleSyncQueue(), ^{
        NSArray<NSString *> *syncFailed = [self performSyncModuleMirrors];
        dispatch_async(dispatch_get_main_queue(), ^{
            self.moduleSyncInFlight = NO;
            for (void (^completion)(NSArray<NSString *> *)
                     in completions) {
                completion(syncFailed);
            }
            NSArray *rerun = self.moduleSyncRerunCompletions;
            self.moduleSyncRerunCompletions = nil;
            if (rerun != nil) {
                if (self.moduleSyncInFlight) {
                    // 回调里又触发了新一轮：合并请求挂到它后面再跑。
                    self.moduleSyncRerunCompletions =
                        [NSMutableArray arrayWithArray:rerun];
                } else {
                    [self startModuleSyncWithCompletions:rerun];
                }
            }
        });
    });
}

/// 本插件别名去重：LC-iOSNative.dylib 与
/// LC-iOSNative_v<版本>.dylib 只留一份。手动改名去掉版本号时
/// 保留不带版本名；内容取启用副本里最新的一份（全停用取最新），
/// 任一副本启用则结果启用。先把保留份落到双目录并核实，再删
/// 其他别名，失败时不删旧副本。forcedEnabled 非 nil 时开关
/// 操作顺带把保留份落到目标启停状态。
- (BOOL)dedupeSelfModuleAliasesInDirectories:(NSArray<NSURL *> *)directories
                               forcedEnabled:(NSNumber *)forcedEnabled {
    @try {
        if (directories.count == 0) return NO;
        NSFileManager *fileManager = [NSFileManager defaultManager];
        NSMutableArray<NSDictionary *> *entries = [NSMutableArray array];
        for (NSUInteger index = 0; index < directories.count; index++) {
            NSURL *directory = directories[index];
            [fileManager createDirectoryAtURL:directory
                  withIntermediateDirectories:YES attributes:nil error:NULL];
            NSArray<NSURL *> *contents = [fileManager
                contentsOfDirectoryAtURL:directory
              includingPropertiesForKeys:@[NSURLIsDirectoryKey,
                                           NSURLContentModificationDateKey]
                                 options:0 error:NULL];
            for (NSURL *entry in contents) {
                NSString *name = entry.lastPathComponent;
                if (!LCNPIsSelfModuleName(name)) continue;
                NSNumber *isDirectory = nil;
                [entry getResourceValue:&isDirectory
                                 forKey:NSURLIsDirectoryKey error:NULL];
                if ([isDirectory boolValue]) continue;
                NSDate *date = nil;
                [entry getResourceValue:&date
                                 forKey:NSURLContentModificationDateKey
                                  error:NULL];
                [entries addObject:@{
                    @"url": entry,
                    @"name": name,
                    @"base": LCNPModuleBaseName(name),
                    @"enabled": @(![name hasSuffix:@".disabled"]),
                    @"date": date ?: [NSDate distantPast],
                    @"directoryIndex": @(index),
                }];
            }
        }
        if (entries.count == 0) return forcedEnabled == nil;

        BOOL anyEnabled = NO;
        BOOL hasUnversioned = NO;
        for (NSDictionary *entry in entries) {
            anyEnabled = anyEnabled || [entry[@"enabled"] boolValue];
            hasUnversioned = hasUnversioned ||
                [entry[@"base"] isEqualToString:@"LC-iOSNative.dylib"];
        }
        NSMutableArray<NSDictionary *> *candidates = [NSMutableArray array];
        for (NSDictionary *entry in entries) {
            if (!anyEnabled || [entry[@"enabled"] boolValue]) {
                [candidates addObject:entry];
            }
        }
        [candidates sortUsingComparator:
            ^NSComparisonResult(NSDictionary *left, NSDictionary *right) {
            NSComparisonResult byDate =
                [right[@"date"] compare:left[@"date"]];
            if (byDate != NSOrderedSame) return byDate;
            BOOL leftPlain = [left[@"base"]
                isEqualToString:@"LC-iOSNative.dylib"];
            BOOL rightPlain = [right[@"base"]
                isEqualToString:@"LC-iOSNative.dylib"];
            if (leftPlain != rightPlain) {
                return leftPlain ? NSOrderedAscending : NSOrderedDescending;
            }
            return [left[@"directoryIndex"]
                compare:right[@"directoryIndex"]];
        }];
        NSDictionary *keeper = candidates.firstObject;
        NSURL *keeperURL = keeper[@"url"];
        NSString *finalBase = hasUnversioned ? @"LC-iOSNative.dylib"
                                              : keeper[@"base"];
        BOOL finalEnabled = forcedEnabled != nil
            ? forcedEnabled.boolValue : anyEnabled;
        NSString *finalName = finalEnabled
            ? finalBase
            : [finalBase stringByAppendingString:@".disabled"];

        // 双目录先都落保留份并核实内容，核实不过不删任何别名。
        for (NSURL *directory in directories) {
            NSURL *destination =
                [directory URLByAppendingPathComponent:finalName];
            if ([destination.path isEqualToString:keeperURL.path]) continue;
            if (![fileManager fileExistsAtPath:destination.path] ||
                ![self moduleContentEqualAtURL:keeperURL
                                        andURL:destination]) {
                if (![self replaceModuleMirrorFromURL:keeperURL
                                          toDirectory:directory
                                                 name:finalName
                                              oldName:nil]) {
                    return NO;
                }
            }
            if (![fileManager fileExistsAtPath:destination.path] ||
                ![self moduleContentEqualAtURL:keeperURL
                                        andURL:destination]) {
                return NO;
            }
        }
        BOOL removed = YES;
        for (NSDictionary *entry in entries) {
            if ([entry[@"name"] isEqualToString:finalName]) continue;
            NSURL *url = entry[@"url"];
            if ([fileManager fileExistsAtPath:url.path] &&
                ![fileManager removeItemAtURL:url error:NULL]) {
                removed = NO;
            }
        }
        return removed;
    } @catch (NSException *exception) {
        return NO;
    }
}

/// 双目录镜像同步（顶层 .dylib/.framework，文件夹与 TweakLoader 不动）：
/// 只单向以原生 Documents 为准同步到应用组：
/// - 原生有、应用组缺失就补齐（原样复制保留签名，不改 Mach-O）；
/// - 两份启停状态不一致时以原生那份为准改应用组那份（原生页开关
///   只改 Documents，不同步应用组就会共享客体仍加载/列表显示与
///   实际不一致）；
/// - 应用组独有、原生没有的普通模块绝不复制回原生目录，并清理
///   应用组残留：用户在原生 Tweaks 文件夹手动删掉后，另一份副本
///   不能把模块补回来，共享客体也不能继续加载已删模块。
/// 本插件例外：dedupeSelfModuleAliasesInDirectories 已先把应用组
/// 副本回补原生目录（自更新/重签恢复），这里不清理本插件。
/// 同名同启停也要比内容：原生目录里换了新版（同名）时，
/// 应用组旧版一并换掉。返回同步失败的模块名，调用方上报。
/// 只在 LCNPModuleSyncQueue 上跑（哈希/复制耗时），不要主线程直调，
/// 入口走 syncModuleMirrorsAsyncWithCompletion:。
/// 单任务（经典）客体是独立进程，只加载 Tweaks/global 与应用
/// 文件夹插件，UIAddOns 宿主插件不进客体进程，球无从建。
/// 宿主把自己同步一份到双目录 global，客体入口走经典分支
/// 建球；多任务客体只旁听触摸，宿主桌面不重复加载。
/// 以宿主副本哈希记账：LC 给 global 副本重签后内容变化也
/// 不反复回拷，宿主换新版才重新同步。global 里本插件别名
/// 只留 LC-iOSNative.dylib 一份，其他 global 插件不动。
- (void)syncSelfPluginToGlobalFolders:(NSArray<NSURL *> *)directories {
    @try {
        if (directories.count == 0) return;
        // 保守门控（#242 卡死修复）：只有用户明确关了多任务
        // 启动（单任务需求确立）才往 global 放副本；多任务开
        // 着时清掉 global 本插件副本，恢复 #241 行为，宿主与
        // 多任务客体不重复加载本插件。防重入：同步中再进来
        // 直接返回，宁可球晚出现不可卡死。
        static BOOL globalSyncInFlight = NO;
        @synchronized ([LCNPModulesViewController class]) {
            if (globalSyncInFlight) return;
            globalSyncInFlight = YES;
        }
        @try {
        NSFileManager *fileManager = [NSFileManager defaultManager];
        BOOL needSingleTaskBall =
            [LCNPEnv multitaskSettingUserSetForKey:
                @"LCLaunchInMultitaskMode"] &&
            ![[NSUserDefaults standardUserDefaults]
                boolForKey:@"LCLaunchInMultitaskMode"];
        if (!needSingleTaskBall) {
            for (NSURL *root in directories) {
                NSURL *global = [root URLByAppendingPathComponent:@"global"
                                                      isDirectory:YES];
                for (NSURL *entry in [fileManager
                         contentsOfDirectoryAtURL:global
                       includingPropertiesForKeys:nil
                                          options:0 error:NULL]) {
                    if (LCNPIsSelfModuleName(entry.lastPathComponent)) {
                        [fileManager removeItemAtURL:entry error:NULL];
                    }
                }
            }
            [LCNPLog breadcrumb:@"多任务开启，global 本插件副本已清"];
            return;
        }
        NSURL *hostCopy = nil;
        NSDate *hostCopyDate = nil;
        for (NSURL *root in directories) {
            for (NSString *sub in @[@"UIAddOns", @""]) {
                NSURL *directory = sub.length > 0
                    ? [root URLByAppendingPathComponent:sub isDirectory:YES]
                    : root;
                for (NSURL *entry in [fileManager
                         contentsOfDirectoryAtURL:directory
                       includingPropertiesForKeys:
                           @[NSURLContentModificationDateKey]
                                          options:0 error:NULL]) {
                    NSString *name = entry.lastPathComponent;
                    if (!LCNPIsSelfModuleName(name) ||
                        [name hasSuffix:@".disabled"]) {
                        continue;
                    }
                    NSDate *date = nil;
                    [entry getResourceValue:&date
                                     forKey:NSURLContentModificationDateKey
                                      error:NULL];
                    BOOL prefer = hostCopy == nil ||
                        [sub isEqualToString:@"UIAddOns"];
                    if (prefer &&
                        (hostCopyDate == nil || date == nil ||
                         [date compare:hostCopyDate] != NSOrderedAscending ||
                         [sub isEqualToString:@"UIAddOns"])) {
                        hostCopy = entry;
                        hostCopyDate = date;
                    }
                }
            }
        }
        if (hostCopy == nil) return;
        // 记账按插件版本号，不比文件哈希：LC 每启动给副本重签，
        // 签名后哈希/修改时间都变，比哈希会每启动判定需更新、
        // 反复拷贝触发重载循环（#242 实锤）。同版本 global 副本
        // 存在就不重拷；升版才重新同步。
        NSString *hashKey = [LCNPDefaultsPrefix
            stringByAppendingString:@"globalSync.version"];
        NSUserDefaults *defaults = [LCNPEnv pluginDefaults];
        BOOL recorded = [[defaults stringForKey:hashKey]
            isEqualToString:LCNPVersion];
        BOOL copied = NO;
        for (NSURL *root in directories) {
            NSURL *global = [root URLByAppendingPathComponent:@"global"
                                                  isDirectory:YES];
            [fileManager createDirectoryAtURL:global
                  withIntermediateDirectories:YES
                                   attributes:nil error:NULL];
            NSURL *target = [global URLByAppendingPathComponent:
                @"LC-iOSNative.dylib"];
            for (NSURL *entry in [fileManager
                     contentsOfDirectoryAtURL:global
                   includingPropertiesForKeys:nil
                                      options:0 error:NULL]) {
                if (LCNPIsSelfModuleName(entry.lastPathComponent) &&
                    ![entry.lastPathComponent
                        isEqualToString:@"LC-iOSNative.dylib"]) {
                    [fileManager removeItemAtURL:entry error:NULL];
                }
            }
            if (recorded &&
                [fileManager fileExistsAtPath:target.path]) {
                continue;
            }
            NSURL *temporary = [global URLByAppendingPathComponent:
                @"LC-iOSNative.dylib.syncing"];
            [fileManager removeItemAtURL:temporary error:NULL];
            if (![fileManager copyItemAtURL:hostCopy
                                      toURL:temporary error:NULL]) {
                continue;
            }
            [fileManager removeItemAtURL:target error:NULL];
            if ([fileManager moveItemAtURL:temporary
                                     toURL:target error:NULL]) {
                copied = YES;
            } else {
                [fileManager removeItemAtURL:temporary error:NULL];
            }
        }
        if (copied || recorded) {
            [defaults setObject:LCNPVersion forKey:hashKey];
            [defaults synchronize];
        }
        [LCNPLog breadcrumb:[NSString stringWithFormat:
            @"单任务悬浮球 global 同步 %@",
            copied ? @"已更新副本" : @"副本已是当前版"]];
        } @finally {
            @synchronized ([LCNPModulesViewController class]) {
                globalSyncInFlight = NO;
            }
        }
    } @catch (NSException *exception) {
        @synchronized ([LCNPModulesViewController class]) {
            globalSyncInFlight = NO;
        }
    }
}

- (NSArray<NSString *> *)performSyncModuleMirrors {
    NSMutableArray<NSString *> *failed = [NSMutableArray array];
    @try {
        NSArray<NSURL *> *directories = [self tweakDirectoryURLs];
        if (directories.count == 0) return failed;
        NSFileManager *fileManager = [NSFileManager defaultManager];
        for (NSURL *directory in directories) {
            [fileManager createDirectoryAtURL:directory
                  withIntermediateDirectories:YES attributes:nil error:NULL];
        }
        // 先清本插件带版本/不带版本别名，再走普通镜像；否则手动
        // 改名后另一目录旧名会被当陌生模块认回来，两份都启用。
        if (![self dedupeSelfModuleAliasesInDirectories:directories
                                          forcedEnabled:nil]) {
            [failed addObject:@"LC-iOSNative.dylib"];
        }
        if (directories.count < 2) {
            [self syncSelfPluginToGlobalFolders:directories];
            return failed;
        }
        NSURL *nativeDirectory = directories.firstObject;
        NSURL *sharedDirectory = directories[1];
        // baseName -> 实际文件名（含 .disabled 后缀区分启停）；
        // 应用组同名启停两份都在时全记下，同步后只留原生那份状态。
        NSMutableDictionary<NSString *, NSString *> *nativeByBase =
            [NSMutableDictionary dictionary];
        NSMutableDictionary<NSString *, NSMutableArray<NSString *> *>
            *sharedByBase = [NSMutableDictionary dictionary];
        for (NSUInteger index = 0; index < 2; index++) {
            NSArray<NSURL *> *entries = [fileManager
                contentsOfDirectoryAtURL:directories[index]
              includingPropertiesForKeys:nil
                                 options:0 error:NULL];
            for (NSURL *entry in entries) {
                NSString *name = entry.lastPathComponent;
                if ([name hasPrefix:@".lc-sign-"] ||
                    [name hasPrefix:@".lc-sync-"]) continue;
                NSString *base = [name hasSuffix:@".disabled"]
                    ? [name substringToIndex:
                        name.length - @".disabled".length] : name;
                NSString *lowerBase = base.lowercaseString;
                if ([base isEqualToString:@"TweakLoader.dylib"] ||
                    (![lowerBase hasSuffix:@".dylib"] &&
                     ![lowerBase hasSuffix:@".framework"])) {
                    continue;
                }
                if (index == 0) {
                    // 原生同名启停两份都在时以启用份为准，
                    // 与列表显示口径一致，不随枚举顺序飘。
                    NSString *existing = nativeByBase[base];
                    if (existing == nil ||
                        ([existing hasSuffix:@".disabled"] &&
                         ![name hasSuffix:@".disabled"])) {
                        nativeByBase[base] = name;
                    }
                } else {
                    NSMutableArray<NSString *> *names = sharedByBase[base];
                    if (names == nil) {
                        names = [NSMutableArray array];
                        sharedByBase[base] = names;
                    }
                    if (![names containsObject:name]) {
                        [names addObject:name];
                    }
                }
            }
        }
        // 只遍历原生目录已有的模块。sharedByBase 仅用于判断应用组
        // 副本是否缺失/启停状态是否一致，绝不反向复制陌生模块。
        for (NSString *base in nativeByBase) {
            NSString *nativeName = nativeByBase[base];
            NSArray<NSString *> *sharedNames = sharedByBase[base] ?: @[];
            NSString *sharedName =
                [sharedNames containsObject:nativeName]
                    ? nativeName : sharedNames.firstObject;
            NSURL *source =
                [nativeDirectory URLByAppendingPathComponent:nativeName];
            // 同步期间原生那份被删/改名：跳过不报失败，
            // 新状态由后续同步对齐。
            if (![fileManager fileExistsAtPath:source.path]) continue;
            BOOL equal = sharedName != nil &&
                [nativeName isEqualToString:sharedName] &&
                [self moduleContentEqualAtURL:source
                                       andURL:[sharedDirectory
                    URLByAppendingPathComponent:sharedName]];
            if (!equal) {
                // 双向对齐：应用组缺失/启停不一致以原生为准补齐；
                // 两边同名但内容不一致时较新那份为准（共享客体
                // 签名只改应用组，单向覆盖会把新版盖回旧版）。
                BOOL sharedNewer = NO;
                NSURL *sharedURL = sharedName != nil
                    ? [sharedDirectory
                        URLByAppendingPathComponent:sharedName] : nil;
                if (sharedURL != nil &&
                    [nativeName isEqualToString:sharedName]) {
                    NSDate *nativeDate = [fileManager
                        attributesOfItemAtPath:source.path
                                         error:NULL]
                        [NSFileModificationDate];
                    NSDate *sharedDate = [fileManager
                        attributesOfItemAtPath:sharedURL.path
                                         error:NULL]
                        [NSFileModificationDate];
                    sharedNewer = sharedDate != nil &&
                        nativeDate != nil &&
                        [sharedDate compare:nativeDate] ==
                            NSOrderedDescending;
                }
                BOOL synced = sharedNewer
                    ? [self replaceModuleMirrorFromURL:sharedURL
                                           toDirectory:nativeDirectory
                                                  name:nativeName
                                               oldName:nil]
                    : [self replaceModuleMirrorFromURL:source
                                           toDirectory:sharedDirectory
                                                  name:nativeName
                                               oldName:sharedName];
                if (!synced) {
                    [failed addObject:base];
                    continue;
                }
            }
            // 以原生为准应用组只留一份：清掉同名另一启停状态的
            // 残留副本（并发开关或旧残留），免得停用的模块在
            // 共享客体里还被加载。
            for (NSString *extraName in sharedNames) {
                if ([extraName isEqualToString:nativeName] ||
                    [extraName isEqualToString:sharedName]) {
                    continue;
                }
                NSURL *extra = [sharedDirectory
                    URLByAppendingPathComponent:extraName];
                if ([fileManager fileExistsAtPath:extra.path] &&
                    ![fileManager removeItemAtURL:extra error:NULL] &&
                    ![failed containsObject:base]) {
                    [failed addObject:base];
                }
            }
        }
        // 应用组独有、原生没有的普通模块：原生目录为准，清理
        // 应用组残留（启用/停用两份都删），不补回原生目录。
        // 本插件已由上面的别名去重回补双目录；去重失败时也保留
        // 应用组那份作恢复备份，绝不在这里删掉。
        for (NSString *base in sharedByBase) {
            if (nativeByBase[base] != nil ||
                LCNPIsSelfModuleName(base)) {
                continue;
            }
            // 同步期间原生目录又出现同名模块（手动放回/重新导入）：
            // 这份应用组副本不再是残留，留给下一轮按原生对齐。
            BOOL nativeReappeared = NO;
            for (NSString *candidate in @[base,
                    [base stringByAppendingString:@".disabled"]]) {
                NSURL *nativeCopy = [nativeDirectory
                    URLByAppendingPathComponent:candidate];
                if ([fileManager fileExistsAtPath:nativeCopy.path]) {
                    nativeReappeared = YES;
                    break;
                }
            }
            if (nativeReappeared) continue;
            for (NSString *sharedName in sharedByBase[base]) {
                NSURL *residue = [sharedDirectory
                    URLByAppendingPathComponent:sharedName];
                if ([fileManager fileExistsAtPath:residue.path] &&
                    ![fileManager removeItemAtURL:residue error:NULL] &&
                    ![failed containsObject:base]) {
                    [failed addObject:base];
                }
            }
        }
        // 文件夹双目录同步（此前完全跳过）：缺边补齐、启停
        // 对齐、内容递归对齐，失败的进 failed 上报。
        [self syncModuleFoldersNativeDirectory:nativeDirectory
                              sharedDirectory:sharedDirectory
                                         failed:failed];
        [self syncSelfPluginToGlobalFolders:directories];
    } @catch (NSException *exception) {
    }
    return failed;
}


/// 文件夹内容双目录对齐（递归）：同一相对路径两边都要有、
/// 启停状态一致、内容取较新一份。原生一边有就以原生启停
/// 为准（原生页开关只改 Documents），原生没有、应用组独有
/// 的按应用组状态补回原生，绝不删任何一边独有的内容。
/// 文件夹此前完全不走镜像同步：一边建的文件夹另一边没有、
/// 一边关了另一边还开着，开关看着没反应、共享客体照样加载。
- (BOOL)alignModuleFolderContentsNativeURL:(NSURL *)nativeURL
                                sharedURL:(NSURL *)sharedURL {
    NSFileManager *fileManager = [NSFileManager defaultManager];
    BOOL ok = YES;
    for (NSURL *directory in @[nativeURL, sharedURL]) {
        if (![fileManager createDirectoryAtURL:directory
                   withIntermediateDirectories:YES
                                    attributes:nil error:NULL] &&
            ![fileManager fileExistsAtPath:directory.path]) {
            ok = NO;
        }
    }
    if (!ok) return NO;
    // base -> 实际名（同名启停两份都在时先记启用份，停用份
    // 在下面合并后清掉，不让两份并存把状态搅乱）。
    NSMutableDictionary<NSString *, NSString *> *nativeByBase =
        [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSString *> *sharedByBase =
        [NSMutableDictionary dictionary];
    NSArray<NSMutableDictionary *> *maps = @[nativeByBase, sharedByBase];
    NSArray<NSURL *> *directories = @[nativeURL, sharedURL];
    for (NSUInteger index = 0; index < 2; index++) {
        NSArray<NSURL *> *entries = [fileManager
            contentsOfDirectoryAtURL:directories[index]
          includingPropertiesForKeys:nil options:0 error:NULL];
        for (NSURL *entry in entries) {
            NSString *name = entry.lastPathComponent;
            if ([name hasPrefix:@".lc-sign-"] ||
                [name hasPrefix:@".lc-sync-"]) continue;
            NSString *base = LCNPModuleBaseName(name);
            NSString *existing = maps[index][base];
            if (existing == nil ||
                ([existing hasSuffix:@".disabled"] &&
                 ![name hasSuffix:@".disabled"])) {
                maps[index][base] = name;
            }
        }
    }
    // 原生为准：应用组独有、原生没有的是已删残留，清理不补回
    // （此前取并集补回，模块删了重开 LC 又有了）。同边启停两份
    // 合并（同父目录）时仍取并集，不误删内容。
    BOOL sameParent = [[nativeURL URLByDeletingLastPathComponent].path
        isEqualToString:
            [sharedURL URLByDeletingLastPathComponent].path];
    for (NSString *base in sameParent ? @[] : sharedByBase) {
        if (nativeByBase[base] != nil ||
            LCNPIsSelfModuleName(base)) continue;
        NSURL *residue = [sharedURL
            URLByAppendingPathComponent:sharedByBase[base]];
        if ([fileManager fileExistsAtPath:residue.path] &&
            ![fileManager removeItemAtURL:residue error:NULL]) {
            ok = NO;
        }
        // 同名另一启停残留一并清。
        NSString *otherName = [sharedByBase[base]
            hasSuffix:@".disabled"] ? base
            : [base stringByAppendingString:@".disabled"];
        NSURL *other = [sharedURL
            URLByAppendingPathComponent:otherName];
        if ([fileManager fileExistsAtPath:other.path]) {
            [fileManager removeItemAtURL:other error:NULL];
        }
    }
    NSMutableSet<NSString *> *bases =
        [NSMutableSet setWithArray:nativeByBase.allKeys];
    if (sameParent) [bases addObjectsFromArray:sharedByBase.allKeys];
    for (NSString *base in bases) {
        NSString *nativeName = nativeByBase[base];
        NSString *sharedName = sharedByBase[base];
        BOOL targetEnabled = nativeName != nil
            ? ![nativeName hasSuffix:@".disabled"]
            : ![sharedName hasSuffix:@".disabled"];
        NSString *targetName = targetEnabled
            ? base : [base stringByAppendingString:@".disabled"];
        // 先把两边各自的同名另一启停残留并入目标名再清掉。
        for (NSUInteger index = 0; index < 2; index++) {
            NSString *wrongName = targetEnabled
                ? [base stringByAppendingString:@".disabled"] : base;
            NSURL *wrong = [directories[index]
                URLByAppendingPathComponent:wrongName];
            NSURL *target = [directories[index]
                URLByAppendingPathComponent:targetName];
            BOOL wrongIsDirectory = NO;
            if (![fileManager fileExistsAtPath:wrong.path
                                   isDirectory:&wrongIsDirectory]) {
                continue;
            }
            if (![fileManager fileExistsAtPath:target.path]) {
                if (![fileManager moveItemAtURL:wrong toURL:target
                                          error:NULL]) {
                    ok = NO;
                }
                continue;
            }
            // 两份并存：文件夹把残留内容并进目标份后删残留；
            // 文件/framework 以目标状态那份为准删残留。
            BOOL targetIsDirectory = NO;
            [fileManager fileExistsAtPath:target.path
                              isDirectory:&targetIsDirectory];
            if (wrongIsDirectory && targetIsDirectory &&
                ![base.lowercaseString hasSuffix:@".framework"]) {
                if (![self alignModuleFolderContentsNativeURL:target
                                                    sharedURL:wrong]) {
                    ok = NO;
                    continue;
                }
            }
            if (![fileManager removeItemAtURL:wrong error:NULL]) {
                ok = NO;
            }
        }
        NSURL *nativeTarget =
            [nativeURL URLByAppendingPathComponent:targetName];
        NSURL *sharedTarget =
            [sharedURL URLByAppendingPathComponent:targetName];
        BOOL nativeExists =
            [fileManager fileExistsAtPath:nativeTarget.path];
        BOOL sharedExists =
            [fileManager fileExistsAtPath:sharedTarget.path];
        if (!nativeExists && !sharedExists) { ok = NO; continue; }
        if (!nativeExists || !sharedExists) {
            NSURL *source = nativeExists ? nativeTarget : sharedTarget;
            NSURL *destinationDirectory =
                nativeExists ? sharedURL : nativeURL;
            if (![self replaceModuleMirrorFromURL:source
                                      toDirectory:destinationDirectory
                                             name:targetName
                                          oldName:nil]) {
                ok = NO;
                continue;
            }
            nativeExists = sharedExists = YES;
        }
        BOOL nativeIsDirectory = NO, sharedIsDirectory = NO;
        [fileManager fileExistsAtPath:nativeTarget.path
                          isDirectory:&nativeIsDirectory];
        [fileManager fileExistsAtPath:sharedTarget.path
                          isDirectory:&sharedIsDirectory];
        if (nativeIsDirectory != sharedIsDirectory) { ok = NO; continue; }
        if (nativeIsDirectory &&
            ![base.lowercaseString hasSuffix:@".framework"]) {
            if (![self alignModuleFolderContentsNativeURL:nativeTarget
                                                sharedURL:sharedTarget]) {
                ok = NO;
            }
            continue;
        }
        if (![self moduleContentEqualAtURL:nativeTarget
                                    andURL:sharedTarget]) {
            NSDate *nativeDate = [fileManager
                attributesOfItemAtPath:nativeTarget.path error:NULL]
                [NSFileModificationDate];
            NSDate *sharedDate = [fileManager
                attributesOfItemAtPath:sharedTarget.path error:NULL]
                [NSFileModificationDate];
            BOOL sharedNewer = sharedDate != nil && nativeDate != nil &&
                [sharedDate compare:nativeDate] == NSOrderedDescending;
            BOOL synced = sharedNewer
                ? [self replaceModuleMirrorFromURL:sharedTarget
                                       toDirectory:nativeURL
                                              name:targetName oldName:nil]
                : [self replaceModuleMirrorFromURL:nativeTarget
                                       toDirectory:sharedURL
                                              name:targetName oldName:nil];
            if (!synced) ok = NO;
        }
    }
    return ok;
}

/// 根目录文件夹同步：双目录文件夹集合取并集，缺哪边补哪边、
/// 启停以原生为准对齐、内容递归对齐。只处理文件夹，顶层
/// 模块文件仍走 performSyncModuleMirrors 的原生为准口径。
- (BOOL)syncModuleFoldersNativeDirectory:(NSURL *)nativeDirectory
                        sharedDirectory:(NSURL *)sharedDirectory
                                   failed:(NSMutableArray<NSString *> *)failed {
    NSFileManager *fileManager = [NSFileManager defaultManager];
    NSMutableSet<NSString *> *bases = [NSMutableSet set];
    NSMutableSet<NSString *> *sharedOnlyBases = [NSMutableSet set];
    NSUInteger directoryIndex = 0;
    for (NSURL *directory in @[nativeDirectory, sharedDirectory]) {
        NSArray<NSURL *> *entries = [fileManager
            contentsOfDirectoryAtURL:directory
          includingPropertiesForKeys:@[NSURLIsDirectoryKey]
                             options:0 error:NULL];
        for (NSURL *entry in entries) {
            NSString *name = entry.lastPathComponent;
            if ([name hasPrefix:@".lc-sign-"] ||
                [name hasPrefix:@".lc-sync-"]) continue;
            NSNumber *isDirectory = nil;
            [entry getResourceValue:&isDirectory
                             forKey:NSURLIsDirectoryKey error:NULL];
            NSString *base = LCNPModuleBaseName(name);
            if ([isDirectory boolValue] &&
                ![base.lowercaseString hasSuffix:@".framework"]) {
                if (directoryIndex == 0) {
                    [bases addObject:base];
                } else {
                    [sharedOnlyBases addObject:base];
                }
            }
        }
        directoryIndex += 1;
    }
    BOOL ok = YES;
    // 应用组独有文件夹是原生已删残留：清理不补回（此前取并集
    // 补回，文件夹/模块删了重开又有了）。UIAddOns 等原生有
    // 的文件夹不受影响。
    [sharedOnlyBases minusSet:bases];
    for (NSString *base in sharedOnlyBases) {
        for (NSString *candidate in @[base,
                [base stringByAppendingString:@".disabled"]]) {
            NSURL *residue = [sharedDirectory
                URLByAppendingPathComponent:candidate];
            if ([fileManager fileExistsAtPath:residue.path] &&
                ![fileManager removeItemAtURL:residue error:NULL]) {
                ok = NO;
                if (![failed containsObject:base]) {
                    [failed addObject:base];
                }
            }
        }
    }
    for (NSString *base in bases) {
        // 复用内容对齐的单项口径：把两根目录当父目录对齐这个
        // 文件夹本身（状态/缺失/内容），其余顶层文件不碰——
        // 这里只借 align 处理同名文件夹，做法是临时只对齐该项：
        // 先定目标状态（原生有以原生为准），两边改名/补齐，
        // 再递归对齐内容。
        NSString *nativeName = nil, *sharedName = nil;
        for (NSString *candidate in @[base,
                [base stringByAppendingString:@".disabled"]]) {
            if (nativeName == nil &&
                [fileManager fileExistsAtPath:
                    [nativeDirectory URLByAppendingPathComponent:candidate].path]) {
                nativeName = candidate;
            }
            if (sharedName == nil &&
                [fileManager fileExistsAtPath:
                    [sharedDirectory URLByAppendingPathComponent:candidate].path]) {
                sharedName = candidate;
            }
        }
        if (nativeName == nil && sharedName == nil) continue;
        BOOL targetEnabled = nativeName != nil
            ? ![nativeName hasSuffix:@".disabled"]
            : ![sharedName hasSuffix:@".disabled"];
        NSString *targetName = targetEnabled
            ? base : [base stringByAppendingString:@".disabled"];
        BOOL folderOK = YES;
        NSArray<NSURL *> *directories = @[nativeDirectory, sharedDirectory];
        NSArray *names = @[nativeName ?: [NSNull null],
                           sharedName ?: [NSNull null]];
        for (NSUInteger index = 0; index < 2; index++) {
            id nameObject = names[index];
            if (![nameObject isKindOfClass:[NSString class]]) continue;
            NSString *name = nameObject;
            if ([name isEqualToString:targetName]) continue;
            NSURL *from = [directories[index]
                URLByAppendingPathComponent:name];
            NSURL *to = [directories[index]
                URLByAppendingPathComponent:targetName];
            if ([fileManager fileExistsAtPath:to.path]) {
                // 同边启停两份并存：内容并进目标份后删旧份。
                if (![self alignModuleFolderContentsNativeURL:to
                                                    sharedURL:from] ||
                    ![fileManager removeItemAtURL:from error:NULL]) {
                    folderOK = NO;
                }
            } else if (![fileManager moveItemAtURL:from toURL:to
                                             error:NULL]) {
                folderOK = NO;
            }
        }
        NSURL *nativeFolder =
            [nativeDirectory URLByAppendingPathComponent:targetName];
        NSURL *sharedFolder =
            [sharedDirectory URLByAppendingPathComponent:targetName];
        BOOL nativeExists =
            [fileManager fileExistsAtPath:nativeFolder.path];
        BOOL sharedExists =
            [fileManager fileExistsAtPath:sharedFolder.path];
        if (!nativeExists || !sharedExists) {
            NSURL *source = nativeExists ? nativeFolder : sharedFolder;
            NSURL *destinationDirectory =
                nativeExists ? sharedDirectory : nativeDirectory;
            if ((nativeExists || sharedExists) &&
                ![self replaceModuleMirrorFromURL:source
                                      toDirectory:destinationDirectory
                                             name:targetName oldName:nil]) {
                folderOK = NO;
            }
        }
        if (folderOK &&
            ![self alignModuleFolderContentsNativeURL:nativeFolder
                                            sharedURL:sharedFolder]) {
            folderOK = NO;
        }
        if (!folderOK) {
            ok = NO;
            if (![failed containsObject:base]) [failed addObject:base];
        }
    }
    return ok;
}

- (void)reloadModules {
    NSMutableArray<NSDictionary *> *modules = [NSMutableArray array];
    @try {
        NSFileManager *fileManager = [NSFileManager defaultManager];
        // 模块文件只认原生 Documents/Tweaks，与 LC 原生模块页一致。
        // 应用组独有、原生没有的普通模块不显示，同步时会清理残留，
        // 不会被补回来；本插件由同步回补原生目录后显示。文件夹仍
        // 双目录合并（共享/私有应用的模块文件夹可能只在一边）。
        // 启停/删除已显示模块时仍双目录一起处理。
        // 开关只认原生文件启停（下次打开 LC 是否加载），不认当前进程
        // 是否已加载——已加载的关掉后本次运行还在，但开关必须显示关，
        // 否则点了关又弹回开、像没关掉。
        NSMutableDictionary<NSString *, NSMutableDictionary *> *byName =
            [NSMutableDictionary dictionary];
        NSArray<NSURL *> *directories = [self tweakDirectoryURLs];
        for (NSUInteger directoryIndex = 0;
             directoryIndex < directories.count; directoryIndex++) {
            NSURL *directory = directories[directoryIndex];
            NSArray<NSURL *> *entries = [fileManager
                contentsOfDirectoryAtURL:directory
              includingPropertiesForKeys:@[NSURLFileSizeKey, NSURLIsDirectoryKey]
                                 options:0
                                   error:NULL];
            for (NSURL *entry in entries) {
                NSString *name = entry.lastPathComponent;
                if ([name hasPrefix:@".lc-sign-"] ||
                    [name hasPrefix:@".lc-sync-"]) continue;
                BOOL disabled = [name hasSuffix:@".disabled"];
                NSString *baseName = disabled
                    ? [name substringToIndex:name.length - @".disabled".length]
                    : name;
                NSNumber *isDirectory = nil;
                [entry getResourceValue:&isDirectory
                                 forKey:NSURLIsDirectoryKey error:NULL];
                BOOL isFolder = [isDirectory boolValue] &&
                    ![baseName.lowercaseString hasSuffix:@".framework"];
                // 根页应用组只合并文件夹，模块文件以原生目录为准；
                // 文件夹子页双目录都显示（文件夹可能只在一边，
                // 只认原生会进文件夹看到空列表），同名去重合并。
                if (directoryIndex > 0 && !isFolder &&
                    self.folderComponents.count == 0) continue;
                if (!isFolder &&
                    ![baseName.lowercaseString hasSuffix:@".dylib"] &&
                    ![baseName.lowercaseString hasSuffix:@".framework"]) {
                    continue;
                }
                NSNumber *size = nil;
                [entry getResourceValue:&size forKey:NSURLFileSizeKey error:NULL];
                NSString *identityKey = LCNPModuleIdentityKey(baseName);
                NSMutableDictionary *existing = byName[identityKey];
                if (existing == nil) {
                    NSMutableDictionary *module = [@{
                        @"name": baseName,
                        @"path": entry.path ?: @"",
                        @"size": size ?: @0,
                        @"enabled": @(!disabled),
                        @"isFolder": @(isFolder),
                        @"signed": @(LCNPModuleSigned(entry.path ?: @"",
                                                       isFolder)),
                    } mutableCopy];
                    byName[identityKey] = module;
                    [modules addObject:module];
                } else {
                    BOOL wasEnabled = [existing[@"enabled"] boolValue];
                    existing[@"enabled"] = @(wasEnabled || !disabled);
                    // 启用副本优先作代表；同启停时本插件不带版本名
                    // 优先（手动改名后的名字），路径/大小/签名跟它走。
                    BOOL preferPlain = LCNPIsSelfModuleName(baseName) &&
                        [baseName isEqualToString:@"LC-iOSNative.dylib"] &&
                        ![existing[@"name"]
                            isEqualToString:@"LC-iOSNative.dylib"] &&
                        (!disabled == wasEnabled);
                    if ((!disabled && !wasEnabled) || preferPlain) {
                        existing[@"name"] = baseName;
                        existing[@"path"] = entry.path ?: @"";
                        existing[@"size"] = size ?: @0;
                        existing[@"isFolder"] = @(isFolder);
                        existing[@"signed"] =
                            @(LCNPModuleSigned(entry.path ?: @"", isFolder));
                    }
                }
            }
        }
        [modules sortUsingComparator:^NSComparisonResult(NSDictionary *left,
                                                         NSDictionary *right) {
            return [left[@"name"] localizedStandardCompare:right[@"name"]];
        }];
    } @catch (NSException *exception) {
        // 读不到给空状态。
    }
    self.modules = modules;
    [self.tableView reloadData];
}


- (NSString *)tableView:(UITableView *)tableView
titleForHeaderInSection:(NSInteger)section {
    return nil;
}

- (NSString *)tableView:(UITableView *)tableView
titleForFooterInSection:(NSInteger)section {
    if (self.modules.count == 0) {
        return self.folderComponents.count > 0
            ? @"文件夹是空的。点右上角 + 导入模块到此文件夹。"
            : @"没读到 Tweaks 目录里的模块。点右上角 + 导入模块，或回 LC 原生模块页导入。";
    }
    if (self.folderComponents.count > 0) {
        return @"此文件夹里的模块只会加载到指定使用此文件夹的 App 中。";
    }
    return @"这是全局文件夹，这里的全部模块会被加载到所有 App 中。要为 App 单独加载模块，请新建文件夹。";
}

- (NSInteger)tableView:(UITableView *)tableView
 numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)self.modules.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    // 照 LC 原生模块行：行首绿色「已签名」徽标（未签名灰色「未签名」），
    // 蓝色类型图标，名称可换行，右侧开关；文件夹带 > 和开关，
    // TweakLoader 无开关。停用的整行变淡。
    static NSString *const reuseID = @"LCNPModuleCell";
    UITableViewCell *cell =
        [tableView dequeueReusableCellWithIdentifier:reuseID];
    if (cell == nil) {
        cell = [[UITableViewCell alloc]
            initWithStyle:UITableViewCellStyleDefault
          reuseIdentifier:reuseID];
        UIView *content = cell.contentView;
        UIImageView *badgeIcon = [[UIImageView alloc] init];
        badgeIcon.tag = 1;
        badgeIcon.contentMode = UIViewContentModeScaleAspectFit;
        badgeIcon.translatesAutoresizingMaskIntoConstraints = NO;
        UILabel *badgeLabel = [[UILabel alloc] init];
        badgeLabel.tag = 2;
        badgeLabel.font = [UIFont systemFontOfSize:13.0];
        badgeLabel.translatesAutoresizingMaskIntoConstraints = NO;
        UIImageView *typeIcon = [[UIImageView alloc] init];
        typeIcon.tag = 3;
        typeIcon.contentMode = UIViewContentModeScaleAspectFit;
        typeIcon.translatesAutoresizingMaskIntoConstraints = NO;
        UILabel *nameLabel = [[UILabel alloc] init];
        nameLabel.tag = 4;
        nameLabel.font = [UIFont systemFontOfSize:17.0];
        nameLabel.numberOfLines = 0;
        nameLabel.translatesAutoresizingMaskIntoConstraints = NO;
        UIImageView *chevron = [[UIImageView alloc] init];
        chevron.tag = 5;
        chevron.image = [UIImage systemImageNamed:@"chevron.forward"];
        chevron.tintColor = [UIColor tertiaryLabelColor];
        chevron.contentMode = UIViewContentModeScaleAspectFit;
        chevron.translatesAutoresizingMaskIntoConstraints = NO;
        [content addSubview:badgeIcon];
        [content addSubview:badgeLabel];
        [content addSubview:typeIcon];
        [content addSubview:nameLabel];
        [content addSubview:chevron];
        [NSLayoutConstraint activateConstraints:@[
            [badgeIcon.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:16.0],
            [badgeIcon.centerYAnchor constraintEqualToAnchor:content.centerYAnchor],
            [badgeIcon.widthAnchor constraintEqualToConstant:22.0],
            [badgeIcon.heightAnchor constraintEqualToConstant:22.0],
            [badgeLabel.leadingAnchor constraintEqualToAnchor:badgeIcon.trailingAnchor constant:4.0],
            [badgeLabel.centerYAnchor constraintEqualToAnchor:content.centerYAnchor],
            [badgeLabel.widthAnchor constraintEqualToConstant:44.0],
            [typeIcon.leadingAnchor constraintEqualToAnchor:badgeLabel.trailingAnchor constant:10.0],
            [typeIcon.centerYAnchor constraintEqualToAnchor:content.centerYAnchor],
            [typeIcon.widthAnchor constraintEqualToConstant:26.0],
            [typeIcon.heightAnchor constraintEqualToConstant:26.0],
            [nameLabel.leadingAnchor constraintEqualToAnchor:typeIcon.trailingAnchor constant:10.0],
            [nameLabel.topAnchor constraintGreaterThanOrEqualToAnchor:content.topAnchor constant:10.0],
            [nameLabel.bottomAnchor constraintLessThanOrEqualToAnchor:content.bottomAnchor constant:-10.0],
            [nameLabel.centerYAnchor constraintEqualToAnchor:content.centerYAnchor],
            [chevron.leadingAnchor constraintEqualToAnchor:nameLabel.trailingAnchor constant:6.0],
            [chevron.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-8.0],
            [chevron.centerYAnchor constraintEqualToAnchor:content.centerYAnchor],
            [chevron.widthAnchor constraintEqualToConstant:12.0],
            [chevron.heightAnchor constraintEqualToConstant:18.0],
        ]];
    }
    NSDictionary *module = self.modules[indexPath.row];
    BOOL enabled = [module[@"enabled"] boolValue];
    BOOL isFolder = [module[@"isFolder"] boolValue];
    BOOL signedModule = [module[@"signed"] boolValue];
    BOOL isLoader = [module[@"name"] isEqualToString:@"TweakLoader.dylib"];
    cell.textLabel.text = nil;
    cell.detailTextLabel.text = nil;
    cell.accessoryType = UITableViewCellAccessoryNone;
    UIImageView *badgeIcon = [cell.contentView viewWithTag:1];
    UILabel *badgeLabel = [cell.contentView viewWithTag:2];
    UIImageView *typeIcon = [cell.contentView viewWithTag:3];
    UILabel *nameLabel = [cell.contentView viewWithTag:4];
    UIImageView *chevron = [cell.contentView viewWithTag:5];
    badgeIcon.image = [UIImage systemImageNamed:
        signedModule ? @"checkmark.seal.fill" : @"xmark.seal.fill"];
    badgeIcon.tintColor = signedModule ? [UIColor systemGreenColor]
                                       : [UIColor systemGrayColor];
    badgeLabel.text = signedModule ? @"已签名" : @"未签名";
    badgeLabel.textColor = signedModule ? [UIColor systemGreenColor]
                                        : [UIColor systemGrayColor];
    typeIcon.image = [UIImage systemImageNamed:
        isFolder ? @"folder.fill" : @"building.columns.fill"];
    typeIcon.tintColor = [UIColor systemBlueColor];
    nameLabel.text = module[@"name"];
    nameLabel.textColor = [UIColor labelColor];
    chevron.hidden = !isFolder;
    cell.contentView.alpha = enabled ? 1.0 : 0.4;
    cell.selectionStyle = isFolder ? UITableViewCellSelectionStyleDefault
                                   : UITableViewCellSelectionStyleNone;
    if (isLoader) {
        cell.accessoryView = nil;
    } else {
        UISwitch *toggle = [[UISwitch alloc] initWithFrame:CGRectZero];
        toggle.tag = indexPath.row;
        toggle.on = enabled;
        [toggle addTarget:self
                   action:@selector(handleModuleSwitch:)
         forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = toggle;
    }
    return cell;
}

- (void)tableView:(UITableView *)tableView
didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.row < (NSInteger)self.modules.count &&
        [self.modules[indexPath.row][@"isFolder"] boolValue]) {
        // 点文件夹照 LC 原生推入文件夹子页（同类页面、相对路径
        // 加一级），里面可启停/删除/导入/签名/再进子文件夹；
        // 关闭/启用文件夹本身用行右开关，不触发行选中跳转。
        NSDictionary *folder = self.modules[indexPath.row];
        NSString *name = folder[@"name"];
        if (name.length == 0 || [name containsString:@"/"] ||
            self.navigationController == nil) {
            return;
        }
        LCNPModulesViewController *subpage =
            [[LCNPModulesViewController alloc] init];
        subpage.folderComponents =
            [(self.folderComponents ?: @[]) arrayByAddingObject:name];
        [self.navigationController pushViewController:subpage
                                             animated:YES];
    }
}

// 左滑删除照 LC 原版 List.onDelete：红色「删除」，点下直接删
// （无确认框，删自己也一样；双目录副本一起删），文件夹整目录删。
// TweakLoader.dylib 原版 onDelete 其实也能删，但它是 LC 加载器、
// 删了全部插件失效，这里按要求不可删（不给左滑）。
- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView
    trailingSwipeActionsConfigurationForRowAtIndexPath:
        (NSIndexPath *)indexPath {
    if (indexPath.row >= (NSInteger)self.modules.count) return nil;
    NSDictionary *module = self.modules[indexPath.row];
    if ([module[@"name"] isEqualToString:@"TweakLoader.dylib"]) return nil;
    __weak typeof(self) weakSelf = self;
    UIContextualAction *delete = [UIContextualAction
        contextualActionWithStyle:UIContextualActionStyleDestructive
                            title:@"删除"
                          handler:^(UIContextualAction *action,
                                    UIView *sourceView,
                                    void (^completion)(BOOL)) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf == nil) { completion(NO); return; }
        // 不弹确认框，删自己也直接删；deleteModule 双目录一起删。
        completion([strongSelf deleteModule:module]);
    }];
    delete.image = [UIImage systemImageNamed:@"trash"];
    delete.backgroundColor = [UIColor systemRedColor];
    UISwipeActionsConfiguration *config =
        [UISwipeActionsConfiguration configurationWithActions:@[delete]];
    config.performsFirstActionWithFullSwipe = YES;
    return config;
}

- (BOOL)deleteModule:(NSDictionary *)module {
    @try {
        NSString *path = module[@"path"];
        if (path.length == 0 ||
            [module[@"name"] isEqualToString:@"TweakLoader.dylib"]) {
            return NO;
        }
        // 双目录同名副本一起删（启用/停用两种后缀），只删一份另一份
        // 还在、刷新又冒出来。
        NSFileManager *fileManager = [NSFileManager defaultManager];
        NSString *baseName = module[@"name"] ?: path.lastPathComponent;
        NSMutableArray<NSString *> *targets = [NSMutableArray array];
        for (NSURL *directory in [self tweakDirectoryURLs]) {
            if (LCNPIsSelfModuleName(baseName)) {
                // 本插件带版本/不带版本别名一起删，只删一份另一份
                // 会被同步认回来。
                NSArray<NSString *> *entries = [fileManager
                    contentsOfDirectoryAtPath:directory.path error:NULL];
                for (NSString *entry in entries) {
                    if (!LCNPIsSelfModuleName(entry)) continue;
                    NSString *candidatePath = [directory.path
                        stringByAppendingPathComponent:entry];
                    if (![targets containsObject:candidatePath]) {
                        [targets addObject:candidatePath];
                    }
                }
                continue;
            }
            for (NSString *candidate in @[baseName,
                    [baseName stringByAppendingString:@".disabled"]]) {
                NSString *candidatePath =
                    [directory.path stringByAppendingPathComponent:candidate];
                if ([fileManager fileExistsAtPath:candidatePath] &&
                    ![targets containsObject:candidatePath]) {
                    [targets addObject:candidatePath];
                }
            }
        }
        if (targets.count == 0 && path.length > 0) [targets addObject:path];
        NSError *error = nil;
        BOOL removed = targets.count > 0;
        for (NSString *target in targets) {
            NSError *removeError = nil;
            if (![fileManager removeItemAtPath:target error:&removeError]) {
                removed = NO;
                error = removeError;
            }
        }
        if (!removed) {
            // 部分删成功也要刷新，列表与磁盘对齐。
            [self reloadModules];
            LCNPShowAlert(self, @"删除失败",
                error.localizedDescription.length > 0
                    ? error.localizedDescription
                    : @"删不掉，请回 LC 原生模块页左滑删除。");
            return NO;
        }
        [self reloadModules];
        // 删完立刻同步清理另一边残留，防异步同步把已删模块
        // 又补回来、重开 LC 复活。
        [self syncModuleMirrorsAsyncWithCompletion:nil];
        return YES;
    } @catch (NSException *exception) {
        [self reloadModules];
        LCNPShowAlert(self, @"删除失败",
                      @"删不掉，请回 LC 原生模块页左滑删除。");
        return NO;
    }
}

- (void)handleModuleSwitch:(UISwitch *)sender {
    // 开关直接启停，不弹确认框（包括停用自己）。
    BOOL wantEnabled = sender.isOn;
    @try {
        if (sender.tag < 0 || sender.tag >= (NSInteger)self.modules.count) {
            [self reloadModules];
            return;
        }
        NSDictionary *module = self.modules[sender.tag];
        NSString *path = module[@"path"];
        if (path.length == 0) {
            sender.on = !wantEnabled;
            [self reloadModules];
            return;
        }
        if (LCNPIsSelfModuleName(module[@"name"])) {
            // 带版本/不带版本别名一起收成一份再启停，只改代表
            // 那份另一份还开着、同步又会认回来。
            BOOL done = [self
                dedupeSelfModuleAliasesInDirectories:
                    [self tweakDirectoryURLs]
                                       forcedEnabled:@(wantEnabled)];
            if (!done) {
                sender.on = !wantEnabled;
                LCNPShowAlert(self, @"改不了",
                              @"启用/停用没改成，请重试。");
                [self reloadModules];
                return;
            }
            [self syncModuleMirrorsAsyncWithCompletion:nil];
            sender.on = wantEnabled;
            [self reloadModules];
            return;
        }
        NSString *newPath = wantEnabled
            ? [path stringByDeletingPathExtension] // 去掉 .disabled
            : [path stringByAppendingString:@".disabled"];
        [self renameModuleAtPath:path toPath:newPath switch:sender];
    } @catch (NSException *exception) {
        sender.on = !wantEnabled;
        LCNPShowAlert(self, @"改不了", @"启用/停用时出错，请重试。");
        [self reloadModules];
    }
}

- (void)renameModuleAtPath:(NSString *)path
                    toPath:(NSString *)newPath
                    switch:(UISwitch *)sender {
    BOOL wantEnabled = ![newPath hasSuffix:@".disabled"];
    @try {
        // 同名模块可能在应用组与私有 Tweaks 各有一份（列表去重只露一行），
        // 两个目录一起改到目标状态。同一目录启/停两份并存时以启用份
        // 内容为准（与镜像同步口径一致）：启用时删停用份、保留启用份；
        // 停用时删旧停用份、把启用份改名顶上。绝不先删目标再改名，
        // 那样留下的会是相反状态那份内容、另一份被静默删掉。
        NSString *fileName = path.lastPathComponent;
        NSString *baseName = [fileName hasSuffix:@".disabled"]
            ? [fileName substringToIndex:fileName.length - @".disabled".length]
            : fileName;
        NSFileManager *fileManager = [NSFileManager defaultManager];
        BOOL anyHandled = NO;
        NSError *lastError = nil;
        for (NSURL *directory in [self tweakDirectoryURLs]) {
            NSString *enabledPath = [directory.path
                stringByAppendingPathComponent:baseName];
            NSString *disabledPath = [directory.path
                stringByAppendingPathComponent:
                    [baseName stringByAppendingString:@".disabled"]];
            BOOL hasEnabled =
                [fileManager fileExistsAtPath:enabledPath];
            BOOL hasDisabled =
                [fileManager fileExistsAtPath:disabledPath];
            if (!hasEnabled && !hasDisabled) continue;
            anyHandled = YES;
            NSError *error = nil;
            if (wantEnabled) {
                if (hasEnabled && hasDisabled) {
                    if (![fileManager removeItemAtPath:disabledPath
                                                 error:&error]) {
                        lastError = error;
                    }
                } else if (hasDisabled) {
                    if (![fileManager moveItemAtPath:disabledPath
                                              toPath:enabledPath
                                               error:&error]) {
                        lastError = error;
                    }
                }
            } else {
                if (hasEnabled && hasDisabled) {
                    if (![fileManager removeItemAtPath:disabledPath
                                                 error:&error] ||
                        ![fileManager moveItemAtPath:enabledPath
                                              toPath:disabledPath
                                               error:&error]) {
                        lastError = error;
                    }
                } else if (hasEnabled) {
                    if (![fileManager moveItemAtPath:enabledPath
                                              toPath:disabledPath
                                               error:&error]) {
                        lastError = error;
                    }
                }
            }
        }
        if (!anyHandled && path.length > 0 &&
            [fileManager fileExistsAtPath:path]) {
            NSError *error = nil;
            if ([fileManager moveItemAtPath:path toPath:newPath
                                      error:&error]) {
                anyHandled = YES;
            } else {
                lastError = error;
            }
        }
        // 缺边补齐：文件夹/模块只在一边时，只改那一边另一边
        // 没有副本，共享/私有客体加载状态对不齐、开关像没反应。
        // 把已落到目标状态的那份复制到缺失的目录（同目标名）。
        if (anyHandled && lastError == nil) {
            NSString *targetName = wantEnabled
                ? baseName
                : [baseName stringByAppendingString:@".disabled"];
            NSString *sourcePath = nil;
            for (NSURL *directory in [self tweakDirectoryURLs]) {
                NSString *candidate = [directory.path
                    stringByAppendingPathComponent:targetName];
                if ([fileManager fileExistsAtPath:candidate]) {
                    sourcePath = candidate;
                    break;
                }
            }
            if (sourcePath != nil) {
                for (NSURL *directory in [self tweakDirectoryURLs]) {
                    NSString *candidate = [directory.path
                        stringByAppendingPathComponent:targetName];
                    if ([fileManager fileExistsAtPath:candidate]) continue;
                    [fileManager createDirectoryAtPath:directory.path
                           withIntermediateDirectories:YES
                                            attributes:nil error:NULL];
                    NSError *copyError = nil;
                    if (![fileManager copyItemAtPath:sourcePath
                                              toPath:candidate
                                               error:&copyError]) {
                        lastError = copyError;
                    }
                }
            }
        }
        // 核实：每个目录目标状态都在、相反状态不再残留，才算
        // 真生效（此前只查相反状态，缺边也算成功）。
        BOOL verified = anyHandled && lastError == nil;
        for (NSURL *directory in [self tweakDirectoryURLs]) {
            NSString *targetName = wantEnabled
                ? baseName
                : [baseName stringByAppendingString:@".disabled"];
            NSString *targetPath =
                [directory.path stringByAppendingPathComponent:targetName];
            if (![fileManager fileExistsAtPath:targetPath]) verified = NO;
            NSString *wrongName = wantEnabled
                ? [baseName stringByAppendingString:@".disabled"] : baseName;
            NSString *wrongPath =
                [directory.path stringByAppendingPathComponent:wrongName];
            if ([fileManager fileExistsAtPath:wrongPath]) verified = NO;
        }
        if (!verified) {
            sender.on = !wantEnabled;
            LCNPShowAlert(self, @"改不了",
                          lastError.localizedDescription.length > 0
                              ? lastError.localizedDescription
                              : @"启用/停用没改成，请重试。");
            [self reloadModules];
            return;
        }
        // 双目录都落到目标状态；应用组副本缺失/残留由后台单向
        // 同步补齐清理（文件夹不镜像），不挡开关当下反馈。
        [self syncModuleMirrorsAsyncWithCompletion:nil];
        sender.on = wantEnabled;
        [self reloadModules];
    } @catch (NSException *exception) {
        sender.on = !wantEnabled;
        LCNPShowAlert(self, @"改不了", @"启用/停用时出错，请重试。");
        [self reloadModules];
    }
}

@end

#pragma mark - 应用设置（对照 LC 原生 LCAppSettingsView 全项）

// 原生项与 LCAppInfo.plist 键一一对应（查 research/lc-src LCAppSettingsView /
// LCAppModel / LCAppInfo）：数据（包文件名/备注/模块文件夹/共享私有转换）、
// 容器（列表/新建/外部/未使用 + 容器详情）、辅助进程/JIT/JIT脚本/32位模拟器、
// 锁定/隐藏、多任务三态、语言、修复四项、旋转锁定、隐藏LC/不注入/不加载
// TweakLoader、兼容模式、强制SDK、旧修复文件导入、强制重新签名、统计。
// 能写 plist/文件的直接接；共享私有转换涉及整包原子搬移，插件里不冒险，
// 如实标明回 LC 原生界面操作。

static NSURL *LCNPAppDataRootURL(LCNPAppModel *app) {
    @try {
        NSURL *apps = app.isFromPrivateDirectory
            ? [LCNPEnv privateApplicationsURL]
            : [LCNPEnv sharedApplicationsURL];
        if (apps == nil) return nil;
        return [[apps URLByDeletingLastPathComponent]
            URLByAppendingPathComponent:@"Data/Application" isDirectory:YES];
    } @catch (NSException *exception) {
        return nil;
    }
}

/// 容器文件夹名必须是单个路径分量：含 / 或为 ./.. 一律拒绝，
/// 防异常/被篡改的 LCContainers 记录指向容器外目录。
static BOOL LCNPIsSafeContainerFolderName(NSString *folder) {
    return folder.length > 0 &&
        ![folder containsString:@"/"] &&
        ![folder isEqualToString:@"."] &&
        ![folder isEqualToString:@".."];
}

static NSURL *LCNPContainerURL(LCNPAppModel *app, NSDictionary *container) {
    @try {
        NSData *bookmark = container[@"bookmarkData"];
        if ([bookmark isKindOfClass:[NSData class]] && bookmark.length > 0) {
            // 外部容器只认 bookmark 解析结果，解析不到不回落
            // 内部同名路径（那是另一个文件夹）。
            BOOL stale = NO;
            NSURL *resolved = [NSURL URLByResolvingBookmarkData:bookmark
                options:0 relativeToURL:nil bookmarkDataIsStale:&stale error:NULL];
            return resolved;
        }
        NSURL *root = LCNPAppDataRootURL(app);
        NSString *folder = LCNPStringFromObject(container[@"folderName"]);
        if (root == nil || !LCNPIsSafeContainerFolderName(folder)) {
            return nil;
        }
        NSURL *url = [root URLByAppendingPathComponent:folder
                                           isDirectory:YES];
        // 解析后路径必须仍在数据根目录内（符号链接等再兜一层）。
        NSString *rootPath = root.path.stringByStandardizingPath;
        NSString *urlPath = url.path.stringByStandardizingPath;
        if (![urlPath hasPrefix:[rootPath stringByAppendingString:@"/"]]) {
            return nil;
        }
        return url;
    } @catch (NSException *exception) {
        return nil;
    }
}

static NSMutableDictionary *LCNPReadPlistDict(NSURL *url) {
    @try {
        if (url == nil) return nil;
        NSDictionary *dict = [NSDictionary dictionaryWithContentsOfURL:url];
        return [dict isKindOfClass:[NSDictionary class]]
            ? [dict mutableCopy] : nil;
    } @catch (NSException *exception) {
        return nil;
    }
}

static BOOL LCNPWritePlistDict(NSDictionary *dict, NSURL *url) {
    @try {
        if (dict == nil || url == nil) return NO;
        [[NSFileManager defaultManager]
            createDirectoryAtURL:[url URLByDeletingLastPathComponent]
            withIntermediateDirectories:YES attributes:nil error:NULL];
        NSError *error = nil;
        NSData *data = [NSPropertyListSerialization
            dataWithPropertyList:dict
                          format:NSPropertyListBinaryFormat_v1_0
                         options:0 error:&error];
        return data.length > 0 && error == nil &&
            [data writeToURL:url atomically:YES];
    } @catch (NSException *exception) {
        return NO;
    }
}

/// 容器是否正被某个 LC 使用（宿主 LCSharedUtils，防御调用）。
static NSString *LCNPContainerInUseScheme(NSString *folderName) {
    @try {
        Class cls = NSClassFromString(@"LCSharedUtils");
        SEL sel = NSSelectorFromString(@"getContainerUsingLCSchemeWithFolderName:");
        if (!LCNPClassMethodSignatureMatches(cls, sel, "@@:@")) return nil;
        id result = ((id (*)(id, SEL, id))objc_msgSend)(cls, sel, folderName);
        return LCNPStringFromObject(result);
    } @catch (NSException *exception) {
        return nil;
    }
}

static NSInteger LCNPFreeKeychainGroupId(LCNPAppModel *app) {
    NSMutableSet<NSNumber *> *used = [NSMutableSet set];
    for (NSDictionary *container in [LCNPEnv containersForApp:app]) {
        NSURL *url = LCNPContainerURL(app, container);
        NSDictionary *info = LCNPReadPlistDict(
            [url URLByAppendingPathComponent:@"LCContainerInfo.plist"]);
        NSNumber *group = info[@"keychainGroupId"];
        if ([group isKindOfClass:[NSNumber class]]) [used addObject:group];
    }
    for (NSInteger i = 0; i < 128; i++) {
        if (![used containsObject:@(i)]) return i;
    }
    return -1;
}

static BOOL LCNPWriteContainerInfo(LCNPAppModel *app, NSDictionary *container,
                                   NSDictionary *changes) {
    NSURL *url = LCNPContainerURL(app, container);
    if (url == nil) return NO;
    NSURL *plistURL = [url URLByAppendingPathComponent:@"LCContainerInfo.plist"];
    NSMutableDictionary *info = LCNPReadPlistDict(plistURL);
    if (info == nil) {
        if ([[NSFileManager defaultManager] fileExistsAtPath:plistURL.path]) {
            return NO;
        }
        info = [NSMutableDictionary dictionary];
        info[@"appIdentifier"] = app.bundleId ?: @"";
        info[@"name"] = container[@"name"] ?: container[@"folderName"] ?: @"";
        NSInteger group = LCNPFreeKeychainGroupId(app);
        info[@"keychainGroupId"] = @(group >= 0 ? group : 0);
    }
    for (NSString *key in changes) {
        id value = changes[key];
        if (value == [NSNull null]) {
            [info removeObjectForKey:key];
        } else {
            info[key] = value;
        }
    }
    return LCNPWritePlistDict(info, plistURL);
}

/// 更新 LCContainers 数组（保留 bookmarkData 等原键）。
static BOOL LCNPSetContainers(LCNPAppModel *app,
                              NSArray<NSDictionary *> *containers) {
    return [LCNPEnv setAppInfoValue:containers forKey:@"LCContainers" app:app];
}

static NSArray<NSDictionary *> *LCNPRawContainers(LCNPAppModel *app) {
    id raw = [LCNPEnv appInfoDictionaryForApp:app][@"LCContainers"];
    NSMutableArray<NSDictionary *> *result = [NSMutableArray array];
    if ([raw isKindOfClass:[NSArray class]]) {
        for (id item in (NSArray *)raw) {
            if ([item isKindOfClass:[NSDictionary class]] &&
                LCNPStringFromObject(item[@"folderName"]).length > 0) {
                [result addObject:item];
            }
        }
    }
    if (result.count == 0 && app.dataUUID.length > 0) {
        [result addObject:@{@"folderName": app.dataUUID, @"name": app.dataUUID}];
    }
    return result;
}

#pragma mark 容器设置（Settings.bundle）

@interface LCNPAppPreferenceViewController : UITableViewController
- (instancetype)initWithPlistURL:(NSURL *)plistURL
                        bundleId:(NSString *)bundleId
                    containerURL:(NSURL *)containerURL
                  settingsBundle:(NSBundle *)settingsBundle;
@end

@implementation LCNPAppPreferenceViewController {
    NSURL *_plistURL;
    NSString *_bundleId;
    NSURL *_containerURL;
    NSBundle *_settingsBundle;
    NSArray<NSDictionary *> *_sections;
    NSMutableDictionary *_values;
    NSURL *_valuesURL;
    NSString *_stringsTable;
}

- (instancetype)initWithPlistURL:(NSURL *)plistURL
                        bundleId:(NSString *)bundleId
                    containerURL:(NSURL *)containerURL
                  settingsBundle:(NSBundle *)settingsBundle {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) {
        _plistURL = plistURL;
        _bundleId = bundleId ?: @"";
        _containerURL = containerURL;
        _settingsBundle = settingsBundle;
    }
    return self;
}

- (NSString *)localize:(NSString *)key {
    if (key.length == 0 || _stringsTable.length == 0) return key ?: @"";
    NSString *value = [_settingsBundle localizedStringForKey:key
                                                         value:nil
                                                         table:_stringsTable];
    return value.length > 0 ? value : key;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    [self lcnp_installEdgeSwipeBackWithTarget:nil action:NULL];
    self.title = @"容器设置";
    NSDictionary *dict = LCNPReadPlistDict(_plistURL);
    _stringsTable = LCNPStringFromObject(dict[@"StringsTable"]);
    NSString *suite = LCNPStringFromObject(
        dict[@"ApplicationGroupContainerIdentifier"]) ?: _bundleId;
    _valuesURL = [[_containerURL URLByAppendingPathComponent:
        @"Library/Preferences" isDirectory:YES]
        URLByAppendingPathComponent:
            [suite stringByAppendingPathExtension:@"plist"]];
    _values = LCNPReadPlistDict(_valuesURL) ?: [NSMutableDictionary dictionary];
    NSMutableArray<NSDictionary *> *sections = [NSMutableArray array];
    NSMutableDictionary *current = nil;
    for (id item in dict[@"PreferenceSpecifiers"]) {
        if (![item isKindOfClass:[NSDictionary class]]) continue;
        NSString *type = LCNPStringFromObject(item[@"Type"]);
        if ([type isEqualToString:@"PSGroupSpecifier"]) {
            current = [@{@"header": [self localize:item[@"Title"]],
                          @"footer": [self localize:item[@"FooterText"]],
                          @"rows": [NSMutableArray array]} mutableCopy];
            [sections addObject:current];
            continue;
        }
        if (current == nil) {
            current = [@{@"header": @"", @"footer": @"",
                          @"rows": [NSMutableArray array]} mutableCopy];
            [sections addObject:current];
        }
        [current[@"rows"] addObject:item];
    }
    _sections = sections;
    if (_sections.count == 0) {
        LCNPShowAlert(self, @"读不了", @"这个应用的容器设置读不出来。");
    }
}

- (BOOL)saveValues {
    return LCNPWritePlistDict(_values, _valuesURL);
}

/// 写失败回滚内存值并提示，界面不假生效。
- (BOOL)saveValuesRollingBackKey:(NSString *)key
                        oldValue:(id)oldValue {
    if ([self saveValues]) return YES;
    if (oldValue != nil) _values[key] = oldValue;
    else [_values removeObjectForKey:key];
    LCNPShowAlert(self, @"改不了", @"写入容器设置失败。");
    [self.tableView reloadData];
    return NO;
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return (NSInteger)_sections.count;
}
- (NSInteger)tableView:(UITableView *)tableView
 numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)[_sections[section][@"rows"] count];
}
- (NSString *)tableView:(UITableView *)tableView
titleForHeaderInSection:(NSInteger)section {
    NSString *header = _sections[section][@"header"];
    return header.length > 0 ? header : nil;
}
- (NSString *)tableView:(UITableView *)tableView
titleForFooterInSection:(NSInteger)section {
    NSString *footer = _sections[section][@"footer"];
    return footer.length > 0 ? footer : nil;
}

- (NSDictionary *)specAt:(NSIndexPath *)indexPath {
    return _sections[indexPath.section][@"rows"][indexPath.row];
}

- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView
        dequeueReusableCellWithIdentifier:@"LCNPPrefCell"];
    if (cell == nil) {
        cell = [[UITableViewCell alloc]
            initWithStyle:UITableViewCellStyleValue1
          reuseIdentifier:@"LCNPPrefCell"];
    }
    cell.accessoryView = nil;
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    NSDictionary *spec = [self specAt:indexPath];
    NSString *type = LCNPStringFromObject(spec[@"Type"]);
    NSString *key = LCNPStringFromObject(spec[@"Key"]);
    cell.textLabel.text = [self localize:spec[@"Title"]];
    id value = key.length > 0 ? _values[key] : nil;
    if (value == nil) value = spec[@"DefaultValue"];
    if ([type isEqualToString:@"PSToggleSwitchSpecifier"]) {
        UISwitch *toggle = [[UISwitch alloc] initWithFrame:CGRectZero];
        id trueValue = spec[@"TrueValue"];
        toggle.on = trueValue != nil ? [value isEqual:trueValue]
                                     : [value boolValue];
        toggle.tag = indexPath.section * 1000 + indexPath.row;
        [toggle addTarget:self action:@selector(handlePrefToggle:)
         forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = toggle;
        cell.detailTextLabel.text = nil;
    } else if ([type isEqualToString:@"PSSliderSpecifier"]) {
        UISlider *slider = [[UISlider alloc] initWithFrame:CGRectMake(0, 0, 150, 30)];
        slider.minimumValue = [spec[@"MinimumValue"] floatValue];
        slider.maximumValue = [spec[@"MaximumValue"] floatValue];
        slider.value = [value floatValue];
        slider.tag = indexPath.section * 1000 + indexPath.row;
        [slider addTarget:self action:@selector(handlePrefSlider:)
         forControlEvents:UIControlEventValueChanged];
        [slider addTarget:self action:@selector(handlePrefSliderEnd:)
         forControlEvents:UIControlEventTouchUpInside |
                          UIControlEventTouchUpOutside |
                          UIControlEventTouchCancel];
        cell.accessoryView = slider;
        cell.detailTextLabel.text = nil;
    } else {
        NSString *detail = nil;
        NSArray *values = spec[@"Values"];
        NSArray *titles = spec[@"Titles"];
        if ([values isKindOfClass:[NSArray class]] &&
            [titles isKindOfClass:[NSArray class]]) {
            NSUInteger idx = [values indexOfObject:value ?: [NSNull null]];
            if (idx != NSNotFound && idx < titles.count) {
                detail = [self localize:LCNPStringFromObject(titles[idx])];
            }
        }
        cell.detailTextLabel.text = detail ?: [value description] ?: @"";
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        if ([type isEqualToString:@"PSChildPaneSpecifier"]) {
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        }
    }
    return cell;
}

- (void)handlePrefToggle:(UISwitch *)sender {
    NSDictionary *spec = _sections[sender.tag / 1000][@"rows"][sender.tag % 1000];
    NSString *key = LCNPStringFromObject(spec[@"Key"]);
    if (key.length == 0) return;
    id trueValue = spec[@"TrueValue"];
    id falseValue = spec[@"FalseValue"];
    id oldValue = _values[key];
    _values[key] = sender.isOn ? (trueValue ?: @YES) : (falseValue ?: @NO);
    if (![self saveValuesRollingBackKey:key oldValue:oldValue]) {
        sender.on = !sender.isOn;
    }
}

- (void)handlePrefSlider:(UISlider *)sender {
    NSDictionary *spec = _sections[sender.tag / 1000][@"rows"][sender.tag % 1000];
    NSString *key = LCNPStringFromObject(spec[@"Key"]);
    if (key.length == 0) return;
    // 拖动中只改内存，松手（handlePrefSliderEnd）才写 plist，
    // 不再每 tick 写盘。
    _values[key] = @(sender.value);
}

- (void)handlePrefSliderEnd:(UISlider *)sender {
    NSDictionary *spec = _sections[sender.tag / 1000][@"rows"][sender.tag % 1000];
    NSString *key = LCNPStringFromObject(spec[@"Key"]);
    if (key.length == 0) return;
    // 失败时以磁盘现值为准回滚显示。
    NSDictionary *onDisk = LCNPReadPlistDict(_valuesURL);
    id oldValue = onDisk[key];
    _values[key] = @(sender.value);
    [self saveValuesRollingBackKey:key oldValue:oldValue];
}

- (void)tableView:(UITableView *)tableView
didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSDictionary *spec = [self specAt:indexPath];
    NSString *type = LCNPStringFromObject(spec[@"Type"]);
    NSString *key = LCNPStringFromObject(spec[@"Key"]);
    if ([type isEqualToString:@"PSChildPaneSpecifier"]) {
        NSString *file = LCNPStringFromObject(spec[@"File"]);
        NSURL *url = [[_plistURL URLByDeletingLastPathComponent]
            URLByAppendingPathComponent:
                [file stringByAppendingPathExtension:@"plist"]];
        LCNPAppPreferenceViewController *child =
            [[LCNPAppPreferenceViewController alloc]
                initWithPlistURL:url bundleId:_bundleId
                    containerURL:_containerURL settingsBundle:_settingsBundle];
        child.title = [self localize:spec[@"Title"]];
        [self.navigationController pushViewController:child animated:YES];
        return;
    }
    if ([type isEqualToString:@"PSTextFieldSpecifier"] && key.length > 0) {
        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:[self localize:spec[@"Title"]]
                             message:nil
                      preferredStyle:UIAlertControllerStyleAlert];
        [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
            field.text = [self->_values[key] description] ?:
                [spec[@"DefaultValue"] description] ?: @"";
        }];
        __weak typeof(self) weakSelf = self;
        [alert addAction:[UIAlertAction actionWithTitle:@"取消"
            style:UIAlertActionStyleCancel handler:nil]];
        [alert addAction:[UIAlertAction actionWithTitle:@"保存"
            style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (strongSelf == nil) return;
                id oldValue = strongSelf->_values[key];
                strongSelf->_values[key] =
                    alert.textFields.firstObject.text ?: @"";
                if ([strongSelf saveValuesRollingBackKey:key
                                               oldValue:oldValue]) {
                    [strongSelf.tableView reloadData];
                }
            }]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }
    NSArray *values = spec[@"Values"];
    NSArray *titles = spec[@"Titles"];
    if (([type isEqualToString:@"PSMultiValueSpecifier"] ||
         [type isEqualToString:@"PSRadioGroupSpecifier"]) &&
        key.length > 0 && [values isKindOfClass:[NSArray class]] &&
        [titles isKindOfClass:[NSArray class]]) {
        UIAlertController *sheet = [UIAlertController
            alertControllerWithTitle:[self localize:spec[@"Title"]]
                             message:nil
                      preferredStyle:UIAlertControllerStyleActionSheet];
        __weak typeof(self) weakSelf = self;
        for (NSUInteger i = 0; i < MIN(values.count, titles.count); i++) {
            id optionValue = values[i];
            NSString *optionTitle =
                [self localize:LCNPStringFromObject(titles[i])];
            BOOL selected = [_values[key] ?: spec[@"DefaultValue"]
                isEqual:optionValue];
            [sheet addAction:[UIAlertAction
                actionWithTitle:selected
                    ? [@"✓ " stringByAppendingString:optionTitle] : optionTitle
                style:UIAlertActionStyleDefault
                handler:^(UIAlertAction *action) {
                    __strong typeof(weakSelf) strongSelf = weakSelf;
                    if (strongSelf == nil) return;
                    id oldValue = strongSelf->_values[key];
                    strongSelf->_values[key] = optionValue;
                    if ([strongSelf saveValuesRollingBackKey:key
                                                   oldValue:oldValue]) {
                        [strongSelf.tableView reloadData];
                    }
                }]];
        }
        [sheet addAction:[UIAlertAction actionWithTitle:@"取消"
            style:UIAlertActionStyleCancel handler:nil]];
        sheet.popoverPresentationController.sourceView =
            [tableView cellForRowAtIndexPath:indexPath];
        [self presentViewController:sheet animated:YES completion:nil];
    }
}

@end

#pragma mark 通用单选列表（语言/未使用容器）

@interface LCNPPickerListViewController : UITableViewController
@property (nonatomic, copy) NSArray<NSDictionary *> *options; // title/detail/value
@property (nonatomic, copy) NSString *selectedValue;
@property (nonatomic, copy) void (^onPick)(NSString *value);
@end

@implementation LCNPPickerListViewController
- (void)viewDidLoad {
    [super viewDidLoad];
    [self lcnp_installEdgeSwipeBackWithTarget:nil action:NULL];
    self.tableView.backgroundColor = [UIColor systemGroupedBackgroundColor];
}
- (NSInteger)tableView:(UITableView *)tableView
 numberOfRowsInSection:(NSInteger)section {
    return MAX(1, (NSInteger)self.options.count);
}
- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView
        dequeueReusableCellWithIdentifier:@"LCNPPickerCell"];
    if (cell == nil) {
        cell = [[UITableViewCell alloc]
            initWithStyle:UITableViewCellStyleSubtitle
          reuseIdentifier:@"LCNPPickerCell"];
    }
    if (self.options.count == 0) {
        cell.textLabel.text = @"没有可选的";
        cell.detailTextLabel.text = nil;
        cell.accessoryType = UITableViewCellAccessoryNone;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        return cell;
    }
    NSDictionary *option = self.options[indexPath.row];
    cell.textLabel.text = option[@"title"];
    cell.detailTextLabel.text = option[@"detail"];
    cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];
    cell.accessoryType =
        [option[@"value"] isEqualToString:self.selectedValue ?: @""]
            ? UITableViewCellAccessoryCheckmark
            : UITableViewCellAccessoryNone;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    return cell;
}
- (void)tableView:(UITableView *)tableView
didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.row >= (NSInteger)self.options.count) return;
    if (self.onPick != nil) self.onPick(self.options[indexPath.row][@"value"]);
    [self.navigationController popViewControllerAnimated:YES];
}
@end

#pragma mark 容器详情（对照 LCContainerView）

@interface LCNPContainerViewController : UITableViewController
- (instancetype)initWithApp:(LCNPAppModel *)app
                  container:(NSDictionary *)container
                  onChanged:(void (^)(void))onChanged;
@end

@implementation LCNPContainerViewController {
    LCNPAppModel *_app;
    NSMutableDictionary *_container;
    void (^_onChanged)(void);
    NSArray<NSDictionary *> *_sections;
}

- (instancetype)initWithApp:(LCNPAppModel *)app
                  container:(NSDictionary *)container
                  onChanged:(void (^)(void))onChanged {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) {
        _app = app;
        _container = [container mutableCopy];
        _onChanged = [onChanged copy];
    }
    return self;
}

- (NSString *)folderName {
    return LCNPStringFromObject(_container[@"folderName"]) ?: @"";
}
- (BOOL)isDefault {
    return [[LCNPEnv appInfoDictionaryForApp:_app][@"LCDataUUID"]
        isEqualToString:[self folderName]];
}
- (NSDictionary *)containerInfo {
    NSURL *url = LCNPContainerURL(_app, _container);
    return LCNPReadPlistDict(
        [url URLByAppendingPathComponent:@"LCContainerInfo.plist"]) ?: @{};
}
- (BOOL)inUse {
    return LCNPContainerInUseScheme([self folderName]).length > 0;
}

- (void)rebuild {
    NSDictionary *info = [self containerInfo];
    BOOL external = _container[@"bookmarkData"] != nil;
    NSURL *url = LCNPContainerURL(_app, _container);
    BOOL unavailable = external && url == nil;
    NSMutableArray<NSDictionary *> *rows0 = [NSMutableArray array];
    [rows0 addObject:@{@"kind": @"rename", @"title": @"容器名称",
                       @"detail": _container[@"name"] ?: [self folderName]}];
    [rows0 addObject:@{@"kind": @"info", @"title": @"容器文件夹名",
                       @"detail": [self folderName]}];
    [rows0 addObject:@{@"kind": @"toggle", @"key": @"isolateAppGroup",
                       @"title": @"独立AppGroup",
                       @"on": @([info[@"isolateAppGroup"] boolValue])}];
    NSURL *settingsBundleURL = [_app.appURL
        URLByAppendingPathComponent:@"Settings.bundle" isDirectory:YES];
    if ([[NSFileManager defaultManager]
            fileExistsAtPath:settingsBundleURL.path]) {
        [rows0 addObject:@{@"kind": @"preferences", @"title": @"容器设置",
                           @"detail": @"Settings.bundle"}];
    }
    [rows0 addObject:@{@"kind": @"default",
                       @"title": [self isDefault] ? @"该容器为默认容器"
                                                  : @"设置为默认容器",
                       @"detail": [self isDefault]
                           ? @"当没有指定容器时，LiveContainer会使用默认容器。"
                           : @""}];
    NSMutableArray<NSDictionary *> *rows1 = [NSMutableArray array];
    BOOL spoof = [info[@"spoofIdentifierForVendor"] boolValue];
    [rows1 addObject:@{@"kind": @"toggle", @"key": @"spoofIdentifierForVendor",
                       @"title": @"伪造identifierForVendor", @"on": @(spoof)}];
    if (spoof) {
        [rows1 addObject:@{@"kind": @"idfv", @"title": @"UUID",
                           @"detail": LCNPStringFromObject(
                               info[@"spoofedIdentifierForVendor"]) ?: @"自动"}];
    }
    NSMutableArray<NSDictionary *> *rows2 = [NSMutableArray array];
    if ([self inUse]) {
        [rows2 addObject:@{@"kind": @"info", @"title": @"容器当前正在使用",
                           @"detail": @""}];
    } else {
        if (_app.isFromPrivateDirectory || external) {
            [rows2 addObject:@{@"kind": @"openData", @"title": @"打开数据文件夹",
                               @"detail": @""}];
            [rows2 addObject:@{@"kind": @"unbind", @"title": @"与App解绑",
                               @"detail": @""}];
        }
        [rows2 addObject:@{@"kind": @"deleteData", @"title": @"删除数据",
                           @"detail": @"", @"destructive": @YES}];
        [rows2 addObject:@{@"kind": @"cleanKeychain", @"title": @"清除钥匙串",
                           @"detail": @"", @"destructive": @YES}];
        if (!external) {
            [rows2 addObject:@{@"kind": @"remove", @"title": @"移除容器",
                               @"detail": @"", @"destructive": @YES}];
        }
    }
    if (unavailable) {
        _sections = @[
            @{@"header": @"", @"footer": @"", @"rows": @[
                @{@"kind": @"info", @"title": @"此容器当前不可用",
                  @"detail": @"外部容器书签解析不到，先确认原文件夹还在"}]},
            @{@"header": @"", @"footer": @"", @"rows": @[
                @{@"kind": @"remove", @"title": @"移除容器", @"detail": @"",
                  @"destructive": @YES}]},
        ];
    } else {
        _sections = @[
            @{@"header": @"", @"footer": @"当没有指定容器时，LiveContainer会使用默认容器。",
              @"rows": rows0},
            @{@"header": @"", @"footer": @"", @"rows": rows1},
            @{@"header": @"", @"footer": @"", @"rows": rows2},
        ];
    }
    self.title = _container[@"name"] ?: [self folderName];
    [self.tableView reloadData];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    [self lcnp_installEdgeSwipeBackWithTarget:nil action:NULL];
    self.tableView.backgroundColor = [UIColor systemGroupedBackgroundColor];
    [self rebuild];
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self rebuild];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return (NSInteger)_sections.count;
}
- (NSInteger)tableView:(UITableView *)tableView
 numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)[_sections[section][@"rows"] count];
}
- (NSString *)tableView:(UITableView *)tableView
titleForFooterInSection:(NSInteger)section {
    NSString *footer = _sections[section][@"footer"];
    return footer.length > 0 ? footer : nil;
}
- (NSDictionary *)rowAt:(NSIndexPath *)indexPath {
    return _sections[indexPath.section][@"rows"][indexPath.row];
}
- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView
        dequeueReusableCellWithIdentifier:@"LCNPContainerCell"];
    if (cell == nil) {
        cell = [[UITableViewCell alloc]
            initWithStyle:UITableViewCellStyleValue1
          reuseIdentifier:@"LCNPContainerCell"];
    }
    cell.accessoryView = nil;
    cell.accessoryType = UITableViewCellAccessoryNone;
    NSDictionary *row = [self rowAt:indexPath];
    cell.textLabel.text = row[@"title"];
    cell.textLabel.textColor = [row[@"destructive"] boolValue]
        ? [UIColor systemRedColor] : [UIColor labelColor];
    cell.detailTextLabel.text = row[@"detail"];
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    if ([row[@"kind"] isEqualToString:@"toggle"]) {
        UISwitch *toggle = [[UISwitch alloc] initWithFrame:CGRectZero];
        toggle.on = [row[@"on"] boolValue];
        toggle.tag = indexPath.section * 1000 + indexPath.row;
        [toggle addTarget:self action:@selector(handleContainerToggle:)
         forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = toggle;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    } else if ([row[@"kind"] isEqualToString:@"preferences"]) {
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    } else if ([row[@"kind"] isEqualToString:@"info"]) {
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        cell.textLabel.textColor = [UIColor secondaryLabelColor];
    }
    return cell;
}

- (void)notifyChanged {
    if (_onChanged != nil) _onChanged();
    [self rebuild];
}

- (void)handleContainerToggle:(UISwitch *)sender {
    NSDictionary *row = _sections[sender.tag / 1000][@"rows"][sender.tag % 1000];
    NSString *key = row[@"key"];
    NSMutableDictionary *changes = [@{key: @(sender.isOn)} mutableCopy];
    if ([key isEqualToString:@"spoofIdentifierForVendor"] && sender.isOn &&
        LCNPStringFromObject(
            [self containerInfo][@"spoofedIdentifierForVendor"]).length == 0) {
        changes[@"spoofedIdentifierForVendor"] = [NSUUID UUID].UUIDString;
    }
    if (!LCNPWriteContainerInfo(_app, _container, changes)) {
        sender.on = !sender.isOn;
        LCNPShowAlert(self, @"改不了", @"写入容器设置失败。");
        return;
    }
    [self notifyChanged];
}

- (void)confirmTitle:(NSString *)title
             message:(NSString *)message
             handler:(void (^)(void))handler {
    [self confirmTitle:title message:message
           actionTitle:@"删除" handler:handler];
}

- (void)confirmTitle:(NSString *)title
             message:(NSString *)message
         actionTitle:(NSString *)actionTitle
             handler:(void (^)(void))handler {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:title message:message
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消"
        style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:actionTitle
        style:UIAlertActionStyleDestructive
        handler:^(UIAlertAction *action) { handler(); }]];
    [self presentViewController:alert animated:YES completion:nil];
}

/// 解绑/移除后更新 LCContainers 与默认容器（照原生 unbindContainer）。
/// 执行时复查 inUse（列表可能是旧状态）；每步写都查结果，
/// 默认容器写失败时把容器列表回滚，失败不 pop。
- (BOOL)unbind {
    if ([self inUse]) {
        LCNPShowAlert(self, @"解绑不了",
                      @"该容器当前正在使用，先关闭使用它的应用再试。");
        [self rebuild];
        return NO;
    }
    NSArray<NSDictionary *> *original = LCNPRawContainers(_app);
    BOOL wasDefault = [self isDefault];
    NSMutableArray<NSDictionary *> *containers = [NSMutableArray array];
    for (NSDictionary *item in original) {
        if (![item[@"folderName"] isEqualToString:[self folderName]]) {
            [containers addObject:item];
        }
    }
    if (!LCNPSetContainers(_app, containers)) {
        LCNPShowAlert(self, @"解绑失败",
                      @"写入容器列表失败，容器未解绑。");
        return NO;
    }
    if (wasDefault) {
        NSString *next = containers.firstObject[@"folderName"];
        if (![LCNPEnv setAppInfoValue:next forKey:@"LCDataUUID"
                                  app:_app]) {
            // 回滚容器列表，避免列表与默认容器不一致。
            LCNPSetContainers(_app, original);
            LCNPShowAlert(self, @"解绑失败",
                          @"写入默认容器失败，容器未解绑。");
            return NO;
        }
        _app.dataUUID = next ?: @"";
    }
    if (_onChanged != nil) _onChanged();
    [self.navigationController popViewControllerAnimated:YES];
    return YES;
}

- (void)tableView:(UITableView *)tableView
didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSDictionary *row = [self rowAt:indexPath];
    NSString *kind = row[@"kind"];
    __weak typeof(self) weakSelf = self;
    if ([kind isEqualToString:@"rename"] || [kind isEqualToString:@"idfv"]) {
        BOOL isIDFV = [kind isEqualToString:@"idfv"];
        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:row[@"title"] message:nil
                      preferredStyle:UIAlertControllerStyleAlert];
        [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            field.text = isIDFV
                ? LCNPStringFromObject(
                      [strongSelf containerInfo][@"spoofedIdentifierForVendor"])
                : (strongSelf != nil ? strongSelf->_container[@"name"] : @"");
        }];
        [alert addAction:[UIAlertAction actionWithTitle:@"取消"
            style:UIAlertActionStyleCancel handler:nil]];
        [alert addAction:[UIAlertAction actionWithTitle:@"保存"
            style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (strongSelf == nil) return;
                NSString *text = alert.textFields.firstObject.text ?: @"";
                if (isIDFV) {
                    NSUUID *uuid = [[NSUUID alloc] initWithUUIDString:text];
                    if (uuid == nil) {
                        LCNPShowAlert(strongSelf, @"无效的 IDFV",
                                      @"请输入一个有效的 UUID。");
                        return;
                    }
                    if (!LCNPWriteContainerInfo(strongSelf->_app,
                            strongSelf->_container,
                            @{@"spoofedIdentifierForVendor":
                                uuid.UUIDString})) {
                        LCNPShowAlert(strongSelf, @"改不了",
                                      @"写入容器设置失败。");
                        [strongSelf rebuild];
                        return;
                    }
                } else if (text.length > 0) {
                    NSMutableArray<NSDictionary *> *containers =
                        [NSMutableArray array];
                    for (NSDictionary *item in LCNPRawContainers(strongSelf->_app)) {
                        if ([item[@"folderName"]
                                isEqualToString:[strongSelf folderName]]) {
                            NSMutableDictionary *copy = [item mutableCopy];
                            copy[@"name"] = text;
                            [containers addObject:copy];
                        } else {
                            [containers addObject:item];
                        }
                    }
                    // 两处都写成功才改内存名，失败界面不假生效。
                    if (!LCNPSetContainers(strongSelf->_app, containers) ||
                        !LCNPWriteContainerInfo(strongSelf->_app,
                            strongSelf->_container, @{@"name": text})) {
                        LCNPShowAlert(strongSelf, @"改不了",
                                      @"写入容器名称失败。");
                        [strongSelf rebuild];
                        return;
                    }
                    strongSelf->_container[@"name"] = text;
                }
                [strongSelf notifyChanged];
            }]];
        [self presentViewController:alert animated:YES completion:nil];
    } else if ([kind isEqualToString:@"preferences"]) {
        NSURL *settingsURL = [_app.appURL
            URLByAppendingPathComponent:@"Settings.bundle" isDirectory:YES];
        NSBundle *bundle = [NSBundle bundleWithURL:settingsURL];
        NSURL *containerURL = LCNPContainerURL(_app, _container);
        if (bundle == nil || containerURL == nil) {
            LCNPShowAlert(self, @"打不开", @"容器设置读不出来。");
            return;
        }
        LCNPAppPreferenceViewController *vc =
            [[LCNPAppPreferenceViewController alloc]
                initWithPlistURL:[settingsURL
                    URLByAppendingPathComponent:@"Root.plist"]
                        bundleId:_app.bundleId
                    containerURL:containerURL
                  settingsBundle:bundle];
        [self.navigationController pushViewController:vc animated:YES];
    } else if ([kind isEqualToString:@"default"]) {
        if (![self isDefault]) {
            if (![LCNPEnv setAppInfoValue:[self folderName]
                                   forKey:@"LCDataUUID" app:_app]) {
                LCNPShowAlert(self, @"改不了",
                              @"写入默认容器失败。");
                [self rebuild];
                return;
            }
            _app.dataUUID = [self folderName];
            [self notifyChanged];
        }
    } else if ([kind isEqualToString:@"openData"]) {
        // 外部容器走 bookmark 解析的真实位置，不拼内部同名路径。
        NSURL *containerURL = LCNPContainerURL(_app, _container);
        NSString *encodedPath = [containerURL.path
            stringByAddingPercentEncodingWithAllowedCharacters:
                [NSCharacterSet URLPathAllowedCharacterSet]];
        NSURL *url = encodedPath.length > 0
            ? [NSURL URLWithString:[NSString stringWithFormat:
                @"shareddocuments://%@", encodedPath]] : nil;
        if (url == nil) {
            LCNPShowAlert(self, @"打不开",
                          @"定位不到容器数据文件夹。");
            return;
        }
        __weak typeof(self) openWeakSelf = self;
        [[UIApplication sharedApplication] openURL:url options:@{}
            completionHandler:^(BOOL opened) {
            if (!opened) {
                LCNPShowAlert(openWeakSelf, @"打不开",
                              @"暂时打不开数据文件夹，请重试。");
            }
        }];
    } else if ([kind isEqualToString:@"unbind"]) {
        [self confirmTitle:@"与App解绑"
                   message:@"解绑后该容器不再绑定此 App，"
                           @"数据文件夹保留，可之后重新添加。"
               actionTitle:@"解绑"
                   handler:^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (strongSelf == nil) return;
            [strongSelf unbind];
        }];
    } else if ([kind isEqualToString:@"deleteData"]) {
        [self confirmTitle:@"删除数据"
                   message:@"你确定要删除该容器的所有数据吗？"
                   handler:^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (strongSelf == nil) return;
            if ([strongSelf inUse]) {
                LCNPShowAlert(strongSelf, @"删不了",
                              @"该容器当前正在使用，先关闭使用它的应用再试。");
                [strongSelf rebuild];
                return;
            }
            NSString *folder = [strongSelf folderName];
            if (strongSelf->_container[@"bookmarkData"] == nil &&
                !LCNPIsSafeContainerFolderName(folder)) {
                LCNPShowAlert(strongSelf, @"删不了",
                              @"容器文件夹名异常，已取消删除。");
                return;
            }
            NSURL *url = LCNPContainerURL(strongSelf->_app, strongSelf->_container);
            NSFileManager *fm = [NSFileManager defaultManager];
            NSError *listError = nil;
            NSArray<NSString *> *names = url != nil
                ? [fm contentsOfDirectoryAtPath:url.path error:&listError]
                : nil;
            if (names == nil) {
                LCNPShowAlert(strongSelf, @"删除失败",
                    listError.localizedDescription.length > 0
                        ? listError.localizedDescription
                        : @"读不到容器数据文件夹，数据未删除。");
                return;
            }
            NSMutableArray<NSString *> *failedNames =
                [NSMutableArray array];
            for (NSString *name in names) {
                if ([name isEqualToString:@"LCContainerInfo.plist"]) continue;
                if (![fm removeItemAtURL:
                        [url URLByAppendingPathComponent:name]
                                   error:NULL]) {
                    [failedNames addObject:name];
                }
            }
            [strongSelf notifyChanged];
            if (failedNames.count > 0) {
                LCNPShowAlert(strongSelf, @"部分没删掉",
                    [NSString stringWithFormat:
                        @"这些数据没删掉：%@。",
                        [failedNames componentsJoinedByString:@"、"]]);
            } else {
                LCNPShowAlert(strongSelf, @"已删除",
                              @"该容器的数据已删除。");
            }
        }];
    } else if ([kind isEqualToString:@"cleanKeychain"]) {
        NSString *folderName = [self folderName];
        [self confirmTitle:@"清除钥匙串"
                   message:@"你确定要清除该容器的钥匙串吗？"
                   handler:^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (strongSelf == nil || folderName.length == 0) return;
            if ([strongSelf inUse]) {
                LCNPShowAlert(strongSelf, @"清不了",
                              @"该容器当前正在使用，先关闭使用它的应用再试。");
                [strongSelf rebuild];
                return;
            }
            // 照 LCUtils.removeAppKeychain：按 alis=容器文件夹名删五类钥匙串项。
            // Security 框架未链接本插件，运行时 dlsym 宿主已加载的 SecItemDelete，
            // kSecClass/kSecAttrLabel 及类值用其公开字符串值。
            typedef int (*LCNPSecItemDelete)(CFDictionaryRef);
            LCNPSecItemDelete deleteFn = (LCNPSecItemDelete)
                dlsym(RTLD_DEFAULT, "SecItemDelete");
            if (deleteFn == NULL) {
                LCNPShowAlert(strongSelf, @"清不了",
                              @"宿主里找不到钥匙串删除入口，请回 LC 原生界面操作。");
                return;
            }
            NSMutableArray<NSString *> *failures = [NSMutableArray array];
            for (NSString *cls in @[@"genp", @"inet", @"cert", @"keys", @"idnt"]) {
                NSDictionary *query = @{@"class": cls,
                                        @"alis": folderName};
                int status = deleteFn((__bridge CFDictionaryRef)query);
                // errSecSuccess=0、errSecItemNotFound=-25300 都算清掉。
                if (status != 0 && status != -25300) {
                    [failures addObject:[NSString stringWithFormat:
                        @"%@（%d）", cls, status]];
                }
            }
            if (failures.count > 0) {
                LCNPShowAlert(strongSelf, @"部分没清除",
                    [NSString stringWithFormat:
                        @"这些钥匙串项没清除：%@。请回 LC 原生界面重试。",
                        [failures componentsJoinedByString:@"、"]]);
            } else {
                LCNPShowAlert(strongSelf, @"已清除",
                              @"该容器的钥匙串已清除。");
            }
        }];
    } else if ([kind isEqualToString:@"remove"]) {
        [self confirmTitle:@"移除容器"
                   message:@"你确定要删除此容器吗？"
                   handler:^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (strongSelf == nil) return;
            if ([strongSelf inUse]) {
                LCNPShowAlert(strongSelf, @"移除不了",
                              @"该容器当前正在使用，先关闭使用它的应用再试。");
                [strongSelf rebuild];
                return;
            }
            NSString *folder = [strongSelf folderName];
            if (strongSelf->_container[@"bookmarkData"] == nil &&
                !LCNPIsSafeContainerFolderName(folder)) {
                LCNPShowAlert(strongSelf, @"移除不了",
                              @"容器文件夹名异常，已取消移除。");
                return;
            }
            NSURL *url = LCNPContainerURL(strongSelf->_app, strongSelf->_container);
            NSFileManager *fm = [NSFileManager defaultManager];
            if (url == nil &&
                strongSelf->_container[@"bookmarkData"] == nil) {
                // 非外部容器却定位不到文件夹：停下不解绑，
                // 免得数据还在却以为已移除。外部容器书签
                // 解析不到时 url 为 nil 是预期，只解绑。
                LCNPShowAlert(strongSelf, @"移除失败",
                              @"定位不到容器文件夹，容器未移除。");
                return;
            }
            if (url != nil && [fm fileExistsAtPath:url.path]) {
                NSError *removeError = nil;
                if (![fm removeItemAtURL:url error:&removeError]) {
                    // 删目录失败就停下不解绑，避免数据成孤儿
                    // 还以为容器已移除。
                    LCNPShowAlert(strongSelf, @"移除失败",
                        removeError.localizedDescription.length > 0
                            ? removeError.localizedDescription
                            : @"删除容器文件夹失败，容器未移除。");
                    return;
                }
            }
            [strongSelf unbind];
        }];
    }
}

@end

#pragma mark 应用设置主页

@interface LCNPAppSettingsViewController ()
    <UIDocumentPickerDelegate>
@property (nonatomic, copy) NSArray<NSDictionary *> *sections;
@property (nonatomic, assign) BOOL signing;
@property (nonatomic, assign) BOOL pickingJITScript;
/// 强制签名宿主对象强引用持有到回调/超时，防提前释放丢回调。
@property (nonatomic, strong) id forceSignHostObject;
@end

@implementation LCNPAppSettingsViewController

- (instancetype)initWithApp:(LCNPAppModel *)app {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) {
        _app = app;
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = self.app.effectiveDisplayName ?: @"应用设置";
    [self lcnp_installEdgeSwipeBackWithTarget:self
                                       action:@selector(handleDone)];
    self.tableView.backgroundColor = [UIColor systemGroupedBackgroundColor];
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                                                      target:self
                                                      action:@selector(handleDone)];
    [self rebuild];
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self rebuild];
}
- (void)handleDone {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (NSDictionary *)info {
    return [LCNPEnv appInfoDictionaryForApp:self.app];
}
- (BOOL)isShared {
    return !self.app.isFromPrivateDirectory;
}
- (BOOL)is32Bit {
    return [self.info[@"is32bit"] boolValue];
}

- (NSDictionary *)toggleRow:(NSString *)title
                        key:(NSString *)key
                     detail:(NSString *)detail {
    return @{@"kind": @"toggle", @"title": title, @"key": key,
             @"detail": detail ?: @"",
             @"on": @([self.info[key] boolValue])};
}

- (NSArray<NSString *> *)tweakFolderNames {
    NSMutableSet<NSString *> *names = [NSMutableSet set];
    NSURL *apps = [self isShared] ? [LCNPEnv sharedApplicationsURL]
                                  : [LCNPEnv privateApplicationsURL];
    NSURL *tweaks = [[apps URLByDeletingLastPathComponent]
        URLByAppendingPathComponent:@"Tweaks" isDirectory:YES];
    for (NSString *name in [[NSFileManager defaultManager]
             contentsOfDirectoryAtPath:tweaks.path error:NULL]) {
        NSString *path = [tweaks.path stringByAppendingPathComponent:name];
        BOOL isDir = NO;
        if ([[NSFileManager defaultManager] fileExistsAtPath:path
                                                 isDirectory:&isDir] &&
            isDir && ![name hasSuffix:@".framework"]) {
            [names addObject:name];
        }
    }
    return [[names allObjects] sortedArrayUsingSelector:
        @selector(localizedStandardCompare:)];
}

- (void)rebuild {
    NSDictionary *info = [self info];
    BOOL locked = [info[@"isLocked"] boolValue];
    BOOL jit = [info[@"isJITNeeded"] boolValue];
    BOOL is32 = [self is32Bit];
    NSInteger osMajor =
        NSProcessInfo.processInfo.operatingSystemVersion.majorVersion;
    NSMutableArray<NSDictionary *> *sections = [NSMutableArray array];

    // 数据
    NSMutableArray *data = [NSMutableArray array];
    [data addObject:@{@"kind": @"copy", @"title": @"包文件名",
                      @"detail": self.app.folderName ?: @""}];
    [data addObject:@{@"kind": @"remark", @"title": @"备注",
                      @"detail": LCNPStringFromObject(info[@"remark"]) ?: @"输入备注..."}];
    NSString *tweakFolder = LCNPStringFromObject(info[@"LCTweakFolder"]);
    [data addObject:@{@"kind": [self isShared] ? @"info" : @"tweakFolder",
                      @"title": @"模块文件夹",
                      @"detail": tweakFolder.length > 0 ? tweakFolder : @"无"}];
    [data addObject:@{@"kind": @"convert",
                      @"title": [self isShared] ? @"转换为私有App"
                                                : @"转换为共享App",
                      @"detail": @"整包搬移请回 LC 原生界面操作"}];
    [sections addObject:@{@"header": @"数据", @"footer": @"", @"rows": data}];

    // 容器
    NSMutableArray *containers = [NSMutableArray array];
    for (NSDictionary *container in LCNPRawContainers(self.app)) {
        BOOL isDefault = [info[@"LCDataUUID"]
            isEqualToString:container[@"folderName"]];
        [containers addObject:@{@"kind": @"container",
            @"title": container[@"name"] ?: container[@"folderName"],
            @"detail": isDefault ? @"默认容器" : @"",
            @"container": container}];
    }
    if (LCNPRawContainers(self.app).count < 128) {
        [containers addObject:@{@"kind": @"newContainer",
                                @"title": @"创建新的数据文件夹", @"detail": @""}];
        [containers addObject:@{@"kind": @"externalContainer",
                                @"title": @"选择外部容器", @"detail": @""}];
        if (![self isShared]) {
            [containers addObject:@{@"kind": @"unusedContainer",
                                    @"title": @"选择未使用的容器", @"detail": @""}];
        }
    }
    [sections addObject:@{@"header": @"容器", @"footer": @"", @"rows": containers}];

    // 辅助进程 / JIT
    NSMutableArray *jitRows = [NSMutableArray array];
    NSMutableDictionary *helper = [[self toggleRow:@"启用应用辅助进程"
        key:@"helperProcessesSupport" detail:@""] mutableCopy];
    helper[@"disabled"] = @(is32);
    [jitRows addObject:helper];
    NSMutableDictionary *jitRow = [[self toggleRow:@"带JIT启动"
        key:@"isJITNeeded" detail:@""] mutableCopy];
    jitRow[@"disabled"] = @(is32);
    [jitRows addObject:jitRow];
    if (osMajor >= 26 && jit && !is32) {
        NSString *script = LCNPStringFromObject(info[@"jitLaunchScriptJs"]);
        [jitRows addObject:@{@"kind": @"jitScript", @"title": @"JIT启动脚本",
            @"detail": script.length > 0 ? @"已选择脚本（点按更换或清除）"
                                         : @"未选择文件"}];
    }
    if (is32) {
        [jitRows addObject:@{@"kind": @"emulator", @"title": @"32位模拟器",
            @"detail": LCNPStringFromObject(info[@"selected32BitEmulator"])
                .length > 0
                ? LCNPStringFromObject(info[@"selected32BitEmulator"])
                : @"默认"}];
    }
    [sections addObject:@{@"header": @"",
        @"footer": osMajor >= 26 && jit
            ? @"在启动App前LiveContainer会尝试获取JIT权限。\n在带JIT启动时传递给StikDebug的脚本"
            : @"在启动App前LiveContainer会尝试获取JIT权限。",
        @"rows": jitRows}];

    // 锁定 / 隐藏（照原生：隐藏只在锁定时出现）
    NSMutableArray *lockRows = [NSMutableArray array];
    [lockRows addObject:[self toggleRow:@"锁定App" key:@"isLocked" detail:@""]];
    if (locked) {
        [lockRows addObject:[self toggleRow:@"隐藏App" key:@"isHidden" detail:@""]];
    }
    [sections addObject:@{@"header": @"",
        @"footer": locked ? @"严格隐藏模式只作用于 LC 原生界面，插件桌面隐藏应用本就不显示。" : @"",
        @"rows": lockRows}];

    // 多任务三态
    NSInteger specified = [info[@"MultitaskSpecified"] integerValue];
    NSString *multiDetail = specified == 1 ? @"否" : (specified == 2 ? @"是" : @"默认");
    [sections addObject:@{@"header": @"", @"footer": @"插件默认多任务开启，「默认」即开启。",
        @"rows": @[@{@"kind": @"multitask", @"title": @"多任务",
                     @"detail": multiDetail}]}];

    // 语言
    NSString *language = LCNPStringFromObject(info[@"LCSelectedLanguage"]);
    NSString *languageDetail = @"自动";
    if (language.length > 0) {
        languageDetail = [[NSLocale currentLocale]
            displayNameForKey:NSLocaleIdentifier value:language]
            ?: language;
    }
    [sections addObject:@{@"header": @"", @"footer": @"",
        @"rows": @[@{@"kind": @"language", @"title": @"语言",
                     @"detail": languageDetail}]}];

    // 修复
    NSMutableArray *fixes = [NSMutableArray array];
    [fixes addObject:[self toggleRow:@"修复文件导入" key:@"fixFilePickerNew" detail:@""]];
    [fixes addObject:[self toggleRow:@"修复本地通知" key:@"fixLocalNotification" detail:@""]];
    if (osMajor >= 26) {
        [fixes addObject:[self toggleRow:@"修复后台处理任务"
            key:@"fixBackgroundTaskIdentifiers" detail:@""]];
    }
    [fixes addObject:[self toggleRow:@"使用LiveContainer的包名"
        key:@"doUseLCBundleId" detail:@""]];
    [sections addObject:@{@"header": @"修复",
        @"footer": @"通过使用LiveContainer的包名解决上述问题。", @"rows": fixes}];

    // 旋转锁定（仅 iPhone，照原生）
    if (UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPhone) {
        NSInteger orientation = [info[@"LCOrientationLock"] integerValue];
        [sections addObject:@{@"header": @"", @"footer": @"",
            @"rows": @[@{@"kind": @"orientation", @"title": @"旋转锁定",
                @"detail": orientation == 1 ? @"横屏"
                    : (orientation == 2 ? @"竖屏" : @"禁用")}]}];
    }

    // 隐藏 LC / TweakLoader
    NSMutableArray *loader = [NSMutableArray array];
    [loader addObject:[self toggleRow:@"从dyld API中隐藏LiveContainer"
        key:@"hideLiveContainer" detail:@""]];
    NSMutableDictionary *dontInject = [[self toggleRow:@"不注入TweakLoader"
        key:@"dontInjectTweakLoader" detail:@""] mutableCopy];
    dontInject[@"disabled"] = @([info[@"LCTweakLoaderCantInject"] boolValue]);
    [loader addObject:dontInject];
    if ([info[@"dontInjectTweakLoader"] boolValue]) {
        [loader addObject:[self toggleRow:@"不加载TweakLoader"
            key:@"dontLoadTweakLoader" detail:@""]];
    }
    [sections addObject:@{@"header": @"",
        @"footer": @"可能可以帮助绕过一些App的注入检测。", @"rows": loader}];

    // 兼容模式
    [sections addObject:@{@"header": @"",
        @"footer": @"引导系统以合适的分辨率显示应用。在 iPadOS 上，不原生支持 iPad 的应用会以 iPhone 模式显示。",
        @"rows": @[[self toggleRow:@"兼容模式" key:@"classicMode" detail:@""]]}];

    // 强制 SDK
    [sections addObject:@{@"header": @"",
        @"footer": @"强制指定SDK版本会使得系统库拥有App构建的SDK版本的行为。",
        @"rows": @[@{@"kind": @"toggle", @"title": @"强制指定SDK版本",
                     @"key": @"spoofSDKVersion", @"detail": @"",
                     @"on": @([info[@"spoofSDKVersion"] unsignedIntValue] != 0)}]}];

    // 旧修复文件导入
    [sections addObject:@{@"header": @"",
        @"footer": @"若导入文件时点击“打开”没有反应，可启用本选项。启用后所有导入的文件会被复制到App数据文件夹的Inbox目录下。",
        @"rows": @[[self toggleRow:@"(旧方法)修复文件导入"
            key:@"doSymlinkInbox" detail:@""]]}];

    // 强制重新签名
    [sections addObject:@{@"header": @"",
        @"footer": @"如果App启动时的报错包含“Invalid Signature”，则可以尝试强制重新签名。如果仍然报错，则可能需要刷新免JIT证书。",
        @"rows": @[@{@"kind": @"forceSign",
                     @"title": self.signing ? @"签名中…" : @"强制重新签名",
                     @"detail": @""}]}];

    // 统计
    NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
    formatter.dateStyle = NSDateFormatterShortStyle;
    formatter.timeStyle = NSDateFormatterMediumStyle;
    id lastLaunched = info[@"lastLaunched"];
    id installationDate = info[@"installationDate"];
    [sections addObject:@{@"header": @"统计", @"footer": @"", @"rows": @[
        @{@"kind": @"info", @"title": @"上次打开",
          @"detail": [lastLaunched isKindOfClass:[NSDate class]]
              ? [formatter stringFromDate:lastLaunched] : @"未知"},
        @{@"kind": @"info", @"title": @"安装时间",
          @"detail": [installationDate isKindOfClass:[NSDate class]]
              ? [formatter stringFromDate:installationDate] : @"未知"},
    ]}];

    self.sections = sections;
    [self.tableView reloadData];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return (NSInteger)self.sections.count;
}
- (NSInteger)tableView:(UITableView *)tableView
 numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)[self.sections[section][@"rows"] count];
}
- (NSString *)tableView:(UITableView *)tableView
titleForHeaderInSection:(NSInteger)section {
    NSString *header = self.sections[section][@"header"];
    return header.length > 0 ? header : nil;
}
- (NSString *)tableView:(UITableView *)tableView
titleForFooterInSection:(NSInteger)section {
    NSString *footer = self.sections[section][@"footer"];
    return footer.length > 0 ? footer : nil;
}
- (NSDictionary *)rowAt:(NSIndexPath *)indexPath {
    return self.sections[indexPath.section][@"rows"][indexPath.row];
}
- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView
        dequeueReusableCellWithIdentifier:@"LCNPAppSettingCell"];
    if (cell == nil) {
        cell = [[UITableViewCell alloc]
            initWithStyle:UITableViewCellStyleValue1
          reuseIdentifier:@"LCNPAppSettingCell"];
    }
    cell.accessoryView = nil;
    cell.accessoryType = UITableViewCellAccessoryNone;
    NSDictionary *row = [self rowAt:indexPath];
    cell.textLabel.text = row[@"title"];
    cell.detailTextLabel.text = row[@"detail"];
    BOOL disabled = [row[@"disabled"] boolValue];
    cell.textLabel.textColor = disabled
        ? [UIColor tertiaryLabelColor] : [UIColor labelColor];
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    if ([row[@"kind"] isEqualToString:@"toggle"]) {
        UISwitch *toggle = [[UISwitch alloc] initWithFrame:CGRectZero];
        toggle.on = [row[@"on"] boolValue];
        toggle.enabled = !disabled;
        toggle.tag = indexPath.section * 1000 + indexPath.row;
        [toggle addTarget:self action:@selector(handleToggle:)
         forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = toggle;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        cell.detailTextLabel.text = nil;
    } else if ([row[@"kind"] isEqualToString:@"container"] ||
               [row[@"kind"] isEqualToString:@"language"]) {
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    } else if ([row[@"kind"] isEqualToString:@"info"]) {
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    }
    return cell;
}

- (void)notifyChanged {
    [self rebuild];
    if (self.onChanged != nil) self.onChanged();
}
- (void)writeFailed:(UISwitch *)sender {
    if (sender != nil) sender.on = !sender.isOn;
    LCNPShowAlert(self, @"改不了", @"写入应用设置失败，请回 LC 原生界面操作。");
}

/// 读可执行文件 Mach-O 的 SDK 版本（照 LC setSpoofSDKVersion）。
- (uint32_t)executableSDKVersion {
    @try {
        NSDictionary *plist = [NSDictionary dictionaryWithContentsOfURL:
            [self.app.appURL URLByAppendingPathComponent:@"Info.plist"]];
        NSString *exec = LCNPStringFromObject(plist[@"CFBundleExecutable"]);
        if (exec.length == 0) return 0;
        NSData *data = [NSData dataWithContentsOfURL:
            [self.app.appURL URLByAppendingPathComponent:exec]
            options:NSDataReadingMappedIfSafe error:NULL];
        if (data.length < 32) return 0;
        const uint32_t *words = data.bytes;
        NSUInteger offset = 0;
        if (words[0] == 0xcafebabe || words[0] == 0xbebafeca) {
            // fat：找 arm64 切片（大端头）。count 封顶防乘法溢出。
            uint32_t count = CFSwapInt32BigToHost(words[1]);
            if (count > 64) return 0;
            for (uint32_t i = 0; i < count &&
                     data.length >= 8 + (NSUInteger)(i + 1) * 20; i++) {
                const uint32_t *arch = words + 2 + i * 5;
                if (CFSwapInt32BigToHost(arch[0]) == 0x0100000c) {
                    offset = CFSwapInt32BigToHost(arch[2]);
                    break;
                }
            }
            if (offset == 0 || offset + 32 > data.length) return 0;
            words = (const uint32_t *)((const uint8_t *)data.bytes + offset);
        }
        if (words[0] != 0xfeedfacf) return 0; // MH_MAGIC_64
        uint32_t ncmds = words[4];
        NSUInteger cursor = offset + 32;
        for (uint32_t i = 0; i < ncmds && cursor + 8 <= data.length; i++) {
            const uint32_t *cmd =
                (const uint32_t *)((const uint8_t *)data.bytes + cursor);
            // cmdsize 必须完整落在文件内；读 cmd[3] 前还要
            // 确认 cursor+16 不越界（截断文件 mapped 读取
            // 越界是硬崩溃，@try 抓不住）。
            if (cmd[1] < 8 || cmd[1] > data.length - cursor) break;
            if ((cmd[0] == 0x32 && cmd[1] >= 24) || // LC_BUILD_VERSION
                (cmd[0] == 0x24 && cmd[1] >= 16)) { // LC_VERSION_MIN_IPHONEOS
                if (cursor + 16 > data.length) return 0;
                return cmd[3]; // sdk
            }
            cursor += cmd[1];
        }
        return 0;
    } @catch (NSException *exception) {
        return 0;
    }
}

- (void)handleToggle:(UISwitch *)sender {
    @try {
        NSDictionary *row =
            self.sections[sender.tag / 1000][@"rows"][sender.tag % 1000];
        NSString *key = row[@"key"];
        BOOL on = sender.isOn;
        __weak typeof(self) weakSelf = self;
        if ([key isEqualToString:@"isLocked"] && !on) {
            // 照原生：取消锁定先验证，验证过连隐藏一起清。
            // 只清当前设置页这一个应用，其他应用 plist 不动。
            sender.on = YES;
            LCNPAppModel *targetApp = self.app;
            [LCNPEnv authenticateHiddenAppsWithCompletion:^(BOOL success) {
                if (!success || targetApp == nil) return;
                BOOL wasHidden =
                    [[LCNPEnv appInfoDictionaryForApp:targetApp][@"isHidden"]
                        boolValue];
                if (![LCNPEnv setAppInfoValue:@NO forKey:@"isLocked"
                                          app:targetApp]) {
                    return;
                }
                if (wasHidden &&
                    [LCNPEnv setAppInfoValue:@NO forKey:@"isHidden"
                                         app:targetApp]) {
                    targetApp.isHidden = NO;
                }
                [weakSelf notifyChanged];
            }];
            return;
        }
        BOOL success = NO;
        if ([key isEqualToString:@"spoofSDKVersion"]) {
            uint32_t value = 0;
            if (on) {
                value = [self executableSDKVersion];
                uint32_t minSDK = [self is32Bit] ? 0x20000 : 0xb0000;
                if (([self is32Bit] || value != 0) && value < minSDK) {
                    value = minSDK;
                }
            }
            success = [LCNPEnv setAppInfoValue:@(value) forKey:key app:self.app];
        } else if ([key isEqualToString:@"doUseLCBundleId"]) {
            success = [self setUseLCBundleId:on];
        } else {
            success = [LCNPEnv setAppInfoValue:@(on) forKey:key app:self.app];
            if (success && [key isEqualToString:@"dontInjectTweakLoader"]) {
                // 照原生：改注入要重打补丁。
                [LCNPEnv setAppInfoValue:@(-1) forKey:@"LCPatchRevision"
                                     app:self.app];
            }
            if (success && [key isEqualToString:@"classicMode"] && !on) {
                [LCNPEnv setAppInfoValue:nil forKey:@"LCClassicModeCache"
                                     app:self.app];
            }
        }
        if (!success) {
            [self writeFailed:sender];
            return;
        }
        if ([key isEqualToString:@"isHidden"]) {
            self.app.isHidden = on;
            if (on && self.app.folderName.length > 0) {
                // 只让桌面把这一个应用从临时显示名单摘掉重新藏回，
                // 其他已显示的隐藏应用不受影响。
                [[NSNotificationCenter defaultCenter]
                    postNotificationName:@"LCNPAppRehideRequested"
                                  object:nil
                                userInfo:@{@"folderName":
                                               self.app.folderName}];
            }
        }
        [self notifyChanged];
    } @catch (NSException *exception) {
        sender.on = !sender.isOn;
    }
}

/// 照 LC setDoUseLCBundleId：换 Info.plist 的 CFBundleIdentifier 并存原值。
/// 多步写任一步失败都回滚到操作前状态，绝不丢原包名：
/// 开启时当前已是 LC 包名不拿它覆盖已存原值；关闭时先写
/// Info.plist 成功再清原值。
- (BOOL)setUseLCBundleId:(BOOL)use {
    NSURL *infoURL = [self.app.appURL URLByAppendingPathComponent:@"Info.plist"];
    NSMutableDictionary *plist = LCNPReadPlistDict(infoURL);
    if (plist == nil) return NO;
    NSString *current = LCNPStringFromObject(plist[@"CFBundleIdentifier"]);
    NSString *lcBundleId = NSBundle.mainBundle.bundleIdentifier;
    NSString *storedOriginal =
        LCNPStringFromObject(self.info[@"LCOrignalBundleIdentifier"]);
    if (current.length == 0 || lcBundleId.length == 0) return NO;
    if (use) {
        BOOL plistChanged = ![current isEqualToString:lcBundleId];
        if (plistChanged) {
            // 先存真原值（当前包名），存失败不动 plist。
            if (![LCNPEnv setAppInfoValue:current
                                   forKey:@"LCOrignalBundleIdentifier"
                                      app:self.app]) {
                return NO;
            }
            plist[@"CFBundleIdentifier"] = lcBundleId;
            if (!LCNPWritePlistDict(plist, infoURL)) {
                // 回滚已存原值到操作前。
                [LCNPEnv setAppInfoValue:storedOriginal
                                   forKey:@"LCOrignalBundleIdentifier"
                                      app:self.app];
                return NO;
            }
        }
        // 当前已是 LC 包名：已存原值保持不动，只补开关标记。
        if (![LCNPEnv setAppInfoValue:@YES forKey:@"doUseLCBundleId"
                                  app:self.app]) {
            if (plistChanged) {
                plist[@"CFBundleIdentifier"] = current;
                LCNPWritePlistDict(plist, infoURL);
                [LCNPEnv setAppInfoValue:storedOriginal
                                   forKey:@"LCOrignalBundleIdentifier"
                                      app:self.app];
            }
            return NO;
        }
        return YES;
    }
    // 关闭：没有已存原值时，只有当前本就不是 LC 包名才算已关；
    // 当前是 LC 包名又找不到原值，报失败不假装关掉。
    if (storedOriginal.length == 0) {
        if ([current isEqualToString:lcBundleId]) return NO;
        return [LCNPEnv setAppInfoValue:@NO forKey:@"doUseLCBundleId"
                                     app:self.app];
    }
    plist[@"CFBundleIdentifier"] = storedOriginal;
    if (!LCNPWritePlistDict(plist, infoURL)) return NO;
    // plist 已恢复原包名，这时才清已存原值；清失败回滚 plist。
    if (![LCNPEnv setAppInfoValue:nil
                           forKey:@"LCOrignalBundleIdentifier"
                              app:self.app]) {
        plist[@"CFBundleIdentifier"] = current;
        LCNPWritePlistDict(plist, infoURL);
        return NO;
    }
    if (![LCNPEnv setAppInfoValue:@NO forKey:@"doUseLCBundleId"
                              app:self.app]) {
        plist[@"CFBundleIdentifier"] = current;
        LCNPWritePlistDict(plist, infoURL);
        [LCNPEnv setAppInfoValue:storedOriginal
                           forKey:@"LCOrignalBundleIdentifier"
                              app:self.app];
        return NO;
    }
    return YES;
}

- (void)presentChoiceTitle:(NSString *)title
                   options:(NSArray<NSDictionary *> *)options
                  selected:(NSString *)selected
                    source:(UIView *)source
                    handler:(void (^)(NSString *value))handler {
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:title message:nil
                  preferredStyle:UIAlertControllerStyleActionSheet];
    for (NSDictionary *option in options) {
        NSString *value = option[@"value"];
        NSString *label = option[@"title"];
        if ([value isEqualToString:selected ?: @""]) {
            label = [@"✓ " stringByAppendingString:label];
        }
        [sheet addAction:[UIAlertAction actionWithTitle:label
            style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *action) { handler(value); }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消"
        style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = source;
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)addContainerWithFolder:(NSString *)folder
                          name:(NSString *)name
                  bookmarkData:(NSData *)bookmarkData
                   externalURL:(NSURL *)externalURL {
    // folderName 重名拒绝：同名两条记录会让默认/解绑/详情串扰。
    for (NSDictionary *item in LCNPRawContainers(self.app)) {
        if ([LCNPStringFromObject(item[@"folderName"])
                isEqualToString:folder]) {
            LCNPShowAlert(self, @"加不了",
                [NSString stringWithFormat:
                    @"已有同名容器文件夹「%@」，不能重复添加。", folder]);
            return;
        }
    }
    NSMutableDictionary *entry = [@{@"folderName": folder,
                                    @"name": name ?: folder} mutableCopy];
    if (bookmarkData != nil) entry[@"bookmarkData"] = bookmarkData;
    NSMutableArray<NSDictionary *> *containers =
        [LCNPRawContainers(self.app) mutableCopy];
    // LCNPRawContainers 兜底项（无 LCContainers 时）也要落盘，照原生升级。
    [containers addObject:entry];
    if (!LCNPSetContainers(self.app, containers)) {
        [self writeFailed:nil];
        return;
    }
    NSURL *url = externalURL ?: LCNPContainerURL(self.app, entry);
    if (url != nil) {
        NSURL *plistURL = [url URLByAppendingPathComponent:@"LCContainerInfo.plist"];
        if (![[NSFileManager defaultManager] fileExistsAtPath:plistURL.path]) {
            NSInteger group = LCNPFreeKeychainGroupId(self.app);
            if (!LCNPWritePlistDict(@{
                    @"appIdentifier": self.app.bundleId ?: @"",
                    @"name": name ?: folder,
                    @"keychainGroupId": @(group >= 0 ? group : 0),
                    @"isolateAppGroup": @NO,
                    @"spoofIdentifierForVendor": @NO,
                }, plistURL)) {
                LCNPShowAlert(self, @"加不了",
                              @"容器信息写入失败，容器未完全添加。");
            }
        }
    }
    if (LCNPStringFromObject(self.info[@"LCDataUUID"]).length == 0) {
        if ([LCNPEnv setAppInfoValue:folder forKey:@"LCDataUUID"
                                 app:self.app]) {
            self.app.dataUUID = folder;
        } else {
            LCNPShowAlert(self, @"改不了",
                          @"写入默认容器失败，请在容器详情里手动设置。");
        }
    }
    [self notifyChanged];
}

- (void)forceSign {
    if (self.signing) return;
    __weak typeof(self) weakSelf = self;
    void (^start)(void) = ^{
        Class cls = NSClassFromString(@"LCAppInfo");
        SEL initSel = NSSelectorFromString(@"initWithBundlePath:");
        SEL signSel = NSSelectorFromString(
            @"patchExecAndSignIfNeedWithCompletionHandler:progressHandler:forceSign:");
        if (!LCNPInstanceMethodSignatureMatches(cls, initSel, "@@:@") ||
            !LCNPInstanceMethodSignatureMatches(cls, signSel,
                                                 "v@:@?@?B|v@:@?@?c|v@:@@B|v@:@@c")) {
            LCNPShowAlert(weakSelf, @"签不了",
                          @"宿主里找不到签名入口，请回 LC 原生界面操作。");
            return;
        }
        weakSelf.signing = YES;
        [weakSelf rebuild];
        id appInfo = ((id (*)(id, SEL, id))objc_msgSend)(
            [cls alloc], initSel, weakSelf.app.appURL.path);
        weakSelf.forceSignHostObject = appInfo;
        __block BOOL delivered = NO;
        void (^completion)(BOOL, NSString *) = ^(BOOL success, NSString *error) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (delivered) return;
                delivered = YES;
                weakSelf.signing = NO;
                weakSelf.forceSignHostObject = nil;
                [weakSelf rebuild];
                if (success) {
                    LCNPShowAlert(weakSelf, @"签名完成",
                                  @"应用已强制重新签名。");
                } else {
                    LCNPShowAlert(weakSelf, @"签名失败",
                                  error.length > 0 ? error : @"未知错误");
                }
            });
        };
        // 看门狗：宿主不回调 120 秒超时复位，不永久卡「签名中」。
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
            (int64_t)(120 * NSEC_PER_SEC)),
            dispatch_get_main_queue(), ^{
            completion(NO, @"签名超时，宿主没有返回结果，请重试。");
        });
        ((void (*)(id, SEL, id, id, BOOL))objc_msgSend)(
            appInfo, signSel, completion, nil, YES);
    };
    if ([self.info[@"dontSign"] boolValue]) {
        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:@"强制重新签名"
                             message:@"此App未被签名，你确定要签名吗？"
                      preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"取消"
            style:UIAlertActionStyleCancel handler:nil]];
        [alert addAction:[UIAlertAction actionWithTitle:@"确定"
            style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
                if (![LCNPEnv setAppInfoValue:@NO forKey:@"dontSign"
                                          app:weakSelf.app]) {
                    [weakSelf writeFailed:nil];
                    return;
                }
                start();
            }]];
        [self presentViewController:alert animated:YES completion:nil];
    } else {
        start();
    }
}

#pragma mark 文件选择（JIT 脚本 / 外部容器）

- (void)documentPicker:(UIDocumentPickerViewController *)controller
    didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *url = urls.firstObject;
    if (url == nil) return;
    if (self.pickingJITScript) {
        self.pickingJITScript = NO;
        BOOL scoped = [url startAccessingSecurityScopedResource];
        NSData *data = [NSData dataWithContentsOfURL:url];
        if (scoped) [url stopAccessingSecurityScopedResource];
        if (data.length == 0 ||
            ![LCNPEnv setAppInfoValue:[data base64EncodedStringWithOptions:0]
                               forKey:@"jitLaunchScriptJs" app:self.app]) {
            LCNPShowAlert(self, @"读不了", @"JIT 脚本读取失败。");
            return;
        }
        [self notifyChanged];
        return;
    }
    // 外部容器
    BOOL scoped = [url startAccessingSecurityScopedResource];
    NSArray *contents = [[NSFileManager defaultManager]
        contentsOfDirectoryAtPath:url.path error:NULL];
    if (contents == nil) {
        if (scoped) [url stopAccessingSecurityScopedResource];
        LCNPShowAlert(self, @"打不开", @"选的文件夹读不了。");
        return;
    }
    NSError *error = nil;
    NSData *bookmark = [url bookmarkDataWithOptions:0
                     includingResourceValuesForKeys:nil
                                      relativeToURL:nil error:&error];
    if (bookmark.length == 0) {
        if (scoped) [url stopAccessingSecurityScopedResource];
        LCNPShowAlert(self, @"加不了", @"无法为所选文件夹生成书签。");
        return;
    }
    NSString *folder = url.lastPathComponent;
    NSDictionary *existing = LCNPReadPlistDict(
        [url URLByAppendingPathComponent:@"LCContainerInfo.plist"]);
    NSString *name = LCNPStringFromObject(existing[@"name"]) ?: folder;
    [self addContainerWithFolder:folder name:name
                    bookmarkData:bookmark externalURL:url];
    if (scoped) [url stopAccessingSecurityScopedResource];
}
- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller {
    self.pickingJITScript = NO;
}

- (void)tableView:(UITableView *)tableView
didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSDictionary *row = [self rowAt:indexPath];
    NSString *kind = row[@"kind"];
    UITableViewCell *cell = [tableView cellForRowAtIndexPath:indexPath];
    __weak typeof(self) weakSelf = self;
    if ([kind isEqualToString:@"copy"]) {
        [UIPasteboard generalPasteboard].string = row[@"detail"];
        LCNPShowAlert(self, @"已复制", row[@"detail"]);
    } else if ([kind isEqualToString:@"remark"]) {
        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:@"备注" message:nil
                      preferredStyle:UIAlertControllerStyleAlert];
        [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
            field.placeholder = @"输入备注...";
            field.text = LCNPStringFromObject(weakSelf.info[@"remark"]);
        }];
        [alert addAction:[UIAlertAction actionWithTitle:@"取消"
            style:UIAlertActionStyleCancel handler:nil]];
        [alert addAction:[UIAlertAction actionWithTitle:@"保存"
            style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
                NSString *text = alert.textFields.firstObject.text ?: @"";
                BOOL ok = [LCNPEnv
                    setAppInfoValue:text.length > 0 ? text : nil
                             forKey:@"remark" app:weakSelf.app];
                if (!ok) { [weakSelf writeFailed:nil]; return; }
                [weakSelf notifyChanged];
            }]];
        [self presentViewController:alert animated:YES completion:nil];
    } else if ([kind isEqualToString:@"tweakFolder"]) {
        NSMutableArray<NSDictionary *> *options = [NSMutableArray array];
        [options addObject:@{@"title": @"无", @"value": @""}];
        for (NSString *name in [self tweakFolderNames]) {
            [options addObject:@{@"title": name, @"value": name}];
        }
        NSString *current =
            LCNPStringFromObject(self.info[@"LCTweakFolder"]) ?: @"";
        [self presentChoiceTitle:@"模块文件夹" options:options
                        selected:current source:cell
                         handler:^(NSString *value) {
            BOOL ok = [LCNPEnv
                setAppInfoValue:value.length > 0 ? value : nil
                         forKey:@"LCTweakFolder" app:weakSelf.app];
            if (!ok) { [weakSelf writeFailed:nil]; return; }
            [weakSelf notifyChanged];
        }];
    } else if ([kind isEqualToString:@"convert"]) {
        LCNPShowAlert(self, row[@"title"],
            [self isShared]
                ? @"将App转换为私有App允许您在文件App中访问其数据和模块，但它不能由其他LiveContainers运行。整包搬移不在插件里做，请回 LC 原生界面操作。"
                : @"将App移动到AppGroup以允许其他LiveContainers运行此App，并保留其所有数据和模块。整包搬移不在插件里做，请回 LC 原生界面操作。");
    } else if ([kind isEqualToString:@"container"]) {
        LCNPContainerViewController *vc = [[LCNPContainerViewController alloc]
            initWithApp:self.app container:row[@"container"]
              onChanged:^{ [weakSelf notifyChanged]; }];
        [self.navigationController pushViewController:vc animated:YES];
    } else if ([kind isEqualToString:@"newContainer"]) {
        NSString *uuid = [NSUUID UUID].UUIDString;
        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:@"输入容器名称" message:nil
                      preferredStyle:UIAlertControllerStyleAlert];
        [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
            field.text = uuid;
        }];
        [alert addAction:[UIAlertAction actionWithTitle:@"取消"
            style:UIAlertActionStyleCancel handler:nil]];
        [alert addAction:[UIAlertAction actionWithTitle:@"创建"
            style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
                NSString *name = alert.textFields.firstObject.text ?: @"";
                if (name.length == 0) return;
                NSURL *root = LCNPAppDataRootURL(weakSelf.app);
                NSURL *dest = [root URLByAppendingPathComponent:uuid
                                                   isDirectory:YES];
                NSError *error = nil;
                if (root == nil ||
                    ![[NSFileManager defaultManager]
                        createDirectoryAtURL:dest
                        withIntermediateDirectories:YES
                                         attributes:nil error:&error]) {
                    LCNPShowAlert(weakSelf, @"创建失败",
                                  error.localizedDescription ?: @"未知错误");
                    return;
                }
                [weakSelf addContainerWithFolder:uuid name:name
                                    bookmarkData:nil externalURL:dest];
            }]];
        [self presentViewController:alert animated:YES completion:nil];
    } else if ([kind isEqualToString:@"externalContainer"]) {
        self.pickingJITScript = NO;
        UIDocumentPickerViewController *picker =
            [[UIDocumentPickerViewController alloc]
                initForOpeningContentTypes:@[UTTypeFolder] asCopy:NO];
        picker.delegate = self;
        picker.allowsMultipleSelection = NO;
        [self presentViewController:picker animated:YES completion:nil];
    } else if ([kind isEqualToString:@"unusedContainer"]) {
        NSURL *root = LCNPAppDataRootURL(self.app);
        NSMutableSet<NSString *> *bound = [NSMutableSet set];
        for (LCNPAppModel *other in [LCNPEnv scanApps]) {
            for (NSDictionary *container in LCNPRawContainers(other)) {
                [bound addObject:container[@"folderName"]];
            }
        }
        NSMutableArray<NSDictionary *> *options = [NSMutableArray array];
        for (NSString *name in [[NSFileManager defaultManager]
                 contentsOfDirectoryAtPath:root.path error:NULL]) {
            if ([bound containsObject:name]) continue;
            NSURL *url = [root URLByAppendingPathComponent:name isDirectory:YES];
            BOOL isDir = NO;
            if (![[NSFileManager defaultManager] fileExistsAtPath:url.path
                                                      isDirectory:&isDir] ||
                !isDir) continue;
            NSDictionary *info = LCNPReadPlistDict(
                [url URLByAppendingPathComponent:@"LCContainerInfo.plist"]);
            NSString *displayName =
                LCNPStringFromObject(info[@"name"]) ?: name;
            NSString *owner =
                LCNPStringFromObject(info[@"appIdentifier"]) ?: @"未知App";
            [options addObject:@{@"title": displayName,
                                 @"detail": [NSString stringWithFormat:
                                     @"%@ - %@", name, owner],
                                 @"value": name}];
        }
        LCNPPickerListViewController *vc =
            [[LCNPPickerListViewController alloc]
                initWithStyle:UITableViewStyleInsetGrouped];
        vc.title = @"选择未使用的容器";
        vc.options = options;
        vc.onPick = ^(NSString *folder) {
            NSURL *url = [root URLByAppendingPathComponent:folder
                                              isDirectory:YES];
            NSDictionary *info = LCNPReadPlistDict(
                [url URLByAppendingPathComponent:@"LCContainerInfo.plist"]);
            NSString *name = LCNPStringFromObject(info[@"name"]) ?: folder;
            [weakSelf addContainerWithFolder:folder name:name
                                bookmarkData:nil externalURL:url];
        };
        [self.navigationController pushViewController:vc animated:YES];
    } else if ([kind isEqualToString:@"jitScript"]) {
        NSString *script = LCNPStringFromObject(self.info[@"jitLaunchScriptJs"]);
        if (script.length > 0) {
            UIAlertController *sheet = [UIAlertController
                alertControllerWithTitle:@"JIT启动脚本" message:nil
                          preferredStyle:UIAlertControllerStyleActionSheet];
            [sheet addAction:[UIAlertAction actionWithTitle:@"更换脚本"
                style:UIAlertActionStyleDefault
                handler:^(UIAlertAction *action) {
                    [weakSelf pickJITScript];
                }]];
            [sheet addAction:[UIAlertAction actionWithTitle:@"清除脚本"
                style:UIAlertActionStyleDestructive
                handler:^(UIAlertAction *action) {
                    if (![LCNPEnv setAppInfoValue:nil
                                           forKey:@"jitLaunchScriptJs"
                                              app:weakSelf.app]) {
                        [weakSelf writeFailed:nil];
                        return;
                    }
                    [weakSelf notifyChanged];
                }]];
            [sheet addAction:[UIAlertAction actionWithTitle:@"取消"
                style:UIAlertActionStyleCancel handler:nil]];
            sheet.popoverPresentationController.sourceView = cell;
            [self presentViewController:sheet animated:YES completion:nil];
        } else {
            [self pickJITScript];
        }
    } else if ([kind isEqualToString:@"emulator"]) {
        NSMutableArray<NSDictionary *> *options = [NSMutableArray array];
        [options addObject:@{@"title": @"默认", @"value": @""}];
        for (LCNPAppModel *other in [LCNPEnv scanApps]) {
            if ([[LCNPEnv appInfoDictionaryForApp:other][@"is32bitEmulator"]
                    boolValue]) {
                [options addObject:@{@"title": other.displayName ?: other.folderName,
                                     @"value": other.folderName ?: @""}];
            }
        }
        [self presentChoiceTitle:@"32位模拟器" options:options
            selected:LCNPStringFromObject(self.info[@"selected32BitEmulator"]) ?: @""
              source:cell handler:^(NSString *value) {
            BOOL ok = [LCNPEnv
                setAppInfoValue:value.length > 0 ? value : nil
                         forKey:@"selected32BitEmulator" app:weakSelf.app];
            if (!ok) { [weakSelf writeFailed:nil]; return; }
            [weakSelf notifyChanged];
        }];
    } else if ([kind isEqualToString:@"multitask"]) {
        [self presentChoiceTitle:@"多任务" options:@[
            @{@"title": @"默认", @"value": @"0"},
            @{@"title": @"否", @"value": @"1"},
            @{@"title": @"是", @"value": @"2"},
        ] selected:[NSString stringWithFormat:@"%ld",
                        (long)[self.info[@"MultitaskSpecified"] integerValue]]
          source:cell handler:^(NSString *value) {
            BOOL ok = [LCNPEnv setAppInfoValue:@(value.integerValue)
                                         forKey:@"MultitaskSpecified"
                                            app:weakSelf.app];
            if (!ok) { [weakSelf writeFailed:nil]; return; }
            [weakSelf notifyChanged];
        }];
    } else if ([kind isEqualToString:@"language"]) {
        NSMutableArray<NSDictionary *> *options = [NSMutableArray array];
        [options addObject:@{@"title": @"自动", @"detail": @"", @"value": @""}];
        for (NSString *name in [[NSFileManager defaultManager]
                 contentsOfDirectoryAtPath:self.app.appURL.path error:NULL]) {
            if (![name hasSuffix:@".lproj"]) continue;
            NSString *code = [name stringByDeletingPathExtension];
            if ([code isEqualToString:@"Base"]) continue;
            NSString *localized = [[NSLocale localeWithLocaleIdentifier:code]
                displayNameForKey:NSLocaleIdentifier value:code] ?: code;
            NSString *current = [[NSLocale currentLocale]
                displayNameForKey:NSLocaleIdentifier value:code] ?: @"";
            [options addObject:@{@"title": localized,
                                 @"detail": [NSString stringWithFormat:
                                     @"%@ - %@", current, code],
                                 @"value": code}];
        }
        LCNPPickerListViewController *vc =
            [[LCNPPickerListViewController alloc]
                initWithStyle:UITableViewStyleInsetGrouped];
        vc.title = @"语言";
        vc.options = options;
        vc.selectedValue =
            LCNPStringFromObject(self.info[@"LCSelectedLanguage"]) ?: @"";
        vc.onPick = ^(NSString *value) {
            BOOL ok = [LCNPEnv
                setAppInfoValue:value.length > 0 ? value : nil
                         forKey:@"LCSelectedLanguage" app:weakSelf.app];
            if (!ok) { [weakSelf writeFailed:nil]; return; }
            [weakSelf notifyChanged];
        };
        [self.navigationController pushViewController:vc animated:YES];
    } else if ([kind isEqualToString:@"orientation"]) {
        [self presentChoiceTitle:@"旋转锁定" options:@[
            @{@"title": @"禁用", @"value": @"0"},
            @{@"title": @"横屏", @"value": @"1"},
            @{@"title": @"竖屏", @"value": @"2"},
        ] selected:[NSString stringWithFormat:@"%ld",
                        (long)[self.info[@"LCOrientationLock"] integerValue]]
          source:cell handler:^(NSString *value) {
            BOOL ok = [LCNPEnv setAppInfoValue:@(value.integerValue)
                                         forKey:@"LCOrientationLock"
                                            app:weakSelf.app];
            if (!ok) { [weakSelf writeFailed:nil]; return; }
            [weakSelf notifyChanged];
        }];
    } else if ([kind isEqualToString:@"forceSign"]) {
        [self forceSign];
    }
}

- (void)pickJITScript {
    self.pickingJITScript = YES;
    UTType *jsType = [UTType typeWithIdentifier:@"com.netscape.javascript-source"]
        ?: UTTypeData;
    UIDocumentPickerViewController *picker =
        [[UIDocumentPickerViewController alloc]
            initForOpeningContentTypes:@[jsType] asCopy:YES];
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    [self presentViewController:picker animated:YES completion:nil];
}

@end
