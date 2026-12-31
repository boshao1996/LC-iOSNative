// LCNPCommon.h
// LC原生插件（LC-iOSNative）v1.2
// 宿主判定、私有 API 防御调用、应用模型与扫描、启动与回首页。
// 只用公开 UIKit/Foundation API；私有 API 一律运行时防御调用。

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>

NS_ASSUME_NONNULL_BEGIN

/// 插件版本号（显示用）。
extern NSString *const LCNPVersion;
/// 插件显示名。
extern NSString *const LCNPDisplayName;
/// 数值夹取（全插件唯一一份，桌面/悬浮球共用）。
static inline CGFloat LCNPClamp(CGFloat value, CGFloat low, CGFloat high) {
    return MAX(low, MIN(high, value));
}
/// NSUserDefaults 键前缀。
extern NSString *const LCNPDefaultsPrefix;

/// 日夜间模式（外观）：跟随系统 / 浅色 / 深色。只作用于插件自己的
/// 窗口（桌面、悬浮球、切换卡等），不改客体应用与 LC 本体的外观。
typedef NS_ENUM(NSInteger, LCNPAppearanceMode) {
    LCNPAppearanceModeSystem = 0,   // 跟随系统（默认）
    LCNPAppearanceModeLight = 1,    // 浅色
    LCNPAppearanceModeDark = 2,     // 深色
};
extern NSString *const LCNPAppearanceModeChangedNotification;
LCNPAppearanceMode LCNPAppearanceModeCurrent(void);
NSString *LCNPAppearanceModeName(LCNPAppearanceMode mode);
/// 存选择（双写 defaults）、即时套到全部插件窗口并广播通知。
void LCNPSetAppearanceMode(LCNPAppearanceMode mode);
/// 给插件窗口套当前外观并打标记，之后切换模式时自动跟随刷新。
/// 插件每个自建窗口创建后都要调用；客体/LC 本体窗口绝不调用。
void LCNPApplyAppearanceModeToWindow(UIWindow *_Nullable window);
/// 当前实际是否深色：深色模式恒真、浅色恒假、跟随系统看 trait。
BOOL LCNPAppearanceIsDark(UITraitCollection *_Nullable traits);
/// 钩子签名校验：目标与钩子方法类型编码去偏移后一致才许换实现，
/// LC/系统版本改签名时跳过钩子降级，绝不按旧签名硬钩带崩。
BOOL LCNPMethodSignaturesMatch(Method _Nullable target, Method _Nullable hook);
/// 方法类型编码（去偏移）是否与期望一致；expected 用 | 分隔多选一
/// （如 BOOL 的 "B@:" 与 C bool 的 "c@:"）。私有调用前校验签名。
BOOL LCNPTypeEncodingMatches(const char *_Nullable encoding,
                             const char *_Nullable expected);
BOOL LCNPClassMethodSignatureMatches(Class _Nullable cls, SEL _Nullable selector,
                                     const char *_Nullable expected);
BOOL LCNPInstanceMethodSignatureMatches(Class _Nullable cls,
                                        SEL _Nullable selector,
                                        const char *_Nullable expected);

#pragma mark - 应用模型

@interface LCNPAppModel : NSObject

