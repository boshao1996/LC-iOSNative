// LCNPGuest.h
// LC原生插件（LC-iOSNative）v1.3
// 多任务客体发现/关闭/恢复与经典客体回首页核心；回桌面由悬浮球触发，
// 不再安装上滑手势、home 条或系统手势延后。

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import "LCNPCommon.h"

NS_ASSUME_NONNULL_BEGIN

@interface LCNPGuestManager : NSObject

+ (instancetype)sharedManager;

/// 客体进程（LiveProcess / 经典客体）：装视频自动暂停/恢复。
/// 宿主进程绝不调用，宿主自己的播放器不碰。classic=YES 时另靠
/// 客体自身前后台通知暂停/恢复（经典客体没有宿主客体状态可信号）。
+ (void)startGuestVideoAutoPauseClassic:(BOOL)classic;

/// 后台保活（三合一同款，宿主/客体进程都装）：LC 切后台时播
/// 无声音频防系统回收进程，回前台自动停播。设置在设置 →
/// 后台保活：功能开关默认开、保活时长选项（无限/15/30 分钟/1/2/4 小时）、
/// 最小化省电保护默认开（本体任务关完自动停）。
+ (void)startBackgroundKeepAlive;
/// 开关/省电保护切换后即时同步（关掉立刻停播）。
+ (void)syncBackgroundKeepAlive;

/// 宿主进程：开始轮询多任务客体窗口，同步桌面与悬浮球显隐。
- (void)startHostMonitoring;
/// 立刻轮询一次（启动应用后快速发现客体，不等 0.8 秒常规轮询）。
- (void)pollNow;
/// 隐藏 LC 原生多任务灰坞与窗口标题栏（悬浮竖列替代）。宿主轮询
/// 与启动应用前调用；没客体时只装钩子，绝不抢先创建官方坞单例。
- (void)suppressNativeMultitaskChrome;
/// 当前是否有可见的多任务客体窗口。
- (BOOL)hasVisibleGuestWindow;
/// 某应用是否多任务运行中（按 bundleId / dataUUID / 标题匹配）。
- (BOOL)isGuestRunningForApp:(LCNPAppModel *)app;
/// 真关闭某应用的多任务客体：先缩小动画再 closeWindow。没找到返回 NO。
- (BOOL)closeGuestForApp:(LCNPAppModel *)app
               iconFrame:(CGRect)iconFrame
              completion:(nullable void (^)(void))completion;
/// 恢复已保活客体：minimize 收起、降级隐藏或视图已隐藏的原客体直接
/// 放大恢复，不走 launch URL、不重启。没有这类客体返回 NO。
- (BOOL)restoreHiddenGuestForApp:(LCNPAppModel *)app iconFrame:(CGRect)iconFrame;
/// 同上；directly=YES 时不播快照展开打开动画，客体直接露全屏
/// （切换卡/竖列点进应用用），恢复失败的兜底启动也保持直接进。
- (BOOL)restoreHiddenGuestForApp:(LCNPAppModel *)app
                       iconFrame:(CGRect)iconFrame
                        directly:(BOOL)directly;
/// 已在前台运行的原客体直接带回前台（不重复 launch）。命中返回 YES。
- (BOOL)activateRunningGuestForApp:(LCNPAppModel *)app;
/// 同上；客体只是被插件桌面盖住、几何上仍可见时，directly=NO
/// 必须和保活恢复一样从图标展开过渡，不能瞬间藏桌面硬切进应用。
/// directly=YES（切换卡/竖列/关打开动画）才直接带回。
- (BOOL)activateRunningGuestForApp:(LCNPAppModel *)app
                         iconFrame:(CGRect)iconFrame
                          directly:(BOOL)directly;
/// 切换到某应用前，把其他前台客体 minimize 保活（不关闭）。
- (void)minimizeVisibleGuestsExceptApp:(nullable LCNPAppModel *)app;

/// 把当前可见多任务客体缩小回插件桌面（保活，不真关闭）。
/// 没有可见客体时返回 NO，调用方直接显示桌面。全部收起后由本方法
/// 强制露插件桌面，不让 LC 原生列表页成为回首页结果。
- (BOOL)returnVisibleGuestToDesktop;
/// 同上，全部客体收起并露插件桌面后回调（设置入口等收起完成再切页）。
- (BOOL)returnVisibleGuestToDesktopWithCompletion:
    (nullable void (^)(void))completion;
/// 插件主动启动/唤回某应用前调用：清掉该客体的“已最小化回桌面”标记，
/// 轮询恢复按真实前台客体处理。
- (void)noteGuestLaunchForApp:(LCNPAppModel *)app;
/// 桌面已藏、客体完全露在前台后调用：按当前客体声明/旋转
/// 锁定请求宿主场景方向（横屏游戏进横屏、竖屏应用回竖屏）。
- (void)applyOrientationForVisibleGuest;
/// 用户明确逃生回 LC 原生界面时调用：清掉全部最小化标记，之后在原生
/// 界面里恢复客体也能被轮询正常识别。
- (void)clearMinimizedMarks;
/// 原生 iOS 上滑停留式堆叠应用切换器：壁纸强模糊压暗背景、约屏宽/屏高76%大圆角卡居中
/// 左右重叠、当前卡居中邻卡露边、卡上方小图标+应用名、底部模糊
/// Dock 图标影；横滑吸附、点卡进入、上滑关卡。只列已打开/运行中
/// 客体（含最小化保活），未打开的已安装应用不进卡片。
/// 没有运行客体返回 NO。
- (BOOL)presentAppSwitcher;
/// 关闭应用切换器（不影响客体运行）。
- (void)dismissAppSwitcher;
/// 悬浮竖列（贴边圆图标列）数据源：已打开/运行中客体
/// 对应的应用模型，按最近使用顺序、去重。未打开应用不进列。
- (NSArray<LCNPAppModel *> *)floatingDockRunningApps;
/// 点悬浮竖列图标进应用：点当前前台软件留在该软件（只收竖列），
/// 点其他软件直接切换进入（保活恢复不重启、不播打开动画），首页才回桌面。
- (void)activateFloatingDockApp:(LCNPAppModel *)app;
/// 红叉/长按悬浮竖列图标真关闭该应用。竖列模型可能是按标题兜底
/// 配出的（强标识与客体对不上），不能再走 closeGuestForApp 的强
/// 标识查找（会找不到直接返回、看着像没反应）；按竖列同一宽松
/// 身份认回原客体对象再关。没找到返回 NO。
- (BOOL)closeFloatingDockApp:(LCNPAppModel *)app
                  completion:(nullable void (^)(void))completion;
/// 长按悬浮球：真关闭全部多任务客体（含最小化保活）并回插件桌面。
/// 没有运行客体返回 NO，调用方直接露桌面。
- (BOOL)closeAllGuestsAndReturnDesktop;
/// 经典客体进程：悬浮球触发的回 LC 首页（带缩小动画）。成功开始返回 YES。
- (BOOL)classicReturnHomeFromFloatingBall;

@end

NS_ASSUME_NONNULL_END
