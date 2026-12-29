// LCNPSettings.h
// LC原生插件（LC-iOSNative）v1.2
// 功能开关（存插件自己的 defaults；全部默认开）与
// iOS 原生列表风设置界面、更新检查。

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import "LCNPCommon.h"

NS_ASSUME_NONNULL_BEGIN

/// 桌面布局：两套。0 为极简图标桌面（原原生桌面），1 为 iOS 桌面网格。
/// 未保存过选择时默认极简图标桌面；已保存的选择不覆盖。
/// 已删布局的旧存值 2/3/4/5/6/7/8 读取时迁移到 iOS 桌面网格；保留数值
/// 不重排，避免已保存的布局因枚举变化而串位。
typedef NS_ENUM(NSInteger, LCNPDesktopLayoutMode) {
    LCNPDesktopLayoutModeNative = 0,          // 极简图标桌面
    LCNPDesktopLayoutModeSanHeYiGrid = 1,    // iOS 桌面网格
};

/// 功能开关（桌面默认常开、无开关）。全部未选过时默认开、已选尊重存值，
/// 悬浮球已手动关过保持关；读取防御性，任何异常按各自默认处理，绝不因开关判断闪退。
@interface LCNPSettings : NSObject

+ (BOOL)launchAnimationEnabled;
+ (BOOL)floatingBallEnabled;
+ (BOOL)dockEnabled;
+ (BOOL)searchEnabled;
/// 后台保活（三合一同款设置）：LC 切到后台（回微信等）时播无声音频
/// 防系统回收客体，回前台自动停播。功能开关默认开；保活时长
/// 选项：无限（默认）/15/30 分钟/1/2/4 小时；最小化省电保护默认开（宿主里
/// 任务关完自动停保活，客体进程里由该应用自己播、关掉即停）。
+ (BOOL)backgroundKeepAliveEnabled;
+ (CGFloat)backgroundKeepAliveMinutes;
+ (BOOL)backgroundKeepAlivePowerSaveEnabled;
/// 卡片智能取色（iOS 桌面网格的卡片底按应用图标主色染色，
/// 极简图标桌面无卡片不受影响）。默认开。
+ (BOOL)cardSmartTintEnabled;
+ (LCNPDesktopLayoutMode)desktopLayoutMode;
+ (NSString *)nameForDesktopLayoutMode:(LCNPDesktopLayoutMode)mode;
/// 布局密度：0 标准 / 1 舒适（紧凑档已删）。
/// 未保存过选择时默认舒适（默认极简图标桌面即舒适密度）；已保存的选择不覆盖；已删紧凑/超紧凑的旧存值 2/3 读取时迁移到标准，其余无效值回落舒适。
+ (NSInteger)desktopLayoutDensity;
+ (NSString *)nameForDesktopLayoutDensity:(NSInteger)density;
+ (CGFloat)desktopLayoutDensityFactor;

+ (void)setLaunchAnimationEnabled:(BOOL)enabled;
+ (void)setFloatingBallEnabled:(BOOL)enabled;
/// 原悬浮球外观/闲置设置（旧键名，尊重旧存值）：大小默认 60（36–72，竖列图标跟随同大）、
/// 不透明度默认 80%（选项 30%/50%/80%/100%，未选过默认 80%，已选尊重存值）、贴边露半默认开（等待 5 秒）、
/// 闲置隐藏默认开（等待 10 秒直接隐藏，摸屏恢复）、红点闪烁默认开；等待秒数已选过尊重存值。
+ (CGFloat)floatingBallDiameter;
+ (CGFloat)floatingBallOpacity;
+ (BOOL)floatingBallIdleHideEnabled;
+ (NSTimeInterval)floatingBallIdleHideDelay;
+ (BOOL)floatingBallEdgeSnapEnabled;
+ (NSTimeInterval)floatingBallEdgeSnapDelay;
+ (BOOL)floatingBallRedDotBlinkEnabled;
+ (void)setFloatingBallDiameter:(CGFloat)diameter;
+ (void)setFloatingBallOpacity:(CGFloat)opacity;
+ (void)setFloatingBallIdleHideEnabled:(BOOL)enabled;
+ (void)setFloatingBallIdleHideDelay:(NSTimeInterval)delay;
+ (void)setFloatingBallEdgeSnapEnabled:(BOOL)enabled;
+ (void)setFloatingBallEdgeSnapDelay:(NSTimeInterval)delay;
+ (void)setFloatingBallRedDotBlinkEnabled:(BOOL)enabled;
+ (void)setDockEnabled:(BOOL)enabled;
+ (void)setSearchEnabled:(BOOL)enabled;
+ (void)setBackgroundKeepAliveEnabled:(BOOL)enabled;
+ (void)setBackgroundKeepAliveMinutes:(CGFloat)minutes;
+ (void)setBackgroundKeepAlivePowerSaveEnabled:(BOOL)enabled;
+ (void)setCardSmartTintEnabled:(BOOL)enabled;
+ (void)setDesktopLayoutMode:(LCNPDesktopLayoutMode)mode;
+ (void)setDesktopLayoutDensity:(NSInteger)density;