/// .app 文件夹名（含 .app 后缀），启动 URL 的 bundle-name 参数用它。
@property (nonatomic, copy) NSString *folderName;
/// 显示名（CFBundleDisplayName / CFBundleName / 文件夹名兜底）。
/// 恒为应用原名：更新对账/源匹配认它，长按重命名不改它。
@property (nonatomic, copy) NSString *displayName;
/// 长按重命名存的自定义名（没改过为 nil）。只改插件内显示，
/// 不改应用包与 LC 原生界面里的名字。
@property (nonatomic, copy, nullable) NSString *customDisplayName;
/// 插件内实际显示名：有自定义名用自定义名，否则用原名。
@property (nonatomic, readonly) NSString *effectiveDisplayName;
/// CFBundleIdentifier，取不到为空串。
@property (nonatomic, copy) NSString *bundleId;
/// LCAppInfo 里的 LCOrignalBundleIdentifier（宿主拼写如此）：
/// 签名改了 Info.plist 包名时原包名存这里，更新对账认它
/// 判断新文件夹是覆盖落位还是装成第二份。取不到为空串。
@property (nonatomic, copy) NSString *originalBundleId;
/// CFBundleShortVersionString，取不到为空串。
@property (nonatomic, copy) NSString *versionString;
/// CFBundleVersion（build 号），取不到为空串。同版本新 build 更新判定用。
@property (nonatomic, copy) NSString *buildVersion;
/// .app 包目录 URL。
@property (nonatomic, copy) NSURL *appURL;
/// LCAppInfo 里的 LCDataUUID，取不到为空串。
@property (nonatomic, copy) NSString *dataUUID;
/// LCAppInfo 里的 lastLaunched，没有为 nil。
@property (nonatomic, copy, nullable) NSDate *lastLaunched;
/// LCAppInfo 里的 installationDate（LC 安装/替换完成、签名后落盘），
/// 没有为 nil。商店更新靠它判定真装完，同版本重装也不会提前成功。
@property (nonatomic, copy, nullable) NSDate *installationDate;
/// LC 里隐藏的应用（isHidden）：未解锁时桌面/Dock/搜索/文件夹都不露，
/// 双击桌面底部应用数量验证后才显示在桌面。
@property (nonatomic, assign) BOOL isHidden;
/// 是否来自私有目录（同名时私有优先）。
@property (nonatomic, assign) BOOL isFromPrivateDirectory;
/// 文件夹：成员 folderName 列表（空=普通应用）。
@property (nonatomic, copy) NSArray<NSString *> *folderMemberNames;
/// 已更新未打开：标题左边蓝色小圆点（原生 iOS 口径，不用红数字冒充）。
@property (nonatomic, assign) BOOL hasUpdatedBlueDot;
/// 插件自带「设置」伪应用：桌面格/Dock/文件夹/搜索同普通应用，
/// 点开进插件设置，不可删除、长按无删除。
@property (nonatomic, assign) BOOL isPluginSettings;
/// 插件自带「App Store」伪应用：点开进「App 更新」页，不可删除。
@property (nonatomic, assign) BOOL isPluginAppStore;
/// 插件自带「软件源」伪应用：点开进软件源管理页，不可删除。
@property (nonatomic, assign) BOOL isPluginSources;
/// 插件自带「模块」伪应用：点开进模块管理页，不可删除。
@property (nonatomic, assign) BOOL isPluginModules;
/// 设置/App Store/软件源/模块任一伪应用。
@property (nonatomic, readonly) BOOL isPluginPseudoApp;
/// 自绘图标（设置齿轮/App Store 三根圆头棒/软件源青色书架/模块紫色拼图），有值时 iconImage 直接用它。
/// 长按换图标后也放这里（主线程从 customIconPath 懒加载）。
@property (nonatomic, strong, nullable) UIImage *customIconImage;
/// 长按换的自定义图标文件路径（没换过为 nil）。只改插件内显示，
/// 不改应用包图标；扫描时只记路径不解码，回主线程懒加载。
@property (nonatomic, copy, nullable) NSString *customIconPath;
/// 是否有用户自定义图标（伪应用自绘图标不算，恢复默认入口认它）。
@property (nonatomic, assign) BOOL hasUserCustomIcon;
/// 自定义图标文件修改时间戳：换图/恢复后变，染色与缩略图缓存键认它防串旧图。
@property (nonatomic, assign) NSTimeInterval customIconVersion;

/// 图标（带缓存，永不返回 nil；私有生成失败时逐级兜底）。
/// 涉及 UIKit 与私有图标生成，只在主线程真正加载；后台调用只返回缓存或占位。
- (nullable UIImage *)iconImage;
/// 仅查缓存的图标，没有返回 nil（不触发加载）。
- (nullable UIImage *)cachedIconImage;
/// 从磁盘图标缓存预载真图标进内存缓存（主线程同步解码小图）。
/// 桌面首帧前调用：冷启动内存缓存为空时直接命中磁盘，不闪占位图；
/// 磁盘也没有返回 NO，调用方再同步生成一次并回写磁盘。
- (BOOL)preloadIconFromDiskCache;
/// 共享占位图标（主线程生成并缓存），图标未加载完时先显示它。
- (nullable UIImage *)placeholderIconImage;

