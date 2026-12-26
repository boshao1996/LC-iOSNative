// LCNPFloatingBall.h
// LC原生插件（LC-iOSNative）v1.2
// 悬浮球：原液态玻璃白环红点（默认 60pt，大小/不透明度/贴边/闲置隐藏/
// 红点设置恢复）；单击展开竖列（图标与球同大）、双击应用切换卡、长按关闭全部
// 应用、拖动四边吸附、闲置贴边露半后直接隐藏摸屏恢复。

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface LCNPFloatingBallManager : NSObject

+ (instancetype)sharedManager;

/// 宿主进程：刷新悬浮球显隐（桌面与应用内都显示）。
- (void)refreshFloatingBallVisibility;
/// 经典客体进程：安装悬浮球（场景未就绪时等回前台重试）。
- (void)installClassicFloatingBall;
/// 多任务客体（LiveProcess）进程：不建界面，只旁听触摸开始并跨进程
/// 通知宿主唤回闲置隐藏的悬浮球（客体触摸不进宿主进程事件入口）。
+ (void)installLiveProcessTouchListener;
/// 设置开关变化后即时生效（宿主侧马上显隐；经典客体下次进应用生效）。
- (void)applyEnabledSetting;
/// 收起悬浮竖列（桌面点空白处调用；未展开时无动作）。
- (void)collapseVerticalListAnimated:(BOOL)animated;

@end

NS_ASSUME_NONNULL_END