/// 内置壁纸今日 9 套（27 套池每天随机抽，程序绘制）：每项含 id / scene / name / colors。
+ (NSArray<NSDictionary *> *)wallpaperThemes;
/// 换一批：真随机重抽 9 套并返回。
+ (NSArray<NSDictionary *> *)refreshWallpaperThemes;
/// 已选主题 id（没选过或已恢复默认返回 nil）；选择双写 defaults 记住。
+ (nullable NSString *)selectedWallpaperThemeID;
+ (nullable NSString *)selectedWallpaperThemeName;
/// 当前主题渐变色（未选主题返回 nil，桌面用默认渐变）。
+ (nullable NSArray<UIColor *> *)selectedWallpaperThemeColors;
/// 当前主题代表色（渐变中间色）；未选主题返回 nil。
+ (nullable UIColor *)selectedWallpaperThemeAccentColor;
+ (void)setSelectedWallpaperThemeID:(nullable NSString *)themeID;
/// 桌面背景不透明度：默认 100%，可调 20%–100%，已选过尊重存值。
/// 自定义图片、主题与默认渐变统一生效；越低背景越透、越暗。
+ (CGFloat)wallpaperOpacity;
+ (void)setWallpaperOpacity:(CGFloat)opacity;
/// 程序绘制的风景主题图（旧主题 id 自动映射）；未选/无效返回 nil。
+ (nullable UIImage *)wallpaperThemeImageForID:(nullable NSString *)themeID
                                           size:(CGSize)size;
+ (nullable UIImage *)selectedWallpaperThemeImageWithSize:(CGSize)size;

+ (nullable NSData *)customWallpaperData;
/// 保存/清除自定义背景。图片写文件（不塞 NSUserDefaults，避免大图同步失败），
/// 动态 GIF 原样存 wallpaper.gif、静态图存 wallpaper.jpg，两者只留一份。
/// 成功返回 YES，调用方失败时给中文提示。
+ (BOOL)setCustomWallpaperData:(nullable NSData *)data;
/// 是否为多帧动态 GIF（单帧 GIF 按静态图处理）。
+ (BOOL)isAnimatedGIFData:(nullable NSData *)data;
/// 壁纸数据解码：动态 GIF 返回可直接给 UIImageView 播放的动画图
/// （帧数与长边封顶防爆内存），静态图按长边缩图后返回。
+ (nullable UIImage *)wallpaperImageFromData:(nullable NSData *)data
                                maxLongEdge:(CGFloat)maxLongEdge;

@end

/// 设置页（iOS 原生分组列表风）：功能开关（悬浮球入口、开关与原生设置入口）、检查更新、
/// 当前版本与仓库地址、LC 原生界面。桌面「设置」图标点开，
/// 软件源/模块桌面伪应用进入、返回回桌面；左上角回桌面。
@interface LCNPSettingsViewController : UITableViewController
@property (nonatomic, copy, nullable) void (^onBackToDesktop)(void);
@property (nonatomic, copy, nullable) void (^onOpenFloatingBall)(void);
- (void)lcnp_refreshPage;
/// 「检测更新」开关是否开启（未保存过选择时默认开）。
+ (BOOL)lcnp_autoCheckUpdateEnabled;
/// 桌面默认打开时自动检测插件更新：仅开关开启时才查，
/// 每进程只自动查一次；有新版且未跳过才从桌面弹窗。
/// 开关关着不查，也不占用本进程的自动检测机会，
/// 之后打开开关回桌面仍可触发。手动检查不受开关限制。
- (void)lcnp_autoCheckPluginUpdateFromViewController:
    (UIViewController *)presenter;
@end

/// 悬浮球设置页：开关与手势、大小与不透明度，贴边吸附/闲置隐藏/红点闪烁三开关一排，
/// 大小与不透明度一排两列、吸附与隐藏等待一排两列，点列弹出选项，不直接显示。
@interface LCNPFloatingBallSettingsViewController : UITableViewController
- (void)lcnp_refreshPage;
@end

/// 后台保活设置页（三合一同款）：功能开关、保活时长、最小化省电保护。
@interface LCNPKeepAliveSettingsViewController : UITableViewController
- (void)lcnp_refreshPage;
@end