@end

#pragma mark - 环境与私有 API

@interface LCNPEnv : NSObject

/// 是否 LiveProcess（isLiveProcess == YES）。这种进程里什么都不做。
+ (BOOL)isLiveProcess;
/// 是否宿主进程（全部条件满足才算，任一不满足返回 NO）。
+ (BOOL)isHostProcess;
/// 是否经典模式客体进程（lcGuestAppId 非空且非 LiveProcess）。
+ (BOOL)isClassicGuestProcess;
/// 三合一插件是否在场（LCATEntry / LCOrbitCore 任一类存在）。
+ (BOOL)isSanHeYiPresent;

/// 当前 LC 的 URL scheme，取不到返回 nil。
+ (nullable NSString *)currentAppURLScheme;
/// 拼启动 URL：scheme://livecontainer-launch?bundle-name=<文件夹名>。
+ (nullable NSURL *)launchURLForFolderName:(NSString *)folderName;
/// 打开启动 URL。completion 在主线程回调，success 表示系统是否成功打开。
+ (void)launchAppWithFolderName:(NSString *)folderName
                     completion:(nullable void (^)(BOOL success))completion;

/// 经典客体回首页 API 是否可用（悬浮球回桌面用）。
+ (BOOL)canReturnToHostHome;
/// 经典客体回 LC 首页。成功返回 YES。
+ (BOOL)returnToHostHome;

/// 私有/共享应用目录（涉及私有 API 与 scheme 判定，须在主线程取好再交给后台扫描）。
+ (nullable NSURL *)privateApplicationsURL;
+ (nullable NSURL *)sharedApplicationsURL;
/// 扫描全部应用（同步耗时，须在后台队列调用）。已排序、去重、过滤 32 位翻译层；
/// 隐藏应用也扫出来并标 isHidden，未解锁时桌面不露，双击数量验证后才显示。
/// 后台只做文件/plist 扫描建模，不加载图标；图标回主线程分片加载。
+ (NSArray<LCNPAppModel *> *)scanAppsWithPrivateApplicationsURL:(nullable NSURL *)privateURL
                                     sharedApplicationsURL:(nullable NSURL *)sharedURL;
/// 便利入口：当场解析目录再扫描（解析目录涉及私有 API，调用方应在主线程；桌面刷新走上面的分工版）。
+ (NSArray<LCNPAppModel *> *)scanApps;
/// 隐藏应用（编辑桌面减号用）：把 isHidden=YES 写进该应用 LCAppInfo.plist
/// （与 LC 本体 setIsHidden 同一机制，保留其余键，二进制 plist 原子写并回读校验）。
/// 成功返回 YES；路径异常/写失败/回读不符返回 NO，调用方给中文提示。
+ (BOOL)hideApp:(LCNPAppModel *)app;
/// 取消隐藏：isHidden 与 isLocked 一并清掉（照 LC 解锁口径），应用回主桌面。
+ (BOOL)unhideApp:(LCNPAppModel *)app;
/// 双击应用数量解锁隐藏应用前的锁定验证（照 LC authenticateUser：设备主人验证，
/// 面容/触控/密码；没设密码视为通过）。completion 在主线程回调。
+ (void)authenticateHiddenAppsWithCompletion:(void (^)(BOOL success))completion;
/// 给宿主 LCAppInfo save 装合并保护：保存前重读磁盘合并插件改动，
/// 宿主刚改的键优先。宿主进程入口调用，重复调用无副作用。
+ (void)installAppInfoSaveMergeProtection;
/// 读某应用 LCAppInfo.plist 全部键（读不到返回空字典）。
+ (NSDictionary *)appInfoDictionaryForApp:(LCNPAppModel *)app;
/// 写 LCAppInfo.plist 一个键（保留其余键，二进制原子写并回读校验；value 为 nil 则删键）。
+ (BOOL)setAppInfoValue:(nullable id)value
                 forKey:(NSString *)key
                    app:(LCNPAppModel *)app;
