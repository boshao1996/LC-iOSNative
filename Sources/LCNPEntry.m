// LCNPEntry.m
// LC原生插件（LC-iOSNative）v1.2
// 入口：延迟后按宿主 / 经典客体 / 其他分流，全程防御，绝不闪退。

#import "LCNPCommon.h"
#import "LCNPDesktop.h"
#import "LCNPGuest.h"
#import "LCNPFloatingBall.h"
#import "LCNPLog.h"
#import <dlfcn.h>

static BOOL LCNPEntryInstalled = NO;
static NSInteger LCNPEntryAttempts = 0;

static void LCNPEntryAttempt(void) {
    @try {
        if (LCNPEntryInstalled) {
            return;
        }
        if ([LCNPEnv isLiveProcess]) {
            // LiveProcess（多任务客体）里不建桌面/悬浮球，只旁听触摸
            // 跨进程通知宿主唤回闲置隐藏的悬浮球：客体触摸不进宿主
            // 事件入口，不装这个在应用里摸任意处球不出来。
            [LCNPFloatingBallManager installLiveProcessTouchListener];
            // 视频自动暂停：播放器在客体进程里，宿主只按应用+容器
            // 发信号，这里暂停/恢复自己真正在播的视频。
            [LCNPGuestManager startGuestVideoAutoPauseClassic:NO];
            [LCNPGuestManager startBackgroundKeepAlive];
            LCNPEntryInstalled = YES;
            return;
        }
        if ([LCNPEnv isHostProcess]) {
            [LCNPLog installCrashHandlers];
            [LCNPLog presentUnseenCrashAlertIfNeeded];
            // 插件默认多任务：宿主一进来就打开 LC 全局多任务启动，
            // 未单独指定为否/经典模式的应用都多客体保活。
            // 先装应用设置合并保护，再建桌面：宿主旧内存 save 不冲插件设置。
            [LCNPEnv installAppInfoSaveMergeProtection];
            [LCNPEnv ensureMultitaskLaunchDefaultsWithVirtualWindow:NO];
            [[LCNPDesktopManager sharedManager] installDesktop];
            [[LCNPGuestManager sharedManager] startHostMonitoring];
            [LCNPGuestManager startBackgroundKeepAlive];
            LCNPEntryInstalled = YES;
            return;
        }
        if ([LCNPEnv isClassicGuestProcess]) {
            [LCNPLog breadcrumb:@"单任务客体进程，安装悬浮球"];
            [LCNPGuestManager startGuestVideoAutoPauseClassic:YES];
            [LCNPGuestManager startBackgroundKeepAlive];
            [[LCNPFloatingBallManager sharedManager] installClassicFloatingBall];
            LCNPEntryInstalled = YES;
            return;
        }
        // 宿主状态可能还没就绪（各 LC 版本启动时序不同），重试 20 秒后放弃。
        LCNPEntryAttempts += 1;
        if (LCNPEntryAttempts < 20) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                         (int64_t)(1.0 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                LCNPEntryAttempt();
            });
        }
    } @catch (NSException *exception) {
        // 入口异常绝不带崩宿主/客体；未装成则按重试节奏再试，
        // 不因一次异常整进程放弃。
        if (!LCNPEntryInstalled && LCNPEntryAttempts < 20) {
            LCNPEntryAttempts += 1;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                         (int64_t)(1.0 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                LCNPEntryAttempt();
            });
        }
    }
}

__attribute__((constructor))
static void LCNPEntryPoint(void) {
    @try {
        // 防重复安装守卫：宿主在 UIAddOns 加载一份，单任务球
        // 靠宿主同步到 global 的副本在客体进程加载；手动多放一份
        // 时宿主两份都会被 TweakLoader 加载。类表里登记的是先
        // 加载那份，后加载这份的类与登记类不在同一镜像时直接
        // 跳过，免桌面/监控/钩子装两遍。
        Dl_info selfInfo;
        Dl_info classInfo;
        IMP classIMP = [LCNPDesktopManager
            methodForSelector:@selector(sharedManager)];
        if (classIMP != NULL &&
            dladdr((const void *)LCNPEntryPoint, &selfInfo) &&
            dladdr((const void *)classIMP, &classInfo) &&
            selfInfo.dli_fname != NULL && classInfo.dli_fname != NULL &&
            strcmp(selfInfo.dli_fname, classInfo.dli_fname) != 0) {
            return;
        }
        // global 副本只供单任务客体建球：宿主进程里被加载到
        // global 副本时绝不从它运行（防双份桌面/球/定时器，
        // #242 卡死嫌疑），宿主只认 UIAddOns/根目录那份。
        // 客体进程（经典/LiveProcess）不受此限。
        if (dladdr((const void *)LCNPEntryPoint, &selfInfo) &&
            selfInfo.dli_fname != NULL &&
            strstr(selfInfo.dli_fname, "/global/") != NULL &&
            ![LCNPEnv isClassicGuestProcess] &&
            ![LCNPEnv isLiveProcess]) {
            return;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                         (int64_t)(0.5 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                LCNPEntryAttempt();
            });
        });
    } @catch (NSException *exception) {
        // 静默放弃。
    }
}