/// 软件源管理（照 Jonny SourceBox 四页：软件源 / 应用 / 更新 / 下载）：
/// 源列表与 LC 已添加源同步，含搜索、多选批量、更新检查、分段下载与派发安装。
@interface LCNPSourcesViewController : UIViewController
/// 桌面「软件源」伪应用进入时返回桌面（不再回设置）。
@property (nonatomic, copy, nullable) void (^onBackToDesktop)(void);
- (void)lcnp_refreshPage;
/// 重新拉全部源（App 更新页下拉刷新用）；全部完成（成功或失败）后回调，
/// 成功时源应用信息已全量存好并广播 LCNPSourceVersionsUpdated。
- (void)refreshAllSourcesWithCompletion:
    (nullable void (^)(BOOL success, NSString *_Nullable errorMessage))completion;
/// 商店 App 更新与软件源「更新」页同一条目、同一下载安装流程：
/// 按已安装真实包名找统一更新候选，走源内下载引擎入队（分段下载、
/// 断点续传、下载后交 LC 安装），不另拼 LC 安装链接。点按动作与源内
/// 更新胶囊一致：未下载入队、下载中暂停、已暂停/失败续传、排队优先、
/// 安装失败重新发送。state 含 kind/progress（preparing/queued/
/// downloading/paused/installing/downloadFailed/installFailed）。
- (void)performUpdateActionForBundleID:(NSString *)bundleID
                               version:(nullable NSString *)version
                            completion:(nullable void (^)(
                                NSDictionary *_Nullable state,
                                NSString *_Nullable errorMessage))completion;
/// 该更新当前下载状态（无任务返回 nil，商店按钮显示「更新」）。
- (nullable NSDictionary *)updateDownloadStateForBundleID:(NSString *)bundleID
                                                  version:(nullable NSString *)version;
/// 桌面安装中效果用的任务快照：只读已发布快照与进度指标，
/// 不等引擎队列、不扫目录。每项含 jobID/kind/progress/
/// folderName/bundleId/sourceBundleId/realBundleId/appName/
/// iconURL/version，图标已缓存时另带 iconImage。
/// kind 为 queued/preparing/downloading/paused/installing。
+ (NSArray<NSDictionary *> *)desktopInstallStatesSnapshot;
@end

/// App 更新页（原生 App Store 风）：可用更新就是软件源「更新」页同一批
/// 更新，按钮「更新」走源内同一下载安装流程，点后原地变进度圈显示
/// 下载进度（不弹确认框）；最近更新按钮「打开」清蓝点。
/// 下拉刷新重新拉全部源，无新版显示已是最新。
@interface LCNPAppUpdatesViewController : UIViewController
@property (nonatomic, strong) NSArray<LCNPAppModel *> *installedApps;
@property (nonatomic, copy, nullable) void (^onBackToDesktop)(void);
@property (nonatomic, copy, nullable) void (^onOpenApp)(LCNPAppModel *app);
@property (nonatomic, copy, nullable) void (^onRefreshSources)
    (void (^completion)(BOOL success, NSString *_Nullable errorMessage));
/// 查该更新下载状态给进度圈（无任务返回 nil）。
@property (nonatomic, copy, nullable) NSDictionary *_Nullable
    (^onQuerySourceUpdateState)(NSString *bundleID,
                                NSString *_Nullable version);
- (void)lcnp_refreshPage;
@end

/// 模块页（iOS 原生列表风）：Tweaks 目录 dylib 列表，可启用/停用（.disabled 后缀机制）。
@interface LCNPModulesViewController : UITableViewController
/// 桌面「模块」伪应用进入时返回桌面（不再回设置）。
@property (nonatomic, copy, nullable) void (^onBackToDesktop)(void);
- (void)lcnp_refreshPage;
/// 宿主启动时双目录同步：手动在文件夹里改/删模块后重开 LC，
/// 不等打开模块页就先对齐双目录，免客体加载旧副本/已删模块。
+ (void)syncModuleMirrorsAtHostStartup;
@end

/// 应用设置（对照 LC 原生 LCAppSettingsView 全项）：数据/容器/辅助进程/JIT/
/// 锁定隐藏/多任务/语言/修复/旋转/隐藏LC与TweakLoader/兼容/SDK/强签/统计，
/// 写 LCAppInfo.plist 与容器文件；共享私有转换如实回原生界面操作。
/// 长按图标 LC 原生菜单「设置」打开。
@interface LCNPAppSettingsViewController : UITableViewController
@property (nonatomic, strong) LCNPAppModel *app;
@property (nonatomic, copy, nullable) void (^onChanged)(void);
- (instancetype)initWithApp:(LCNPAppModel *)app;
@end

NS_ASSUME_NONNULL_END