/// 应用容器列表（LCContainers，每项含 folderName/name；没有时用 LCDataUUID 兜底一项）。
+ (NSArray<NSDictionary *> *)containersForApp:(LCNPAppModel *)app;
/// 插件里选中的容器 folderName（没选过返回默认容器/空串）。
+ (NSString *)selectedContainerFolderNameForApp:(LCNPAppModel *)app;
+ (void)setSelectedContainerFolderName:(NSString *)folderName
                                forApp:(LCNPAppModel *)app;
/// 长按重命名：存自定义名（按 folderName 逐份记，多开各改各的），
/// name 为空/与原名相同则恢复默认名。同步更新模型，成功返回 YES。
+ (BOOL)setCustomDisplayName:(nullable NSString *)name
                      forApp:(LCNPAppModel *)app;
/// 长按换图标：图片存应用组 LC-iOSNative/CustomIcons（取不到应用组
/// 退回 Documents），image 为 nil 则删文件恢复默认图标。
/// 同步更新模型，成功返回 YES。
+ (BOOL)setCustomIconImage:(nullable UIImage *)image
                    forApp:(LCNPAppModel *)app;
/// 把当前重命名/换图标存档重新套到模型上。后台扫描落地前调用：
/// 扫描期间刚改的名不能被扫描开始时读到的旧存档冲掉，
/// 恢复默认后旧扫描模型上的自定义名也要清掉。
+ (void)applyAppCustomizationsToApps:(NSArray<LCNPAppModel *> *)apps;

/// 插件自己的 defaults（优先 LC 应用组，宿主与经典客体进程能读到同一份开关；
/// 取不到应用组时退回 standardUserDefaults）。永不返回 nil。
+ (NSUserDefaults *)pluginDefaults;

/// 多任务启动兜底（兼容官方/单 LC/二合一及新旧 LC）：把
/// LCLaunchInMultitaskMode、LCLaunchMultitaskMaximized 写进全部
/// 可能被读的 defaults 域（standard、应用组、lcUserDefaults/
/// lcSharedDefaults），任一版本读哪域都拿到。virtualWindow=YES 时
/// 再把 LCMultitaskMode 写 0（虚拟窗口）：桌面/切换卡/最大化只在
/// 虚拟窗口成立，原生窗口模式下客体不归插件管。只在插件桌面
/// 启动应用前传 YES，宿主入口传 NO 不改用户模式选择。
/// 用户在高级设置里明确改过的多任务键（LCLaunchInMultitaskMode/
/// LCLaunchMultitaskMaximized/LCMultitaskMode）打标记，兜底写回
/// 必须尊重用户选择，不再覆盖；未改过的键仍按桌面默认兜底。
+ (void)markMultitaskSettingUserSetForKey:(NSString *)key;
+ (BOOL)multitaskSettingUserSetForKey:(NSString *)key;
+ (void)ensureMultitaskLaunchDefaultsWithVirtualWindow:(BOOL)virtualWindow;

/// 前台 UIWindowScene，取不到返回 nil。
+ (nullable UIWindowScene *)foregroundWindowScene;
/// 全部场景里的全部 window（含本插件自己的）。
+ (NSArray<UIWindow *> *)allWindows;
/// 当前 key window（遍历场景找 isKeyWindow），取不到返回 nil。
+ (nullable UIWindow *)currentKeyWindow;

/// 多任务客体方向：先认 LC 原生 LCOrientationLock（仅 iPhone，
/// 1=横屏、2=竖屏），未锁定时读客体 Info.plist 按设备族声明的
/// UISupportedInterfaceOrientations。读不到有效声明返回 0，
/// 调用方不强改方向。经典客体不走这里，由客体自身驱动场景。
+ (UIInterfaceOrientationMask)interfaceOrientationMaskForApp:
    (nullable LCNPAppModel *)app;
/// 客体已完全进入前台后调用：把插件根控制器支持方向切到客体
/// 声明，并用 UIWindowScene 几何请求把宿主场景转到声明方向。
/// 当前方向已在声明内只更新限制，不重复请求旋转。
+ (void)requestInterfaceOrientationsForApp:(nullable LCNPAppModel *)app;
/// 最大化多任务客体专用：声明方向外补横屏。竖屏声明的直播/
/// 视频应用靠全屏播放器转横屏，宿主场景被竖屏掩码锁死时
/// 全屏进不去（视频只在中间小窗）；补横屏后场景随设备转、
/// 转回竖屏恢复。用户明确竖屏锁定（LCOrientationLock=2）
/// 不补。非最大化小窗不走这里，保持窗口形态不强转。
+ (void)requestInterfaceOrientationsForApp:(nullable LCNPAppModel *)app
                                maximized:(BOOL)maximized;
/// 回插件桌面/设置后调用：iPhone 桌面恢复竖屏，iPad 桌面
/// 恢复全方向自适应（不把 iPad 横屏逻辑套到 iPhone）。
+ (void)requestDesktopInterfaceOrientations;
/// 经典客体/逃生回 LC 原生界面前解除插件方向限制，只放开
/// 支持方向、不主动旋转，方向交回客体/LC 本体。
+ (void)releaseInterfaceOrientationRestriction;
/// 插件自建窗口根控制器当前应声明的支持方向。经典/LiveProcess
/// 客体进程恒返回系统默认全方向，绝不限制客体自身旋转。
+ (UIInterfaceOrientationMask)currentSupportedInterfaceOrientations;

@end

/// 插件自建全屏窗口（悬浮球、切换卡、过渡层）的根控制器：
/// 支持方向跟随当前桌面/客体状态，尺寸变化时回调重排。
@interface LCNPSceneRootViewController : UIViewController
@property (nonatomic, copy, nullable) void (^onSizeChange)(CGSize size);
@end

#pragma mark - 插件页面左边缘右滑返回

@interface UIViewController (LCNPEdgeSwipeBack)

/// 给插件页面装左边缘右滑返回。target/action 为空时：导航栈有上一级就
/// pop，根页面是弹窗就 dismiss；根页面回桌面等自定义去向传原返回按钮
/// 同一 target/action。重复调用只更新去向，不叠加手势；同时关掉导航
/// 控制器自带 interactive pop，避免自定义返回与系统 pop 双重触发。
- (void)lcnp_installEdgeSwipeBackWithTarget:(nullable id)target
                                     action:(nullable SEL)action;

@end

#pragma mark - 更新蓝点 / 更新记录 / 源应用信息

/// 版本比较：点分数字逐段比，后缀（-beta 等）只作次序兜底。
NSComparisonResult LCNPCompareVersions(NSString *_Nullable left,
                                       NSString *_Nullable right);
BOOL LCNPVersionIsNewer(NSString *_Nullable candidate,
                        NSString *_Nullable current);
/// 扫描/刷新后对账：首次见到记基线不亮点；版本变新记更新记录并亮蓝点；
/// 当前版本比上次打开时新也亮蓝点。结果写回各模型 hasUpdatedBlueDot。
void LCNPReconcileInstalledAppsForUpdates(NSArray<LCNPAppModel *> *apps);
/// 商店/源内更新确认装完后直接记一条最近更新，不等版本对账：
/// 同版本重装、或基线已被提前记成新版本时，对账都不会再记，
/// 更新就从最近更新里消失。fromVersion 为更新前版本（可空）。
void LCNPRecordInstalledUpdate(LCNPAppModel *_Nullable app,
                               NSString *_Nullable fromVersion,
                               NSString *_Nullable sourceName);
/// 更新/安装任务失败（待重试）时调用：记下该包名+版本失败
/// 抑制，清掉同版本未打开记录；之后对账即使发现磁盘上版本
/// 已变新（宿主装了一半/装成第二份被判失败）也不亮蓝点。
/// 同版本后来真装成功时 LCNPRecordInstalledUpdate 自动解除。
void LCNPSuppressBlueDotForFailedUpdate(NSString *_Nullable bundleId,
                                        NSString *_Nullable folderName,
                                        NSString *_Nullable version,
                                        NSString *_Nullable name);
/// 打开应用后调用：记当前版本为上次打开版本、清蓝点、记录标已打开。
void LCNPMarkAppOpenedForUpdates(LCNPAppModel *_Nullable app);
/// 最近更新记录（新到旧）：key/bundleId/folderName/name/fromVersion/
/// toVersion/date(NSDate)/description/opened。
NSArray<NSDictionary *> *LCNPUpdateRecords(void);
/// 源应用信息全量存取（bundleId -> name/version/downloadURL/iconURL/
/// description/date/sourceName），App 更新页离线先渲染、刷新后覆盖；
/// 其中 isUpdateCandidate 标记与更新页同一批统一更新候选
/// （同包同源比对），App 更新页只认带标记的。存入时回填说明。
void LCNPStoreSourceAppInfos(NSDictionary<NSString *, NSDictionary *> *infos);
NSDictionary<NSString *, NSDictionary *> *LCNPStoredSourceAppInfos(void);
/// 应用在更新记录里的稳定键：bundleId|folderName|名称，
/// 同包名多份拷贝各记各的，不互相吞记录。
NSString *LCNPUpdateKeyForApp(LCNPAppModel *_Nullable app);

#pragma mark - 液态玻璃材质（全插件统一）

/// 原生 iOS 液态玻璃：清透高透明、背景强模糊但色彩透出、边缘细亮边
/// + 折射高光、大圆角。iOS 26+ 优先系统 UIGlassEffect（运行时取类，
/// 旧 SDK/旧系统退回超薄材质 + 清透 tint + 高光层），不用深色毛玻璃块。
UIVisualEffectView *LCNPCreateLiquidGlassView(CGFloat cornerRadius);
/// 只保留外层白色描边，不加内侧亮边/折射线（桌面 Dock、悬浮球、
/// 源页 Dock 用，避免双层白框）；玻璃底与细微高光保留。
UIVisualEffectView *LCNPCreateLiquidGlassViewOuterBorderOnly(CGFloat cornerRadius);
/// 同上但不加白色描边（只保留玻璃底）。
UIVisualEffectView *LCNPCreateLiquidGlassViewWithoutBorder(CGFloat cornerRadius);
/// 文件夹专用清透液态玻璃：比通用玻璃更透，只留上下缘折射光，
/// 不铺斜向白雾；文件夹图标、打开面板与标题圆按钮共用。
UIVisualEffectView *LCNPCreateFolderLiquidGlassView(CGFloat cornerRadius);
/// 全屏/大面积背景玻璃（文件夹、切换器、搜索）：强模糊透色，不压灰。
UIVisualEffectView *LCNPCreateLiquidGlassBackdropView(void);
/// 给普通视图套同一套细亮边/折射高光（按钮、胶囊、卡片用）。
void LCNPApplyLiquidGlassEdge(UIView *view, CGFloat cornerRadius);
/// 图标平均色：打开动画里图标淡出后露出的底色，避免白/黑硬切。
UIColor *LCNPAverageColorForImage(UIImage *_Nullable image);

#pragma mark - 打开效果（C 弹出四周扩大）

/// 用户选定的 C 打开效果参数：窗口从图标弹出、四周扩大到全屏，
/// 内容贴满窗口等比长大，图标轻放大淡出，桌面轻微退后。
typedef struct {
    NSTimeInterval duration;
    CGFloat damping;
    CGFloat velocity;
    CGFloat iconScale;
    NSTimeInterval iconFadeDelay;
    NSTimeInterval iconFadeDuration;
    CGFloat desktopScale;
    CGFloat desktopAlpha;
} LCNPOpenEffectParams;
LCNPOpenEffectParams LCNPOpenEffectParamsCurrent(void);

#pragma mark - 切换卡滑动效果

/// 切换卡左右滑动参数（原生堆叠）：只影响左右滑动，
/// 不碰上滑关闭、点卡打开与入场动画。
typedef struct {
    CGFloat decelerationRate;
    CGFloat scaleDrop;
    CGFloat alphaDrop;
    CGFloat yDrop;
    CGFloat farScaleDrop;
    CGFloat farAlphaDrop;
    CGFloat farYDrop;
    CGFloat flickThreshold;
    NSInteger maxTravelLight;
    NSInteger maxTravelFast;
} LCNPSwitcherEffectParams;
LCNPSwitcherEffectParams LCNPSwitcherEffectParamsCurrent(void);

#pragma mark - 防御式私有调用工具（供各模块复用）

/// 类是否存在。
BOOL LCNPClassExists(NSString *className);
/// 防御调用无参类方法返回 BOOL。类/方法不存在返回 fallback。
BOOL LCNPCallBoolClassMethod(NSString *className, NSString *selectorName, BOOL fallback);
/// 防御调用无参类方法返回对象。类/方法不存在或异常返回 nil。
id _Nullable LCNPCallObjectClassMethod(NSString *className, NSString *selectorName);
/// 防御调用无参实例方法返回对象。
id _Nullable LCNPCallObjectInstanceMethod(id _Nullable target, NSString *selectorName);
/// 防御调用无参实例方法（void 返回）。成功发出调用返回 YES。
BOOL LCNPCallVoidInstanceMethod(id _Nullable target, NSString *selectorName);
/// KVC 防御取值（异常返回 nil）。
id _Nullable LCNPValueForKeySafe(id _Nullable target, NSString *key);
/// 把任意对象尽量转成非空字符串（NSString 原样，NSURL 取 path，其他返回 nil）。
NSString *_Nullable LCNPStringFromObject(id _Nullable object);

/// 外观统一风格（玻璃/圆角），各文件共用。
id LCNPStyleStored(NSString *suffix);
BOOL LCNPStyleGlassEnabled(void);
CGFloat LCNPStyleTransparency(void);
CGFloat LCNPStyleCorner(CGFloat radius);
UIVisualEffectView *LCNPStyleGlass(UIVisualEffectView *view);


#pragma mark - GitHub 加速（代理列表/测速/候选，设置与下载共用）

/// GitHub 加速开关（默认开）：只对 github.com /
/// raw.githubusercontent.com 的下载生效，其他链接直连。
BOOL LCNPGitHubProxyEnabled(void);
void LCNPGitHubProxySetEnabled(BOOL enabled);
/// 自动轮换（默认开）：按测速顺序用代理，失败或速度低于
/// 200 KB/s 自动换下一个，最后直连。手动选代理后自动关。
BOOL LCNPGitHubProxyAutoRotate(void);
void LCNPGitHubProxySetAutoRotate(BOOL autoRotate);
/// 代理列表（远程列表缓存优先、无缓存用内置兜底），已排序：
/// 实测可达按速度降序在前，未测按公布速度，实测不可达沉底。
/// 每项键：base/label/pathPrefix/publishedSpeed(MB/s)/
/// publishedLatency(ms)/measuredSpeed(KB/s)/measuredLatency(ms)/
/// hasMeasured/measuredOK。
NSArray<NSDictionary *> *LCNPGitHubProxyList(void);
/// 当前代理 base（自动轮换取排序第一，手动取所选），无则 nil。
NSString *_Nullable LCNPGitHubProxyCurrentBase(void);
/// 手动选代理：记住选择并关自动轮换。
void LCNPGitHubProxySelectBase(NSString *base);
/// 刷新远程镜像列表：有缓存且 4 小时内不重复拉（force 除外），
/// 无缓存必拉（旧失败时间戳不锁死）；拉失败保留现有列表且不记
/// 成功时间，下次进页/测速可重试。并发调用合并为一次拉取。
/// completion 在主线程，带是否更新。
void LCNPGitHubProxyRefreshList(BOOL force,
    void (^_Nullable completion)(BOOL updated));
/// 测速全部代理（Range 探针自家 Release 包，封顶 256KB，
/// 4 路并发），结果逐个落盘；item 在主线程逐个回调：testing=YES
/// 为该代理开始测（done 为已完成数），testing=NO 为测完（done
/// 已含本个，带 ok/速度 KB/s/延迟 ms）。completion 在主线程。
void LCNPGitHubProxySpeedTest(
    void (^_Nullable item)(NSInteger done, NSInteger total,
                           NSString *base, BOOL testing, BOOL ok,
                           double speedKBs, double latencyMs),
    void (^_Nullable completion)(void));
BOOL LCNPGitHubProxySpeedTesting(void);
/// 下载候选计划：代理（当前/排序顺序，封顶 12 个）+ 直连原址
/// 最后。非 GitHub/raw 地址或加速关闭返回空（调用方直连）。
NSArray<NSString *> *LCNPGitHubProxyCandidateURLs(NSString *original);

NS_ASSUME_NONNULL_END
