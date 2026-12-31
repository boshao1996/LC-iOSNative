// LCNPGuest.m
// LC原生插件（LC-iOSNative）
// 关闭/回桌面：多任务客体发现、缩小回桌面/关闭/恢复，经典客体回首页。
// 回桌面由悬浮球触发；不再安装上滑手势、home 条或系统手势延后。
// 私有类与方法全部运行时防御调用，失败降级，绝不崩宿主/客体。

#import "LCNPGuest.h"
#import "LCNPDesktop.h"
#import "LCNPSettings.h"
#import "LCNPFloatingBall.h"
#import <objc/runtime.h>
#import <objc/message.h>
#import <QuartzCore/QuartzCore.h>
#import <AVFoundation/AVFoundation.h>

// 悬浮球显隐刷新（原 syncHostGuestVisible: 参数从未被用，
// 改名说清只是刷新；头文件同步前用分类声明兼容）。
@interface LCNPFloatingBallManager (LCNPVisibilityRefresh)
- (void)refreshFloatingBallVisibility;
- (void)installWakeGestureOnView:(UIView *)view;
@end

// 全局玻璃/圆角/进应用动画样式：统一实现下沉
// LCNPCommon.m，此处只留同签名 extern 声明兼容（头文件
// 同步后可删声明）。
extern CGFloat LCNPStyleCorner(CGFloat radius);
extern NSInteger LCNPLaunchAnimationStyle(void);
extern UIVisualEffectView *LCNPStyleGlass(UIVisualEffectView *view);

static const void *LCNPGuestStateKey = &LCNPGuestStateKey;
/// 插件自己调 minimizeWindow/closeWindow 的嵌套深度。原生标题栏/灰坞
/// 触发的收起要先同步露插件桌面，插件切换应用时的收起不能误锁桌面。
static NSInteger LCNPPluginGuestDismissalDepth = 0;
static BOOL LCNPNativeChromeHooksInstalled[3] = {NO, NO, NO};
static BOOL LCNPNativeDockHookInstalled = NO;
static BOOL LCNPNativeUpdateConstraintsHookInstalled = NO;
static BOOL LCNPNativeDecoratedInitHookInstalled = NO;
/// 原生方法原始 IMP（钩子内直调，绝不与超类分类方法交换实现：
/// 与 UIViewController/NSObject 分类交换会把原始 IMP 塞进超类，
/// 污染全部 VC/NSObject，且重装载时易递归）。
typedef void (*LCNPVoidIMP)(id, SEL);
typedef void (*LCNPVoidObjectIMP)(id, SEL, id);
typedef id (*LCNPDecoratedInitIMP)(id, SEL, id, id, id, id);
static LCNPVoidIMP LCNPNativeMinimizeIMP = NULL;
static LCNPVoidIMP LCNPNativeCloseIMP = NULL;
static LCNPVoidObjectIMP LCNPNativeExitIMP = NULL;
static LCNPVoidIMP LCNPNativeUpdateConstraintsIMP = NULL;
static LCNPDecoratedInitIMP LCNPNativeDecoratedInitIMP = NULL;
static BOOL LCNPSuppressingNativeChrome = NO;

#pragma mark - 切换器根控制器（Home Indicator 控制）

/// 切换器呈现时隐藏 Home Indicator，使用公开 API，不影响系统手势。
@interface LCNPSwitcherRootViewController : LCNPSceneRootViewController
@property (nonatomic, assign) BOOL hideHomeIndicator;
@end

@implementation LCNPSwitcherRootViewController
- (BOOL)prefersHomeIndicatorAutoHidden {
    return self.hideHomeIndicator;
}
- (UIRectEdge)preferredScreenEdgesDeferringSystemGestures {
    // 切换器期间不额外 defer，避免干扰系统上滑回桌面手势。
    return UIRectEdgeNone;
}
- (void)setHideHomeIndicator:(BOOL)hideHomeIndicator {
    if (_hideHomeIndicator == hideHomeIndicator) return;
    _hideHomeIndicator = hideHomeIndicator;
    [self setNeedsUpdateOfHomeIndicatorAutoHidden];
}
@end

#pragma mark - 客体状态

@interface LCNPGuestState : NSObject
@property (nonatomic, weak) UIView *guestView;
@property (nonatomic, weak) UIViewController *guestViewController;
@property (nonatomic, copy) NSString *bundleId;
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSString *dataUUID;
@property (nonatomic, copy) NSString *folderName;
@property (nonatomic, assign) BOOL videoWasVisible;
@property (nonatomic, assign) BOOL transitioning;
@property (nonatomic, assign) BOOL hiddenFallback;
/// 已由插件 minimizeWindow 收回桌面。LC 的最小化是异步隐藏，隐藏完成前
/// 客体视图仍可能几何可见；轮询必须排除它，否则会误判客体还在前台，
/// 把刚露出的插件桌面藏掉，只剩 LC 原生列表页。
@property (nonatomic, assign) BOOL minimizedByPlugin;
/// 已尝试补最大化（maximizeWindow 是开关式切换，绝不能每轮轮询重复调）。
@property (nonatomic, assign) BOOL maximizeAttempted;
/// 已发出 closeWindow 真关闭：LC 的 closeWindow 是异步终止
/// （terminate 后等 appDidExit 才摘视图，没开「跳过终止屏」
/// 时终止屏视图还留在宿主层级里），期间发现/刷新绝不能把
/// 这张卡重新捞回切换器/竖列，否则上滑关掉又冒出来、要滑
/// 第二次（第二次 closeWindow 才触发 LC 清理摘视图）。
@property (nonatomic, assign) BOOL closeRequested;
@property (nonatomic, assign) NSUInteger dismissGeneration;
@property (nonatomic, assign) CGAffineTransform originalTransform;
@property (nonatomic, assign) CGFloat originalCornerRadius;
@property (nonatomic, assign) BOOL originalClipsToBounds;
@property (nonatomic, assign) CGFloat originalAlpha;
/// 最近一次前台快照：最小化保活后切换器卡片仍显示原画面；
/// 单击回应用页也用它在插件桌面上播放收回图标动画。
@property (nonatomic, strong) UIImage *snapshotImage;
@property (nonatomic, strong) UIView *snapshotView;
/// 下一次允许把快照渲染成图的时间。轮询不再截图；只在
/// 最小化/打开切换器/关闭等显式入口截，成功后 2 秒内用
/// 稍旧图、失败/空白后 3 秒内不重复全屏渲染，防连点堵
/// 主线程。活快照视图（afterScreenUpdates:NO）不受此限，
/// 显式入口仍可刷新给切换器卡片用。
@property (nonatomic, assign) NSTimeInterval nextSnapshotAt;
/// 上次发 playing 信号尝试时间：容器标识缺失发不出时轮询
/// 重试要节流，免得每轮轮询扫一遍已装应用找标识。
@property (nonatomic, assign) NSTimeInterval lastVideoResumeAttemptAt;
/// 标识刷新节流戳：匹配循环里反复 updateIdentifiers 只真刷一次。
@property (nonatomic, assign) NSTimeInterval lastIdentifiersUpdateAt;
@end

@implementation LCNPGuestState
@end

#pragma mark - 客体视频自动暂停/恢复

// 照三合一口径：回桌面/切换器/后台时，只暂停真正在播的视频
// （含声音），完全进入应用页面后才按原速率恢复；桌面/任务卡
// 盖着时应用自己自动续播也要拦下。纯音乐（无视频轨）、画中画、
// AirPlay 外部播放、用户手动暂停一律不动。播放器在客体进程里，
// 宿主只按应用+容器发 Darwin 信号，客体暂停/恢复自己的播放器；
// 宿主进程不装钩子，宿主自己的播放器永不碰。经典客体没有宿主
// 客体状态，另靠自身前后台通知；LiveProcess 不靠自身后台通知
// （旋转也可能触发，会误停正在看的视频），只认宿主信号。

#import <AVFoundation/AVFoundation.h>
#import <AVKit/AVKit.h>
#import <CoreFoundation/CoreFoundation.h>
#import <stdlib.h>
#include <stdatomic.h>

@interface LCNPGuestVideoAutoPause : NSObject
+ (void)startClassic:(BOOL)classic;
+ (void)pauseNow;
/// 经典客体回首页失败、应用仍在前台：解除盖着标记并恢复
/// 自动暂停的视频，否则手动点播放也会被永久拦下。
+ (void)cancelPauseAfterFailedClassicReturn;
@end

static NSHashTable<AVPlayer *> *LCNPTrackedPlayers;
static NSMapTable<AVPlayer *, NSDictionary *> *LCNPAutoPausedPlayers;
static NSHashTable<AVPictureInPictureController *> *LCNPTrackedPiPControllers;
// 主线程写、AVPlayer/mpv 钩子任意线程读：原子标志防数据竞争。
static _Atomic BOOL LCNPVideoHomePaused = NO;
static BOOL LCNPVideoAutoPauseStarted = NO;

static BOOL LCNPPlayerIsVideo(AVPlayer *player) {
    @try {
        AVPlayerItem *item = player.currentItem;
        if (item == nil) return NO;
        if (!CGSizeEqualToSize(item.presentationSize, CGSizeZero)) {
            return YES;
        }
        for (AVPlayerItemTrack *track in item.tracks) {
            if (track.enabled &&
                [track.assetTrack.mediaType isEqualToString:AVMediaTypeVideo]) {
                return YES;
            }
        }
    } @catch (NSException *exception) {
    }
    return NO;
}

static void LCNPTrackPlayer(AVPlayer *player) {
    if (player == nil) return;
    @synchronized (LCNPGuestVideoAutoPause.class) {
        if (LCNPTrackedPlayers == nil) {
            LCNPTrackedPlayers = [NSHashTable weakObjectsHashTable];
        }
        [LCNPTrackedPlayers addObject:player];
    }
}

static void LCNPForgetAutoPaused(AVPlayer *player) {
    if (player == nil) return;
    @synchronized (LCNPGuestVideoAutoPause.class) {
        [LCNPAutoPausedPlayers removeObjectForKey:player];
    }
}

static AVPlayer *LCNPPiPControllerPlayer(AVPictureInPictureController *controller) {
    @try {
        AVPlayer *player = controller.playerLayer.player;
        if (player != nil) return player;
        id source = nil;
        if ([controller respondsToSelector:@selector(contentSource)]) {
            source = [controller valueForKey:@"contentSource"];
        }
        id layer = [source valueForKey:@"playerLayer"];
        if ([layer isKindOfClass:[AVPlayerLayer class]]) {
            return ((AVPlayerLayer *)layer).player;
        }
    } @catch (NSException *exception) {
    }
    return nil;
}

// 画中画是用户主动浮窗播放：关联播放器绝不暂停；关联查不到时
// 只要有画中画在播就整批不碰，宁可漏停不误停。
static BOOL LCNPPlayerInActivePiP(AVPlayer *player) {
    NSArray<AVPictureInPictureController *> *controllers = nil;
    @synchronized (LCNPGuestVideoAutoPause.class) {
        controllers = LCNPTrackedPiPControllers.allObjects ?: @[];
    }
    for (AVPictureInPictureController *controller in controllers) {
        if (!controller.isPictureInPictureActive) continue;
        AVPlayer *pipPlayer = LCNPPiPControllerPlayer(controller);
        if (pipPlayer == nil || pipPlayer == player) return YES;
    }
    return NO;
}

static void (*LCNPOriginalSetRate)(id, SEL, float);

#pragma mark mpv 内核（LiLite 等默认 mpv，完全绕开 AVPlayer）

// LiLite 双内核默认 mpv：mpv 不走 AVPlayer，上面的钩子一个都碰不到，
// 回桌面自然还在播。这里照同一口径接管 libmpv 的 C API：
// 拦截 create/initialize 及日常 set/get/command 调用登记 mpv_handle，
// 回桌面/任务卡/后台时对真正在播的视频 set pause yes，盖着期间
// 应用自己 set pause no / cycle pause（含 command_node 形态）一律
// 拦下并保留待恢复记录，单扫漏掉的（轨道未就绪/新句柄/新起播）
// 靠有限次复查补暂停，完全进入应用页面收到 playing 信号才停
// 复查并 set pause no 恢复。
// 纯音频（vid=no）、空闲（idle-active）、画中画、手动暂停不动。
// 拦截靠改写应用镜像的 GOT 指针（fishhook 式），只动 .app 内镜像，
// 不动 libmpv 自身与系统库；原函数一律 dlsym/GOT 原值直调，不递归。
// libmpv 若静态链进主程序且调用不经 GOT，则登记不到句柄、此路不生效，
// 只能靠应用切 AVPlayer 内核；动态 framework 形态（常见）可正常接管。

#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <mach-o/nlist.h>
#include <mach/mach.h>
#include <string.h>
#include <strings.h>
#include <unistd.h>

typedef struct mpv_handle LCNPMPVHandle;
typedef LCNPMPVHandle *(*LCNPMPVCreateIMP)(void);
typedef LCNPMPVHandle *(*LCNPMPVCreateClientIMP)(LCNPMPVHandle *,
                                                   const char *);
typedef int (*LCNPMPVHandleIMP)(LCNPMPVHandle *);
typedef void (*LCNPMPVHandleVoidIMP)(LCNPMPVHandle *);
typedef int (*LCNPMPVSetStringIMP)(LCNPMPVHandle *, const char *,
                                    const char *);
typedef int (*LCNPMPVSetPropertyIMP)(LCNPMPVHandle *, const char *, int,
                                      void *);
typedef char *(*LCNPMPVGetStringIMP)(LCNPMPVHandle *, const char *);
typedef int (*LCNPMPVGetPropertyIMP)(LCNPMPVHandle *, const char *, int,
                                      void *);
typedef int (*LCNPMPVCommandStringIMP)(LCNPMPVHandle *, const char *);
typedef int (*LCNPMPVCommandIMP)(LCNPMPVHandle *, const char **);
typedef int (*LCNPMPVCommandAsyncIMP)(LCNPMPVHandle *, uint64_t,
                                       const char **);
// mpv_node 与 libmpv client.h 布局一致（只读判定用，绝不改应用的
// 节点；拦截时只把 result 置 MPV_FORMAT_NONE）。format：
// STRING=1、FLAG=3、INT64=4、DOUBLE=5、NODE_ARRAY=7。
typedef struct LCNPMPVNode LCNPMPVNode;
typedef struct LCNPMPVNodeList {
    int num;
    LCNPMPVNode *values;
    char **keys;
} LCNPMPVNodeList;
struct LCNPMPVNode {
    union {
        char *string;
        int flag;
        int64_t int64;
        double double_;
        LCNPMPVNodeList *list;
        void *ba;
    } u;
    int format;
};
typedef int (*LCNPMPVCommandNodeIMP)(LCNPMPVHandle *, LCNPMPVNode *,
                                      LCNPMPVNode *);
typedef int (*LCNPMPVCommandNodeAsyncIMP)(LCNPMPVHandle *, uint64_t,
                                           LCNPMPVNode *);
typedef void *(*LCNPMPVWaitEventIMP)(LCNPMPVHandle *, double);
typedef int (*LCNPMPVObserveIMP)(LCNPMPVHandle *, uint64_t, const char *,
                                  int);
typedef void (*LCNPMPVFreeIMP)(void *);

static LCNPMPVCreateIMP LCNPMPVOriginalCreate = NULL;
static LCNPMPVCreateClientIMP LCNPMPVOriginalCreateClient = NULL;
static LCNPMPVCreateClientIMP LCNPMPVOriginalCreateWeakClient = NULL;
static LCNPMPVHandleIMP LCNPMPVOriginalInitialize = NULL;
static LCNPMPVHandleVoidIMP LCNPMPVOriginalTerminateDestroy = NULL;
static LCNPMPVHandleVoidIMP LCNPMPVOriginalDestroy = NULL;
static LCNPMPVSetStringIMP LCNPMPVOriginalSetPropertyString = NULL;
static LCNPMPVSetPropertyIMP LCNPMPVOriginalSetProperty = NULL;
static LCNPMPVGetStringIMP LCNPMPVOriginalGetPropertyString = NULL;
static LCNPMPVGetPropertyIMP LCNPMPVOriginalGetProperty = NULL;
static LCNPMPVCommandStringIMP LCNPMPVOriginalCommandString = NULL;
static LCNPMPVCommandIMP LCNPMPVOriginalCommand = NULL;
static LCNPMPVCommandAsyncIMP LCNPMPVOriginalCommandAsync = NULL;
static LCNPMPVCommandNodeIMP LCNPMPVOriginalCommandNode = NULL;
static LCNPMPVCommandNodeAsyncIMP LCNPMPVOriginalCommandNodeAsync = NULL;
static LCNPMPVWaitEventIMP LCNPMPVOriginalWaitEvent = NULL;
static LCNPMPVObserveIMP LCNPMPVOriginalObserveProperty = NULL;
static LCNPMPVSetStringIMP LCNPMPVOriginalSetOptionString = NULL;
static LCNPMPVCommandStringIMP LCNPMPVOriginalLoadConfigFile = NULL;
static LCNPMPVFreeIMP LCNPMPVOriginalFree = NULL;

// handle(指针) -> @{@"autoPaused": @BOOL, @"manualPaused": @BOOL}
// manualPaused：没盖着时应用/用户主动暂停过。盖着期间这类句柄
// 解除暂停不拦、不记待恢复（手动暂停不动）；只有插件自动暂停
// 过的、或盖着期间新起播的真视频才拦。
static NSMutableDictionary<NSValue *, NSMutableDictionary *> *LCNPMPVHandles;

static BOOL LCNPHasActivePiP(void) {
    NSArray<AVPictureInPictureController *> *controllers = nil;
    @synchronized (LCNPGuestVideoAutoPause.class) {
        controllers = LCNPTrackedPiPControllers.allObjects ?: @[];
    }
    for (AVPictureInPictureController *controller in controllers) {
        if (controller.isPictureInPictureActive) return YES;
    }
    return NO;
}

static void LCNPMPVTrackHandle(LCNPMPVHandle *handle) {
    if (handle == NULL) return;
    @synchronized (LCNPGuestVideoAutoPause.class) {
        if (LCNPMPVHandles == nil) {
            LCNPMPVHandles = [NSMutableDictionary dictionary];
        }
        NSValue *key = [NSValue valueWithPointer:handle];
        if (LCNPMPVHandles[key] == nil) {
            LCNPMPVHandles[key] =
                [@{@"autoPaused": @NO} mutableCopy];
        }
    }
}

static void LCNPMPVForgetHandle(LCNPMPVHandle *handle) {
    if (handle == NULL) return;
    @synchronized (LCNPGuestVideoAutoPause.class) {
        [LCNPMPVHandles removeObjectForKey:
            [NSValue valueWithPointer:handle]];
    }
}

static void LCNPMPVSetAutoPaused(LCNPMPVHandle *handle, BOOL value) {
    if (handle == NULL) return;
    LCNPMPVTrackHandle(handle);
    @synchronized (LCNPGuestVideoAutoPause.class) {
        LCNPMPVHandles[[NSValue valueWithPointer:handle]]
            [@"autoPaused"] = @(value);
    }
}

static BOOL LCNPMPVIsAutoPaused(LCNPMPVHandle *handle) {
    @synchronized (LCNPGuestVideoAutoPause.class) {
        return [LCNPMPVHandles[[NSValue valueWithPointer:handle]]
                    [@"autoPaused"] boolValue];
    }
}

static void LCNPMPVSetManualPaused(LCNPMPVHandle *handle, BOOL value) {
    if (handle == NULL) return;
    LCNPMPVTrackHandle(handle);
    @synchronized (LCNPGuestVideoAutoPause.class) {
        LCNPMPVHandles[[NSValue valueWithPointer:handle]]
            [@"manualPaused"] = @(value);
    }
}

static BOOL LCNPMPVIsManualPaused(LCNPMPVHandle *handle) {
    @synchronized (LCNPGuestVideoAutoPause.class) {
        return [LCNPMPVHandles[[NSValue valueWithPointer:handle]]
                    [@"manualPaused"] boolValue];
    }
}

static BOOL LCNPMPVStringIsTrue(const char *value) {
    return value != NULL &&
        (strcasecmp(value, "yes") == 0 || strcmp(value, "1") == 0 ||
         strcasecmp(value, "true") == 0 || strcasecmp(value, "on") == 0);
}

static BOOL LCNPMPVStringIsFalse(const char *value) {
    return value != NULL &&
        (strcasecmp(value, "no") == 0 || strcmp(value, "0") == 0 ||
         strcasecmp(value, "false") == 0 || strcasecmp(value, "off") == 0);
}

// 读字符串属性并释放 mpv 分配的内存；读不到返回 nil。
static NSString *LCNPMPVGetString(LCNPMPVHandle *handle,
                                   const char *name) {
    if (handle == NULL || LCNPMPVOriginalGetPropertyString == NULL) {
        return nil;
    }
    char *raw = LCNPMPVOriginalGetPropertyString(handle, name);
    if (raw == NULL) return nil;
    NSString *value = [NSString stringWithUTF8String:raw];
    if (LCNPMPVOriginalFree != NULL) {
        LCNPMPVOriginalFree(raw);
    }
    return value;
}

static BOOL LCNPMPVIsPaused(LCNPMPVHandle *handle) {
    NSString *paused = LCNPMPVGetString(handle, "pause");
    return paused != nil && LCNPMPVStringIsTrue(paused.UTF8String);
}

// 当前文件是否真有视频轨。只看 vid=no 不够：vid=auto 的纯音频
// 文件 vid 不是 no，照旧口径会被误暂停/误拦。优先查 track-list
// 里已选中的非专辑封面视频轨；查不到轨道表再退回 vid 编号 /
// 画面宽高。判不准时返回 NO，宁可漏停不误停纯音乐。
static BOOL LCNPMPVHasVideoTrack(LCNPMPVHandle *handle) {
    @try {
        NSString *vid = LCNPMPVGetString(handle, "vid");
        if ([vid isEqualToString:@"no"]) return NO;
        NSString *countValue = LCNPMPVGetString(handle, "track-list/count");
        NSInteger count = countValue.integerValue;
        if (count > 0) {
            for (NSInteger index = 0; index < MIN(count, 64); index++) {
                NSString *prefix = [NSString stringWithFormat:
                    @"track-list/%ld/", (long)index];
                NSString *type = LCNPMPVGetString(handle,
                    [prefix stringByAppendingString:@"type"].UTF8String);
                if (![type isEqualToString:@"video"]) continue;
                NSString *albumArt = LCNPMPVGetString(handle,
                    [prefix stringByAppendingString:@"albumart"].UTF8String);
                if (albumArt != nil &&
                    LCNPMPVStringIsTrue(albumArt.UTF8String)) {
                    continue; // 专辑封面不是视频，纯音乐不动
                }
                NSString *selected = LCNPMPVGetString(handle,
                    [prefix stringByAppendingString:@"selected"].UTF8String);
                if (selected == nil ||
                    LCNPMPVStringIsTrue(selected.UTF8String)) {
                    return YES;
                }
            }
            return NO; // 有轨道表但没有选中的真视频轨
        }
        if (vid != nil && vid.integerValue > 0) return YES;
        NSString *width = LCNPMPVGetString(handle, "width");
        NSString *height = LCNPMPVGetString(handle, "height");
        return width.integerValue > 0 && height.integerValue > 0;
    } @catch (NSException *exception) {
        return NO;
    }
}

// 暂停单个句柄：只停真正在播的视频。已手动暂停/纯音频/空闲不动，
// 也不记待恢复；真停了才记 autoPaused，进页面才恢复。
static void LCNPMPVPauseHandle(LCNPMPVHandle *handle,
                               BOOL markManualIfAlreadyPaused) {
    if (handle == NULL ||
        LCNPMPVOriginalSetPropertyString == NULL ||
        LCNPMPVOriginalGetPropertyString == NULL) {
        return;
    }
    @try {
        if (LCNPHasActivePiP()) return; // 画中画浮窗播放绝不碰
        if (LCNPMPVIsPaused(handle)) {
            // 盖着前已暂停：多半是用户手动暂停，记下，盖着期间
            // 应用解除暂停不拦、不替用户恢复。
            if (markManualIfAlreadyPaused &&
                !LCNPMPVIsAutoPaused(handle)) {
                LCNPMPVSetManualPaused(handle, YES);
            }
            return;
        }
        if (!LCNPMPVHasVideoTrack(handle)) return; // 纯音频不动
        NSString *idle = LCNPMPVGetString(handle, "idle-active");
        if (idle != nil && LCNPMPVStringIsTrue(idle.UTF8String)) {
            return; // 没加载文件，谈不上在播
        }
        if (LCNPMPVOriginalSetPropertyString(handle, "pause", "yes") == 0) {
            LCNPMPVSetManualPaused(handle, NO);
            LCNPMPVSetAutoPaused(handle, YES);
        }
    } @catch (NSException *exception) {
    }
}

static void LCNPMPVPausePlayingMarked(BOOL markManualIfAlreadyPaused) {
    if (LCNPHasActivePiP()) return; // 画中画浮窗播放绝不碰
    NSArray<NSValue *> *handles = nil;
    @synchronized (LCNPGuestVideoAutoPause.class) {
        handles = LCNPMPVHandles.allKeys ?: @[];
    }
    for (NSValue *key in handles) {
        LCNPMPVPauseHandle((LCNPMPVHandle *)key.pointerValue,
                           markManualIfAlreadyPaused);
    }
}

static void LCNPMPVPausePlaying(void) {
    LCNPMPVPausePlayingMarked(YES);
}

// 有限次复查：盖着那一刻只扫一次会漏——轨道未就绪（track-list
// 空、vid/宽高还没出来）、idle-active 未清、句柄盖着后才新建、
// loadfile 后自动起播，单扫都判成纯音频/空闲放过，之后真播起来
// 又不一定再走 set pause no，桌面/任务卡下就一直出声。盖着期间
// 按固定间隔有限次复扫全部句柄（新句柄靠各钩子登记进表），真在
// 播的视频补暂停并记待恢复；完全进入（playing/回前台/取消盖着）
// 立刻作废整批复查再恢复。复查不记手动暂停：盖着后才见到/才
// 暂停的句柄不能记 manual，否则之后解除暂停会被当手动放行。
// 盖着期间新建播放器、loadfile/切集、轨道未就绪时解除暂停被
// 放行，都会再排一批新的有限复查，盖多久都有新起播被复扫到，
// 但每批次数固定、不常驻轮询耗电。
static NSUInteger LCNPMPVRecheckGeneration = 0;

static void LCNPMPVStopRechecks(void) {
    @synchronized (LCNPGuestVideoAutoPause.class) {
        LCNPMPVRecheckGeneration += 1;
    }
}

static void LCNPMPVRebindAllImages(void);
static void LCNPMPVScheduleRechecks(void) {
    if (!LCNPVideoHomePaused) return;
    NSUInteger generation = 0;
    @synchronized (LCNPGuestVideoAutoPause.class) {
        generation = ++LCNPMPVRecheckGeneration;
    }
    // 累计延迟（秒）：先密后疏共 13 次，盖住轨道就绪与起播的
    // 常见窗口；新一批排上会作废旧批，不叠加。
    static const NSTimeInterval delays[] = {
        0.25, 0.5, 1.0, 1.5, 2.0, 3.0, 4.0,
        5.0, 7.0, 10.0, 14.0, 20.0, 30.0,
    };
    for (size_t i = 0; i < sizeof(delays) / sizeof(delays[0]); i++) {
        dispatch_after(
            dispatch_time(DISPATCH_TIME_NOW,
                          (int64_t)(delays[i] * NSEC_PER_SEC)),
            dispatch_get_main_queue(), ^{
            NSUInteger current = 0;
            @synchronized (LCNPGuestVideoAutoPause.class) {
                current = LCNPMPVRecheckGeneration;
            }
            if (current != generation || !LCNPVideoHomePaused) return;
            // 懒绑定槽位起播后才解析成真地址，复查时补绑一次再暂停。
            LCNPMPVRebindAllImages();
            LCNPMPVPausePlayingMarked(NO);
        });
    }
}

static void LCNPMPVResumeAutoPaused(void) {
    if (LCNPVideoHomePaused) return;
    NSArray<NSValue *> *handles = nil;
    @synchronized (LCNPGuestVideoAutoPause.class) {
        handles = LCNPMPVHandles.allKeys ?: @[];
    }
    for (NSValue *key in handles) {
        LCNPMPVHandle *handle = (LCNPMPVHandle *)key.pointerValue;
        if (!LCNPMPVIsAutoPaused(handle)) continue;
        LCNPMPVSetAutoPaused(handle, NO);
        LCNPMPVSetManualPaused(handle, NO);
        @try {
            // 应用已自己恢复就按它当前状态走，不重复下命令。
            if (LCNPMPVIsPaused(handle) &&
                LCNPMPVOriginalSetPropertyString != NULL) {
                LCNPMPVOriginalSetPropertyString(handle, "pause", "no");
            }
        } @catch (NSException *exception) {
        }
    }
}

// 盖着期间应用要解除暂停：只拦插件自动暂停过的、或盖着期间
// 新起播的真视频，保留/补记待恢复，进页面才真恢复。纯音频、
// 画中画、手动暂停过的句柄一律放行且不记待恢复。
// 返回 YES 表示已拦截，调用方直接报成功、不调原函数。
static BOOL LCNPMPVBlockUnpauseWhileCovered(LCNPMPVHandle *handle) {
    if (!LCNPVideoHomePaused || handle == NULL) return NO;
    if (LCNPMPVIsAutoPaused(handle)) return YES;
    if (LCNPMPVIsManualPaused(handle) || LCNPHasActivePiP()) {
        return NO;
    }
    if (!LCNPMPVHasVideoTrack(handle)) {
        // 轨道未就绪判不准：这次放行，但排一批复查，轨道出来后
        // 若真在播视频就补暂停（纯音频复查仍不动）。
        LCNPMPVScheduleRechecks();
        return NO;
    }
    LCNPMPVSetAutoPaused(handle, YES);
    return YES;
}

// 应用解除暂停的统一判定：盖着按上面口径拦、没盖着清记录放行。
static BOOL LCNPMPVHandleUnpauseAttempt(LCNPMPVHandle *handle) {
    LCNPMPVTrackHandle(handle);
    if (LCNPMPVBlockUnpauseWhileCovered(handle)) return YES;
    if (!LCNPVideoHomePaused) {
        LCNPMPVSetAutoPaused(handle, NO);
        LCNPMPVSetManualPaused(handle, NO);
    }
    return NO;
}

// 应用主动暂停：没盖着是手动暂停，清待恢复并记手动；盖着时
// 用户点不到页面，是应用自己暂停，不能清掉待恢复记录。
static void LCNPMPVHandlePauseAttempt(LCNPMPVHandle *handle) {
    LCNPMPVTrackHandle(handle);
    if (!LCNPVideoHomePaused) {
        LCNPMPVSetAutoPaused(handle, NO);
        LCNPMPVSetManualPaused(handle, YES);
    }
}

static LCNPMPVHandle *LCNPMPVCreateHook(void) {
    LCNPMPVHandle *handle = LCNPMPVOriginalCreate != NULL
        ? LCNPMPVOriginalCreate() : NULL;
    LCNPMPVTrackHandle(handle);
    return handle;
}
static LCNPMPVHandle *LCNPMPVCreateClientHook(LCNPMPVHandle *handle,
                                               const char *name) {
    LCNPMPVTrackHandle(handle);
    LCNPMPVHandle *client = LCNPMPVOriginalCreateClient != NULL
        ? LCNPMPVOriginalCreateClient(handle, name) : NULL;
    LCNPMPVTrackHandle(client);
    return client;
}
static LCNPMPVHandle *LCNPMPVCreateWeakClientHook(LCNPMPVHandle *handle,
                                                   const char *name) {
    LCNPMPVTrackHandle(handle);
    LCNPMPVHandle *client = LCNPMPVOriginalCreateWeakClient != NULL
        ? LCNPMPVOriginalCreateWeakClient(handle, name) : NULL;
    LCNPMPVTrackHandle(client);
    return client;
}
static int LCNPMPVInitializeHook(LCNPMPVHandle *handle) {
    LCNPMPVTrackHandle(handle);
    int result = LCNPMPVOriginalInitialize != NULL
        ? LCNPMPVOriginalInitialize(handle) : -1;
    // 盖着期间新建播放器自动起播：初始化完立刻按暂停口径停住。
    if (result == 0 && LCNPVideoHomePaused) {
        // 新建句柄默认暂停不算手动暂停，之后应用起播仍要拦。
        // 初始化时多半还没加载文件/轨道未就绪，单停会漏，再排
        // 一批有限复查盯它 loadfile 后是否真播起来。
        LCNPMPVPauseHandle(handle, NO);
        LCNPMPVScheduleRechecks();
    }
    return result;
}
static void LCNPMPVTerminateDestroyHook(LCNPMPVHandle *handle) {
    LCNPMPVForgetHandle(handle);
    if (LCNPMPVOriginalTerminateDestroy != NULL) {
        LCNPMPVOriginalTerminateDestroy(handle);
    }
}
static void LCNPMPVDestroyHook(LCNPMPVHandle *handle) {
    LCNPMPVForgetHandle(handle);
    if (LCNPMPVOriginalDestroy != NULL) {
        LCNPMPVOriginalDestroy(handle);
    }
}
static int LCNPMPVSetPropertyStringHook(LCNPMPVHandle *handle,
                                         const char *name,
                                         const char *data) {
    LCNPMPVTrackHandle(handle);
    if (name != NULL && strcmp(name, "pause") == 0) {
        if (LCNPMPVStringIsFalse(data)) {
            if (LCNPMPVHandleUnpauseAttempt(handle)) return 0;
        } else if (LCNPMPVStringIsTrue(data)) {
            LCNPMPVHandlePauseAttempt(handle);
        }
    }
    return LCNPMPVOriginalSetPropertyString != NULL
        ? LCNPMPVOriginalSetPropertyString(handle, name, data) : -1;
}
static int LCNPMPVSetPropertyHook(LCNPMPVHandle *handle, const char *name,
                                   int format, void *data) {
    LCNPMPVTrackHandle(handle);
    if (name != NULL && strcmp(name, "pause") == 0 && data != NULL) {
        // MPV_FORMAT_STRING=1（char**）、MPV_FORMAT_FLAG=3（int*）、
        // MPV_FORMAT_INT64=4（int64_t*）。
        BOOL isFalse = NO, isTrue = NO;
        if (format == 1) {
            const char *value = *(char **)data;
            isFalse = LCNPMPVStringIsFalse(value);
            isTrue = LCNPMPVStringIsTrue(value);
        } else if (format == 3) {
            isFalse = (*(int *)data == 0);
            isTrue = !isFalse;
        } else if (format == 4) {
            isFalse = (*(int64_t *)data == 0);
            isTrue = !isFalse;
        }
        if (isFalse) {
            if (LCNPMPVHandleUnpauseAttempt(handle)) return 0;
        } else if (isTrue) {
            LCNPMPVHandlePauseAttempt(handle);
        }
    }
    return LCNPMPVOriginalSetProperty != NULL
        ? LCNPMPVOriginalSetProperty(handle, name, format, data) : -1;
}
static char *LCNPMPVGetPropertyStringHook(LCNPMPVHandle *handle,
                                           const char *name) {
    LCNPMPVTrackHandle(handle);
    return LCNPMPVOriginalGetPropertyString != NULL
        ? LCNPMPVOriginalGetPropertyString(handle, name) : NULL;
}
static int LCNPMPVGetPropertyHook(LCNPMPVHandle *handle, const char *name,
                                   int format, void *data) {
    LCNPMPVTrackHandle(handle);
    return LCNPMPVOriginalGetProperty != NULL
        ? LCNPMPVOriginalGetProperty(handle, name, format, data) : -1;
}
// command 数组判定：返回 YES 表示盖着期间解除暂停、已拦截。
static BOOL LCNPMPVCommandIsBlockedUnpause(LCNPMPVHandle *handle,
                                            const char **args) {
    if (handle == NULL || args == NULL || args[0] == NULL) return NO;
    LCNPMPVTrackHandle(handle);
    if (strcmp(args[0], "set") == 0 && args[1] != NULL &&
        strcmp(args[1], "pause") == 0 && args[2] != NULL) {
        if (LCNPMPVStringIsFalse(args[2])) {
            return LCNPMPVHandleUnpauseAttempt(handle);
        }
        if (LCNPMPVStringIsTrue(args[2])) {
            LCNPMPVHandlePauseAttempt(handle);
        }
    } else if (strcmp(args[0], "cycle") == 0 && args[1] != NULL &&
               strcmp(args[1], "pause") == 0) {
        // 当前暂停着 cycle 就是解除暂停；正在播 cycle 是手动暂停。
        if (LCNPMPVIsPaused(handle)) {
            return LCNPMPVHandleUnpauseAttempt(handle);
        }
        LCNPMPVHandlePauseAttempt(handle);
    } else if (strcmp(args[0], "stop") == 0) {
        // 停播后进页面不许替用户恢复已停掉的视频。
        LCNPMPVSetAutoPaused(handle, NO);
        LCNPMPVSetManualPaused(handle, NO);
    } else if (strcmp(args[0], "loadfile") == 0 ||
               strcmp(args[0], "playlist-next") == 0 ||
               strcmp(args[0], "playlist-prev") == 0 ||
               strcmp(args[0], "playlist-play-index") == 0) {
        // 换了文件，旧文件的手动暂停记录作废；新文件盖着期间
        // 起播按真视频口径重新判定。命令放行执行（pause=yes 跨
        // 文件保留时不会起播），但句柄此前没被自动暂停过时新
        // 文件会直接播，排一批有限复查在轨道就绪后补暂停。
        LCNPMPVSetManualPaused(handle, NO);
        if (LCNPVideoHomePaused) LCNPMPVScheduleRechecks();
    }
    return NO;
}
static int LCNPMPVCommandStringHook(LCNPMPVHandle *handle,
                                     const char *command) {
    LCNPMPVTrackHandle(handle);
    if (command != NULL) {
        // 只认明确的解除暂停写法，其余命令原样放行；
        // loadfile 盖着期间放行：pause=yes 属性跨文件保留，不会起播，
        // 之后应用再 set pause no 会被上面的判定拦下。
        char buffer[128];
        size_t length = strlen(command);
        if (length < sizeof(buffer)) {
            memcpy(buffer, command, length + 1);
            char *args[4] = {NULL, NULL, NULL, NULL};
            int count = 0;
            char *save = NULL;
            char *token = strtok_r(buffer, " \t", &save);
            while (token != NULL && count < 3) {
                args[count++] = token;
                token = strtok_r(NULL, " \t", &save);
            }
            if (count > 0 &&
                LCNPMPVCommandIsBlockedUnpause(
                    handle, (const char **)args)) {
                return 0;
            }
        }
    }
    return LCNPMPVOriginalCommandString != NULL
        ? LCNPMPVOriginalCommandString(handle, command) : -1;
}
static int LCNPMPVCommandHook(LCNPMPVHandle *handle, const char **args) {
    if (LCNPMPVCommandIsBlockedUnpause(handle, args)) return 0;
    LCNPMPVTrackHandle(handle);
    return LCNPMPVOriginalCommand != NULL
        ? LCNPMPVOriginalCommand(handle, args) : -1;
}
static int LCNPMPVCommandAsyncHook(LCNPMPVHandle *handle,
                                    uint64_t replyUserdata,
                                    const char **args) {
    if (LCNPMPVCommandIsBlockedUnpause(handle, args)) return 0;
    LCNPMPVTrackHandle(handle);
    return LCNPMPVOriginalCommandAsync != NULL
        ? LCNPMPVOriginalCommandAsync(handle, replyUserdata, args) : -1;
}
// command_node 的参数是节点数组（如 ["set","pause","no"]，暂停值
// 也可能是 flag/int64/double）。转成字符串数组复用同一判定；
// 形状不认（非数组、命令名非字符串）一律放行原函数，绝不误拦。
static const char *LCNPMPVNodeArgString(LCNPMPVNode *node) {
    if (node == NULL) return NULL;
    switch (node->format) {
        case 1: // MPV_FORMAT_STRING
        case 2: // MPV_FORMAT_OSD_STRING
            return node->u.string;
        case 3: // MPV_FORMAT_FLAG
            return node->u.flag != 0 ? "yes" : "no";
        case 4: // MPV_FORMAT_INT64
            return node->u.int64 != 0 ? "yes" : "no";
        case 5: // MPV_FORMAT_DOUBLE
            return node->u.double_ != 0 ? "yes" : "no";
        default:
            return NULL;
    }
}
static BOOL LCNPMPVCommandNodeIsBlockedUnpause(LCNPMPVHandle *handle,
                                                LCNPMPVNode *args) {
    if (handle == NULL || args == NULL || args->format != 7 ||
        args->u.list == NULL || args->u.list->values == NULL ||
        args->u.list->num < 1 || args->u.list->num > 64) {
        return NO;
    }
    const char *converted[4] = {NULL, NULL, NULL, NULL};
    int count = MIN(args->u.list->num, 3);
    for (int i = 0; i < count; i++) {
        converted[i] = LCNPMPVNodeArgString(&args->u.list->values[i]);
    }
    if (converted[0] == NULL) return NO;
    return LCNPMPVCommandIsBlockedUnpause(handle, converted);
}
static int LCNPMPVCommandNodeHook(LCNPMPVHandle *handle,
                                   LCNPMPVNode *args,
                                   LCNPMPVNode *result) {
    if (LCNPMPVCommandNodeIsBlockedUnpause(handle, args)) {
        // 拦截报成功：result 置空节点，应用 mpv_free_node_contents
        // 对 MPV_FORMAT_NONE 不释放任何东西，不会崩。
        if (result != NULL) {
            result->format = 0;
            result->u.string = NULL;
        }
        return 0;
    }
    LCNPMPVTrackHandle(handle);
    return LCNPMPVOriginalCommandNode != NULL
        ? LCNPMPVOriginalCommandNode(handle, args, result) : -1;
}
static int LCNPMPVCommandNodeAsyncHook(LCNPMPVHandle *handle,
                                        uint64_t replyUserdata,
                                        LCNPMPVNode *args) {
    if (LCNPMPVCommandNodeIsBlockedUnpause(handle, args)) return 0;
    LCNPMPVTrackHandle(handle);
    return LCNPMPVOriginalCommandNodeAsync != NULL
        ? LCNPMPVOriginalCommandNodeAsync(handle, replyUserdata, args)
        : -1;
}
static void *LCNPMPVWaitEventHook(LCNPMPVHandle *handle, double timeout) {
    LCNPMPVTrackHandle(handle);
    return LCNPMPVOriginalWaitEvent != NULL
        ? LCNPMPVOriginalWaitEvent(handle, timeout) : NULL;
}
static int LCNPMPVObservePropertyHook(LCNPMPVHandle *handle,
                                       uint64_t replyUserdata,
                                       const char *name, int format) {
    LCNPMPVTrackHandle(handle);
    return LCNPMPVOriginalObserveProperty != NULL
        ? LCNPMPVOriginalObserveProperty(handle, replyUserdata, name,
                                          format)
        : -1;
}
static int LCNPMPVSetOptionStringHook(LCNPMPVHandle *handle,
                                       const char *name, const char *data) {
    LCNPMPVTrackHandle(handle);
    return LCNPMPVOriginalSetOptionString != NULL
        ? LCNPMPVOriginalSetOptionString(handle, name, data) : -1;
}
static int LCNPMPVLoadConfigFileHook(LCNPMPVHandle *handle,
                                      const char *filename) {
    LCNPMPVTrackHandle(handle);
    return LCNPMPVOriginalLoadConfigFile != NULL
        ? LCNPMPVOriginalLoadConfigFile(handle, filename) : -1;
}

struct LCNPMPVRebind {
    const char *name;
    void *replacement;
    void **original;
};

static struct LCNPMPVRebind LCNPMPVRebinds[] = {
    {"mpv_create", (void *)LCNPMPVCreateHook,
     (void **)&LCNPMPVOriginalCreate},
    {"mpv_create_client", (void *)LCNPMPVCreateClientHook,
     (void **)&LCNPMPVOriginalCreateClient},
    {"mpv_create_weak_client", (void *)LCNPMPVCreateWeakClientHook,
     (void **)&LCNPMPVOriginalCreateWeakClient},
    {"mpv_initialize", (void *)LCNPMPVInitializeHook,
     (void **)&LCNPMPVOriginalInitialize},
    {"mpv_terminate_destroy", (void *)LCNPMPVTerminateDestroyHook,
     (void **)&LCNPMPVOriginalTerminateDestroy},
    {"mpv_destroy", (void *)LCNPMPVDestroyHook,
     (void **)&LCNPMPVOriginalDestroy},
    {"mpv_set_property_string", (void *)LCNPMPVSetPropertyStringHook,
     (void **)&LCNPMPVOriginalSetPropertyString},
    {"mpv_set_property", (void *)LCNPMPVSetPropertyHook,
     (void **)&LCNPMPVOriginalSetProperty},
    {"mpv_get_property_string", (void *)LCNPMPVGetPropertyStringHook,
     (void **)&LCNPMPVOriginalGetPropertyString},
    {"mpv_get_property", (void *)LCNPMPVGetPropertyHook,
     (void **)&LCNPMPVOriginalGetProperty},
    {"mpv_command_string", (void *)LCNPMPVCommandStringHook,
     (void **)&LCNPMPVOriginalCommandString},
    {"mpv_command", (void *)LCNPMPVCommandHook,
     (void **)&LCNPMPVOriginalCommand},
    {"mpv_command_async", (void *)LCNPMPVCommandAsyncHook,
     (void **)&LCNPMPVOriginalCommandAsync},
    {"mpv_command_node", (void *)LCNPMPVCommandNodeHook,
     (void **)&LCNPMPVOriginalCommandNode},
    {"mpv_command_node_async", (void *)LCNPMPVCommandNodeAsyncHook,
     (void **)&LCNPMPVOriginalCommandNodeAsync},
    {"mpv_wait_event", (void *)LCNPMPVWaitEventHook,
     (void **)&LCNPMPVOriginalWaitEvent},
    {"mpv_observe_property", (void *)LCNPMPVObservePropertyHook,
     (void **)&LCNPMPVOriginalObserveProperty},
    {"mpv_set_option_string", (void *)LCNPMPVSetOptionStringHook,
     (void **)&LCNPMPVOriginalSetOptionString},
    {"mpv_load_config_file", (void *)LCNPMPVLoadConfigFileHook,
     (void **)&LCNPMPVOriginalLoadConfigFile},
};

// segname 是 16 字节定长字段，未必 NUL 结尾：定长比较，
// 绝不 strcmp 读过字段尾。
static BOOL LCNPMPVSegmentNameEquals(
    const struct segment_command_64 *segment, const char *name) {
    return segment != NULL && name != NULL &&
        strncmp(segment->segname, name, 16) == 0;
}

// 改写单个镜像里指向 mpv_* 的 GOT 指针。只处理懒/非懒符号指针段，
// 页改可写失败就跳过该槽位，绝不硬写只读页带崩客体。
static void LCNPMPVRebindImage(const struct mach_header *header,
                                intptr_t slide) {
    if (header == NULL || header->magic != MH_MAGIC_64) return;
    const struct mach_header_64 *header64 =
        (const struct mach_header_64 *)header;
    if (header64->ncmds == 0 || header64->ncmds > 512 ||
        header64->sizeofcmds == 0 || header64->sizeofcmds > (1u << 24)) {
        return;
    }
    uintptr_t commandsStart = (uintptr_t)(header64 + 1);
    uintptr_t commandsEnd = commandsStart + header64->sizeofcmds;
    uintptr_t cursor = commandsStart;
    const struct segment_command_64 *linkedit = NULL;
    const struct symtab_command *symtab = NULL;
    const struct dysymtab_command *dysymtab = NULL;
    for (uint32_t i = 0; i < header64->ncmds; i++) {
        if (cursor + sizeof(struct load_command) > commandsEnd) return;
        const struct load_command *command =
            (const struct load_command *)cursor;
        if (command->cmdsize < sizeof(struct load_command) ||
            cursor + command->cmdsize > commandsEnd) {
            return;
        }
        if (command->cmd == LC_SEGMENT_64 &&
            command->cmdsize >= sizeof(struct segment_command_64)) {
            const struct segment_command_64 *segment =
                (const struct segment_command_64 *)cursor;
            if (LCNPMPVSegmentNameEquals(segment, "__LINKEDIT")) {
                linkedit = segment;
            }
        } else if (command->cmd == LC_SYMTAB &&
                   command->cmdsize >= sizeof(struct symtab_command)) {
            symtab = (const struct symtab_command *)cursor;
        } else if (command->cmd == LC_DYSYMTAB &&
                   command->cmdsize >=
                       sizeof(struct dysymtab_command)) {
            dysymtab = (const struct dysymtab_command *)cursor;
        }
        cursor += command->cmdsize;
    }
    if (linkedit == NULL || symtab == NULL || dysymtab == NULL ||
        dysymtab->indirectsymoff == 0 || dysymtab->nindirectsyms == 0) {
        return;
    }
    // 符号表/字符串/间接表必须落在 __LINKEDIT 文件范围内，
    // 新系统 chained fixups 等布局变化时宁可跳过也不越界读带崩客体。
    uint64_t linkeditEnd = linkedit->fileoff + linkedit->filesize;
    if (linkeditEnd < linkedit->fileoff ||
        symtab->symoff < linkedit->fileoff ||
        (uint64_t)symtab->symoff +
                (uint64_t)symtab->nsyms * sizeof(struct nlist_64) >
            linkeditEnd ||
        symtab->stroff < linkedit->fileoff ||
        (uint64_t)symtab->stroff + symtab->strsize > linkeditEnd ||
        dysymtab->indirectsymoff < linkedit->fileoff ||
        (uint64_t)dysymtab->indirectsymoff +
                (uint64_t)dysymtab->nindirectsyms * sizeof(uint32_t) >
            linkeditEnd) {
        return;
    }
    uintptr_t linkeditBase =
        (uintptr_t)slide + (uintptr_t)linkedit->vmaddr -
        (uintptr_t)linkedit->fileoff;
    const struct nlist_64 *symbols =
        (const struct nlist_64 *)(linkeditBase + symtab->symoff);
    const char *strings = (const char *)(linkeditBase + symtab->stroff);
    const uint32_t *indirect =
        (const uint32_t *)(linkeditBase + dysymtab->indirectsymoff);
    long pageSize = sysconf(_SC_PAGESIZE);
    if (pageSize <= 0) pageSize = 16384;

    cursor = commandsStart;
    for (uint32_t i = 0; i < header64->ncmds; i++) {
        const struct load_command *command =
            (const struct load_command *)cursor;
        if (command->cmd == LC_SEGMENT_64 &&
            command->cmdsize >= sizeof(struct segment_command_64)) {
            const struct segment_command_64 *segment =
                (const struct segment_command_64 *)cursor;
            if (command->cmdsize <
                sizeof(struct segment_command_64) +
                    (size_t)segment->nsects * sizeof(struct section_64)) {
                cursor += command->cmdsize;
                continue;
            }
            const struct section_64 *sections =
                (const struct section_64 *)(segment + 1);
            for (uint32_t s = 0; s < segment->nsects; s++) {
                const struct section_64 *section = &sections[s];
                uint32_t type = section->flags & SECTION_TYPE;
                if (type != S_LAZY_SYMBOL_POINTERS &&
                    type != S_NON_LAZY_SYMBOL_POINTERS) {
                    continue;
                }
                // section 必须落在所属 segment 的 vm 范围内，
                // 布局异常/新变体宁可跳过也不解引用野槽位。
                if (section->addr < segment->vmaddr ||
                    section->size >
                        segment->vmsize -
                            (section->addr - segment->vmaddr)) {
                    continue;
                }
                size_t count = (size_t)(section->size / sizeof(void *));
                if ((uint64_t)section->reserved1 + count >
                    dysymtab->nindirectsyms) {
                    continue;
                }
                for (size_t slot = 0; slot < count; slot++) {
                    uint32_t symbolIndex =
                        indirect[section->reserved1 + slot];
                    if (symbolIndex == INDIRECT_SYMBOL_ABS ||
                        symbolIndex == INDIRECT_SYMBOL_LOCAL ||
                        symbolIndex >= symtab->nsyms) {
                        continue;
                    }
                    uint32_t nameOffset =
                        symbols[symbolIndex].n_un.n_strx;
                    if (nameOffset >= symtab->strsize) continue;
                    const char *name = strings + nameOffset;
                    // 符号名必须在字符串表内 NUL 结尾，
                    // 否则 strcmp 会读过表尾。
                    if (memchr(name, '\0',
                               symtab->strsize - nameOffset) == NULL) {
                        continue;
                    }
                    if (name[0] == '_') name++;
                    for (size_t r = 0;
                         r < sizeof(LCNPMPVRebinds) /
                                 sizeof(LCNPMPVRebinds[0]);
                         r++) {
                        if (strcmp(name, LCNPMPVRebinds[r].name) != 0) {
                            continue;
                        }
                        uintptr_t slotRaw =
                            (uintptr_t)slide +
                            (uintptr_t)section->addr +
                            slot * sizeof(void *);
                        // 槽位指针须对齐，未对齐解引用在 arm64
                        // 上直接崩，跳过不碰。
                        if (slotRaw % sizeof(void *) != 0) break;
                        void **slotAddress = (void **)slotRaw;
                        void *current = *slotAddress;
                        if (current == LCNPMPVRebinds[r].replacement) {
                            break;
                        }
                        // 只改已解析成真原函数的槽位：懒绑定 stub、
                        // chained fixup 编码值、PAC 签名指针都不等于
                        // dlsym 原地址，硬写会带崩客体；跳过等复查补绑。
                        if (LCNPMPVRebinds[r].original == NULL ||
                            *LCNPMPVRebinds[r].original == NULL ||
                            current != *LCNPMPVRebinds[r].original) {
                            break;
                        }
                        uintptr_t page =
                            (uintptr_t)slotAddress &
                            ~((uintptr_t)pageSize - 1);
                        kern_return_t protectResult = vm_protect(
                            mach_task_self(), (vm_address_t)page,
                            (vm_size_t)pageSize, FALSE,
                            VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
                        if (protectResult == KERN_SUCCESS) {
                            *slotAddress = LCNPMPVRebinds[r].replacement;
                            // __DATA_CONST 恢复只读；__DATA 本就可写
                            // （懒绑定槽位 dyld 还要回写），保持可写，
                            // 绝不能改成只读害后续懒绑定写崩。
                            if (LCNPMPVSegmentNameEquals(
                                    segment, "__DATA_CONST")) {
                                vm_protect(mach_task_self(),
                                           (vm_address_t)page,
                                           (vm_size_t)pageSize, FALSE,
                                           VM_PROT_READ);
                            }
                        }
                        break;
                    }
                }
            }
        }
        cursor += command->cmdsize;
    }
}

static void LCNPMPVRefreshOriginals(void) {
    for (size_t r = 0;
         r < sizeof(LCNPMPVRebinds) / sizeof(LCNPMPVRebinds[0]); r++) {
        if (LCNPMPVRebinds[r].original == NULL ||
            *LCNPMPVRebinds[r].original != NULL) {
            continue;
        }
        void *symbol = dlsym(RTLD_DEFAULT, LCNPMPVRebinds[r].name);
        if (symbol != NULL && symbol != LCNPMPVRebinds[r].replacement) {
            *LCNPMPVRebinds[r].original = symbol;
        }
    }
    if (LCNPMPVOriginalFree == NULL) {
        LCNPMPVOriginalFree =
            (LCNPMPVFreeIMP)dlsym(RTLD_DEFAULT, "mpv_free");
    }
}
static void LCNPMPVRebindAllImages(void) {
    // libmpv 晚加载时原函数起初拿不到，每轮重绑前先补取，
    // 否则槽位因 current≠original 永远跳过、mpv 暂停整路失效。
    LCNPMPVRefreshOriginals();
    uint32_t count = _dyld_image_count();
    for (uint32_t i = 0; i < count; i++) {
        const char *path = _dyld_get_image_name(i);
        if (path == NULL) continue;
        // 只动客体应用包内镜像（主程序与内嵌 framework）；
        // libmpv 自身内部调用不改，防递归；系统库不碰。
        if (strstr(path, ".app/") == NULL) continue;
        if (strstr(path, "libmpv") != NULL) continue;
        LCNPMPVRebindImage(_dyld_get_image_header(i),
                            _dyld_get_image_vmaddr_slide(i));
    }
}

static void LCNPMPVImageAdded(const struct mach_header *header,
                               intptr_t slide) {
    // 新镜像加载后再扫一遍（幂等，已改的槽位跳过）；不在 dyld
    // 回调里直接改 GOT，派回主队列。
    dispatch_async(dispatch_get_main_queue(), ^{
        LCNPMPVRebindAllImages();
    });
}

static BOOL LCNPMPVHooksInstalled = NO;
static void LCNPInstallMPVHooks(void) {
    if (LCNPMPVHooksInstalled) return;
    LCNPMPVHooksInstalled = YES;
    @try {
        // 原函数先 dlsym 拿（动态 libmpv 必在全局符号表）；
        // GOT 原值只在 dlsym 拿不到时兜底，绝不把钩子自己存成原函数。
        for (size_t r = 0;
             r < sizeof(LCNPMPVRebinds) / sizeof(LCNPMPVRebinds[0]);
             r++) {
            void *symbol = dlsym(RTLD_DEFAULT, LCNPMPVRebinds[r].name);
            if (symbol != NULL &&
                symbol != LCNPMPVRebinds[r].replacement &&
                LCNPMPVRebinds[r].original != NULL &&
                *LCNPMPVRebinds[r].original == NULL) {
                *LCNPMPVRebinds[r].original = symbol;
            }
        }
        LCNPMPVOriginalFree =
            (LCNPMPVFreeIMP)dlsym(RTLD_DEFAULT, "mpv_free");
        LCNPMPVRebindAllImages();
        _dyld_register_func_for_add_image(LCNPMPVImageAdded);
    } @catch (NSException *exception) {
    }
}

static void LCNPPausePlayingVideo(void) {
    NSArray<AVPlayer *> *players = nil;
    @synchronized (LCNPGuestVideoAutoPause.class) {
        players = LCNPTrackedPlayers.allObjects ?: @[];
        if (LCNPAutoPausedPlayers == nil) {
            LCNPAutoPausedPlayers =
                [NSMapTable weakToStrongObjectsMapTable];
        }
    }
    for (AVPlayer *player in players) {
        @try {
            float rate = player.rate;
            if (rate <= 0 || player.isExternalPlaybackActive ||
                !LCNPPlayerIsVideo(player) ||
                LCNPPlayerInActivePiP(player)) {
                continue;
            }
            @synchronized (LCNPGuestVideoAutoPause.class) {
                // 重复暂停信号保留第一次的原速率。
                if ([LCNPAutoPausedPlayers objectForKey:player] == nil) {
                    [LCNPAutoPausedPlayers setObject:@{
                        @"rate": @(rate),
                        @"item": player.currentItem ?: (id)[NSNull null],
                    } forKey:player];
                }
            }
            // 直调原 IMP，不走钩子，避免被当成手动暂停清掉恢复记录。
            if (LCNPOriginalSetRate != NULL) {
                LCNPOriginalSetRate(player, @selector(setRate:), 0);
            } else {
                [player setRate:0];
            }
        } @catch (NSException *exception) {
        }
    }
    // mpv 内核（LiLite 默认）不走 AVPlayer，同批暂停。
    LCNPMPVPausePlaying();
}

static void LCNPResumeAutoPausedVideo(void) {
    if (LCNPVideoHomePaused) return;
    NSMutableArray<NSArray *> *paused = [NSMutableArray array];
    @synchronized (LCNPGuestVideoAutoPause.class) {
        for (AVPlayer *player in LCNPAutoPausedPlayers) {
            NSDictionary *state =
                [LCNPAutoPausedPlayers objectForKey:player];
            if (state != nil) [paused addObject:@[player, state]];
        }
        [LCNPAutoPausedPlayers removeAllObjects];
    }
    for (NSArray *entry in paused) {
        AVPlayer *player = entry[0];
        NSDictionary *state = entry[1];
        @try {
            // 应用已换条目、已自己恢复、转 AirPlay/画中画：都不碰，
            // 按应用当前状态走，不替用户恢复。
            if (player.currentItem != state[@"item"] ||
                player.rate != 0 || player.isExternalPlaybackActive ||
                LCNPPlayerInActivePiP(player)) {
                continue;
            }
            float rate = [state[@"rate"] floatValue];
            if (rate > 0 && LCNPOriginalSetRate != NULL) {
                LCNPOriginalSetRate(player, @selector(setRate:), rate);
            } else if (rate > 0) {
                [player setRate:rate];
            }
        } @catch (NSException *exception) {
        }
    }
    // mpv 内核同批恢复（函数内再查 homePaused，盖着绝不恢复）。
    LCNPMPVResumeAutoPaused();
}

// 桌面/任务卡盖着（homePaused）时用户根本点不到客体页面，这时
// 应用调 play/setRate>0 必是它自己自动续播（如 lilite 回桌面、
// 切任务卡就续播），必须拦下并保留待恢复记录，完全进入应用
// 页面收到 playing 信号才真恢复。只拦自动暂停过的播放器，以及
// 盖着期间新起播的真视频；纯音乐、画中画、AirPlay 不拦。
static BOOL LCNPBlockAutoResumeWhileCovered(AVPlayer *player, float rate) {
    if (!LCNPVideoHomePaused || player == nil || rate <= 0) return NO;
    @try {
        BOOL recorded = NO;
        @synchronized (LCNPGuestVideoAutoPause.class) {
            recorded = [LCNPAutoPausedPlayers objectForKey:player] != nil;
        }
        if (!recorded &&
            (player.isExternalPlaybackActive ||
             !LCNPPlayerIsVideo(player) ||
             LCNPPlayerInActivePiP(player))) {
            return NO;
        }
        LCNPTrackPlayer(player);
        @synchronized (LCNPGuestVideoAutoPause.class) {
            if (LCNPAutoPausedPlayers == nil) {
                LCNPAutoPausedPlayers =
                    [NSMapTable weakToStrongObjectsMapTable];
            }
            NSDictionary *old =
                [LCNPAutoPausedPlayers objectForKey:player];
            // 同条目保留第一次的原速率；盖着期间换了条目（自动
            // 下一集）则按新条目记，进页面恢复新条目不恢复旧的。
            if (old == nil || old[@"item"] != player.currentItem) {
                [LCNPAutoPausedPlayers setObject:@{
                    @"rate": @(rate),
                    @"item": player.currentItem ?: (id)[NSNull null],
                } forKey:player];
            }
        }
        return YES;
    } @catch (NSException *exception) {
        return NO;
    }
}

static BOOL LCNPIsAutoPausedPlayer(AVPlayer *player) {
    @synchronized (LCNPGuestVideoAutoPause.class) {
        return [LCNPAutoPausedPlayers objectForKey:player] != nil;
    }
}

static void (*LCNPOriginalPlay)(id, SEL);
static void LCNPPlayHook(AVPlayer *self, SEL selector) {
    LCNPTrackPlayer(self);
    float rate = 1.0;
    @synchronized (LCNPGuestVideoAutoPause.class) {
        NSDictionary *old = [LCNPAutoPausedPlayers objectForKey:self];
        if (old != nil) rate = [old[@"rate"] floatValue];
    }
    if (LCNPBlockAutoResumeWhileCovered(self, rate > 0 ? rate : 1.0)) {
        return;
    }
    // 应用自己再播，盖过待恢复记录。
    LCNPForgetAutoPaused(self);
    if (LCNPOriginalPlay != NULL) LCNPOriginalPlay(self, selector);
}
static void (*LCNPOriginalPause)(id, SEL);
static void LCNPPauseHook(AVPlayer *self, SEL selector) {
    // 手动暂停绝不在切回时被恢复；但盖着期间用户点不到页面，
    // 应用自己 pause 不能清掉待恢复记录。
    if (!LCNPVideoHomePaused || !LCNPIsAutoPausedPlayer(self)) {
        LCNPForgetAutoPaused(self);
    }
    if (LCNPOriginalPause != NULL) LCNPOriginalPause(self, selector);
}
static void LCNPSetRateHook(AVPlayer *self, SEL selector, float rate) {
    if (rate > 0) {
        LCNPTrackPlayer(self);
        if (LCNPBlockAutoResumeWhileCovered(self, rate)) return;
        LCNPForgetAutoPaused(self);
    } else if (!LCNPVideoHomePaused || !LCNPIsAutoPausedPlayer(self)) {
        // 应用自己 setRate:0 也是手动暂停；我们暂停走原 IMP 不进这里。
        LCNPForgetAutoPaused(self);
    }
    if (LCNPOriginalSetRate != NULL) {
        LCNPOriginalSetRate(self, selector, rate);
    }
}
static void (*LCNPOriginalPlayImmediately)(id, SEL, float);
static void LCNPPlayImmediatelyHook(AVPlayer *self, SEL selector, float rate) {
    if (rate > 0) {
        LCNPTrackPlayer(self);
        if (LCNPBlockAutoResumeWhileCovered(self, rate)) return;
        LCNPForgetAutoPaused(self);
    } else if (!LCNPVideoHomePaused || !LCNPIsAutoPausedPlayer(self)) {
        LCNPForgetAutoPaused(self);
    }
    if (LCNPOriginalPlayImmediately != NULL) {
        LCNPOriginalPlayImmediately(self, selector, rate);
    }
}
static id (*LCNPOriginalPlayerInitItem)(id, SEL, id);
static id LCNPPlayerInitItemHook(AVPlayer *self, SEL selector, id item) {
    id result = LCNPOriginalPlayerInitItem != NULL
        ? LCNPOriginalPlayerInitItem(self, selector, item) : self;
    LCNPTrackPlayer(result);
    return result;
}
static id (*LCNPOriginalPlayerInitURL)(id, SEL, id);
static id LCNPPlayerInitURLHook(AVPlayer *self, SEL selector, id url) {
    id result = LCNPOriginalPlayerInitURL != NULL
        ? LCNPOriginalPlayerInitURL(self, selector, url) : self;
    LCNPTrackPlayer(result);
    return result;
}
static id (*LCNPOriginalPiPInitLayer)(id, SEL, id);
static id LCNPPiPInitLayerHook(AVPictureInPictureController *self,
                               SEL selector, id layer) {
    id result = LCNPOriginalPiPInitLayer != NULL
        ? LCNPOriginalPiPInitLayer(self, selector, layer) : self;
    if (result != nil) {
        @synchronized (LCNPGuestVideoAutoPause.class) {
            if (LCNPTrackedPiPControllers == nil) {
                LCNPTrackedPiPControllers =
                    [NSHashTable weakObjectsHashTable];
            }
            [LCNPTrackedPiPControllers addObject:result];
        }
    }
    return result;
}
static id (*LCNPOriginalPiPInitSource)(id, SEL, id);
static id LCNPPiPInitSourceHook(AVPictureInPictureController *self,
                                SEL selector, id source) {
    id result = LCNPOriginalPiPInitSource != NULL
        ? LCNPOriginalPiPInitSource(self, selector, source) : self;
    if (result != nil) {
        @synchronized (LCNPGuestVideoAutoPause.class) {
            if (LCNPTrackedPiPControllers == nil) {
                LCNPTrackedPiPControllers =
                    [NSHashTable weakObjectsHashTable];
            }
            [LCNPTrackedPiPControllers addObject:result];
        }
    }
    return result;
}

// 只换目标类自己的实现并保存原 IMP 直调，不与超类交换。
static void LCNPInstallVideoHook(Class cls, SEL selector, IMP hook,
                                 IMP *original, const char *expected) {
    if (cls == Nil || hook == NULL || original == NULL) return;
    // 只换目标类自己直接实现的方法：继承来的方法改了等于改超类
    // （如 AVPlayer 的 init 实为 NSObject 的，绝不能碰）。
    unsigned int count = 0;
    Method *methods = class_copyMethodList(cls, &count);
    Method method = NULL;
    for (unsigned int i = 0; i < count; i++) {
        if (method_getName(methods[i]) == selector) {
            method = methods[i];
            break;
        }
    }
    if (methods != NULL) free(methods);
    if (method == NULL) return;
    // 系统版本改了 AVPlayer/PiP 方法签名就跳过该钩子，绝不硬钩。
    if (!LCNPTypeEncodingMatches(method_getTypeEncoding(method), expected)) {
        return;
    }
    if (method_getImplementation(method) == hook) return;
    *original = method_getImplementation(method);
    method_setImplementation(method, hook);
}

static BOOL LCNPVideoSignalComponentOK(NSString *component) {
    return [component isKindOfClass:[NSString class]] &&
        component.length > 0 && component.length < 200 &&
        [component rangeOfString:@"/"].location == NSNotFound &&
        ![component isEqualToString:@"."] &&
        ![component isEqualToString:@".."];
}

static NSString *LCNPGuestVideoContainer(void) {
    @try {
        const char *raw = getenv("HOME");
        NSString *home = raw != NULL
            ? [NSString stringWithUTF8String:raw] : nil;
        if ([home.stringByDeletingLastPathComponent.lastPathComponent
                isEqualToString:@"Application"]) {
            return home.lastPathComponent;
        }
        id guest = LCNPCallObjectClassMethod(@"NSUserDefaults",
                                             @"guestAppInfo");
        if ([guest isKindOfClass:[NSDictionary class]]) {
            id container = guest[@"LCDataUUID"] ?: guest[@"dataUUID"];
            if ([container isKindOfClass:[NSString class]]) {
                return container;
            }
        }
    } @catch (NSException *exception) {
    }
    return nil;
}

static void LCNPVideoSignalCallback(CFNotificationCenterRef center,
                                    void *observer,
                                    CFNotificationName name,
                                    const void *object,
                                    CFDictionaryRef userInfo) {
    NSString *signal = (__bridge NSString *)name;
    dispatch_async(dispatch_get_main_queue(), ^{
        if ([signal containsString:@".guest-video-background."]) {
            LCNPVideoHomePaused = YES;
            LCNPPausePlayingVideo();
            LCNPMPVScheduleRechecks();
        } else if ([signal containsString:@".guest-video-playing."]) {
            // 完全进入才停复查并恢复，顺序不能反。
            LCNPVideoHomePaused = NO;
            LCNPMPVStopRechecks();
            LCNPResumeAutoPausedVideo();
        }
    });
}

@implementation LCNPGuestVideoAutoPause

+ (void)pauseNow {
    LCNPVideoHomePaused = YES;
    LCNPPausePlayingVideo();
    LCNPMPVScheduleRechecks();
}

+ (void)cancelPauseAfterFailedClassicReturn {
    LCNPVideoHomePaused = NO;
    LCNPMPVStopRechecks();
    LCNPResumeAutoPausedVideo();
}

+ (void)startClassic:(BOOL)classic {
    if (LCNPVideoAutoPauseStarted) return;
    LCNPVideoAutoPauseStarted = YES;
    @try {
        LCNPInstallVideoHook(AVPlayer.class, @selector(play),
                             (IMP)LCNPPlayHook,
                             (IMP *)&LCNPOriginalPlay, "v@:");
        LCNPInstallVideoHook(AVPlayer.class, @selector(pause),
                             (IMP)LCNPPauseHook,
                             (IMP *)&LCNPOriginalPause, "v@:");
        LCNPInstallVideoHook(AVPlayer.class, @selector(setRate:),
                             (IMP)LCNPSetRateHook,
                             (IMP *)&LCNPOriginalSetRate, "v@:f");
        LCNPInstallVideoHook(AVPlayer.class,
                             @selector(playImmediatelyAtRate:),
                             (IMP)LCNPPlayImmediatelyHook,
                             (IMP *)&LCNPOriginalPlayImmediately, "v@:f");
        LCNPInstallVideoHook(AVPlayer.class,
                             @selector(initWithPlayerItem:),
                             (IMP)LCNPPlayerInitItemHook,
                             (IMP *)&LCNPOriginalPlayerInitItem, "@@:@");
        LCNPInstallVideoHook(AVPlayer.class, @selector(initWithURL:),
                             (IMP)LCNPPlayerInitURLHook,
                             (IMP *)&LCNPOriginalPlayerInitURL, "@@:@");
        Class pipClass = NSClassFromString(
            @"AVPictureInPictureController");
        LCNPInstallVideoHook(pipClass,
                             @selector(initWithPlayerLayer:),
                             (IMP)LCNPPiPInitLayerHook,
                             (IMP *)&LCNPOriginalPiPInitLayer, "@@:@");
        LCNPInstallVideoHook(pipClass,
                             @selector(initWithContentSource:),
                             (IMP)LCNPPiPInitSourceHook,
                             (IMP *)&LCNPOriginalPiPInitSource, "@@:@");
        // mpv 内核（LiLite 默认）同批接管；没装 mpv 的应用
        // dlsym/GOT 都找不到符号，整段自然空转。
        LCNPInstallMPVHooks();
    } @catch (NSException *exception) {
    }
    if (classic) {
        // 经典客体回首页/切后台时自身会 resign active，切回 active
        // 再恢复；画中画/AirPlay/手动暂停仍由暂停判定挡住。
        [[NSNotificationCenter defaultCenter]
            addObserverForName:UIApplicationWillResignActiveNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *note) {
            LCNPVideoHomePaused = YES;
            LCNPPausePlayingVideo();
            LCNPMPVScheduleRechecks();
        }];
        [[NSNotificationCenter defaultCenter]
            addObserverForName:UIApplicationDidBecomeActiveNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *note) {
            LCNPVideoHomePaused = NO;
            LCNPMPVStopRechecks();
            LCNPResumeAutoPausedVideo();
        }];
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            NSString *container = LCNPGuestVideoContainer();
            if (!LCNPVideoSignalComponentOK(container)) return;
            NSMutableSet<NSString *> *bundles = [NSMutableSet set];
            NSString *install =
                NSBundle.mainBundle.bundlePath.lastPathComponent;
            if (install.length > 0) {
                [bundles addObject:install];
                if ([install hasSuffix:@".app"]) {
                    [bundles addObject:
                        [install stringByDeletingPathExtension]];
                }
            }
            id identifier = LCNPCallObjectClassMethod(
                @"NSUserDefaults", @"lcGuestAppId");
            if ([identifier isKindOfClass:[NSString class]] &&
                [identifier length] > 0) {
                [bundles addObject:identifier];
            }
            if (NSBundle.mainBundle.bundleIdentifier.length > 0) {
                [bundles addObject:NSBundle.mainBundle.bundleIdentifier];
            }
            for (NSString *bundle in bundles) {
                if (!LCNPVideoSignalComponentOK(bundle)) continue;
                for (NSString *action in @[@"background", @"playing"]) {
                    NSString *name = [NSString stringWithFormat:
                        @"com.boshao1996.lc-iosnative.guest-video-%@.%@.%@",
                        action, bundle, container];
                    CFNotificationCenterAddObserver(
                        CFNotificationCenterGetDarwinNotifyCenter(),
                        NULL, LCNPVideoSignalCallback,
                        (__bridge CFStringRef)name, NULL,
                        CFNotificationSuspensionBehaviorDeliverImmediately);
                }
            }
        } @catch (NSException *exception) {
        }
    });
}

@end

#pragma mark - 客体管理器

@interface LCNPGuestManager () <UIScrollViewDelegate, UIGestureRecognizerDelegate>
@property (nonatomic, strong) NSMutableArray<LCNPGuestState *> *states;
@property (nonatomic, strong) UIWindow *switcherWindow;
@property (nonatomic, strong) UIViewController *switcherRootViewController;
@property (nonatomic, weak) UIScrollView *switcherScrollView;
@property (nonatomic, strong) NSArray<LCNPGuestState *> *switcherStates;
@property (nonatomic, assign) NSInteger switcherSelectedIndex;
@property (nonatomic, assign) BOOL switcherPresented;
@property (nonatomic, assign) CGFloat switcherCardStride;
@property (nonatomic, assign) NSInteger switcherCardStyle; // 0原生堆叠 1平铺展开
// 丝滑化状态：背景容器单独淡入淡出；上滑关卡的卡不被连续
// 插值覆盖；点卡放大/回桌面缩回期间防重复触发，代次号让
// 中途被外部 dismiss 的退出动画 completion 失效不误激活。
@property (nonatomic, weak) UIView *switcherBackdropView;
@property (nonatomic, weak) UIView *switcherPanningCard;
@property (nonatomic, weak) UIWindow *switcherExitingWindow;
@property (nonatomic, assign) BOOL switcherDismissing;
@property (nonatomic, assign) BOOL switcherHasEntered;
@property (nonatomic, assign) NSUInteger switcherDismissGeneration;
@property (nonatomic, assign) CGFloat switcherPanBaseScale;
@property (nonatomic, assign) CGFloat switcherPanBaseAlpha;
@property (nonatomic, assign) CGFloat switcherPanBaseTranslationY;
@property (nonatomic, assign) CGFloat switcherPanBaseTranslationX;
@property (nonatomic, assign) CGFloat switcherPanStartOffsetX;
@property (nonatomic, weak) LCNPGuestState *switcherInPlaceClosingState;
@property (nonatomic, strong) NSMutableSet<UIWindow *> *transitionWindows;
@property (nonatomic, strong) NSTimer *pollTimer;
@property (nonatomic, assign) BOOL monitoring;
@property (nonatomic, strong) UIWindow *classicOverlayWindow;
@property (nonatomic, assign) BOOL classicReturning;
/// 回首页已成功发出（等宿主接管）：超时不清 pending。
@property (nonatomic, assign) BOOL classicReturnIssued;
/// 客体发现短时缓存：轮询/竖列重建链内不反复全窗递归。
@property (nonatomic, strong) NSArray<UIViewController *> *discoveredGuestCache;
@property (nonatomic, assign) NSTimeInterval discoveredGuestCacheAt;
@property (nonatomic, assign) NSUInteger classicReturnToken;
@property (nonatomic, weak) LCNPGuestState *lastVisibleState;
@property (nonatomic, weak) LCNPGuestState *previousState;
@property (nonatomic, strong) LCNPAppModel *pendingOrientationApp;
@property (nonatomic, weak) LCNPGuestState *lastOrientationState;
@property (nonatomic, assign) NSTimeInterval lastOrientationCheckAt;
@property (nonatomic, assign) UIInterfaceOrientationMask lastOrientationMask;
@property (nonatomic, assign) BOOL lastOrientationMaximized;
- (void)dismissStateToDesktop:(LCNPGuestState *)state;
- (void)dismissStateToDesktop:(LCNPGuestState *)state
                   completion:(nullable void (^)(void))completion;
- (void)dismissStateToDesktop:(LCNPGuestState *)state
                     animated:(BOOL)animated
                   completion:(nullable void (^)(void))completion;
- (BOOL)isStateForegroundVisible:(LCNPGuestState *)state;
- (void)markStateForeground:(LCNPGuestState *)state;
- (LCNPGuestState *)stateForApp:(LCNPAppModel *)app;
- (BOOL)closeGuestState:(LCNPGuestState *)state
              iconFrame:(CGRect)iconFrame
             completion:(nullable void (^)(void))completion;
- (BOOL)closeGuestState:(LCNPGuestState *)state
              iconFrame:(CGRect)iconFrame
   notifyHiddenFallback:(BOOL)notifyHiddenFallback
             completion:(nullable void (^)(void))completion;
- (void)syncDesktopAfterGuestRemoval;
- (void)noteVisibleState:(LCNPGuestState *)state;
- (NSArray<UIViewController *> *)discoverGuestViewControllers;
- (void)installStateForViewController:(UIViewController *)viewController;
- (void)cleanupDeadStates;
- (void)updateIdentifiersForState:(LCNPGuestState *)state;
- (void)pollTick;
- (void)captureSnapshotForState:(LCNPGuestState *)state;
- (void)captureSnapshotForState:(LCNPGuestState *)state
                    renderImage:(BOOL)renderImage;
- (void)applyOrientationForState:(LCNPGuestState *)state;
- (void)installNativeChromeHooksIfNeeded;
- (void)suppressNativeMultitaskChrome;
- (void)setNativeDockCollapsed:(id)dockManager;
- (void)forceNativeDockCollapsed;
- (void)hideNativeChromeViewsForViewController:(UIViewController *)viewController;
- (void)forceMaximizeIfNeededForViewController:(UIViewController *)viewController;
- (void)stretchGuestViewToFullScreen:(UIViewController *)viewController;
- (void)startFastChromeSuppressionForViewController:(UIViewController *)viewController;
- (void)noteDecoratedViewControllerCreated:(UIViewController *)viewController;
- (void)hideNativeDockHostingViews;
- (void)noteNativeGuestDismissalForViewController:(UIViewController *)viewController
                                         minimize:(BOOL)minimize;
- (BOOL)callPluginGuestDismissalSelector:(NSString *)selectorName
                      onViewController:(UIViewController *)viewController;
- (void)activateStateDirectly:(LCNPGuestState *)state;
- (void)dismissAppSwitcherImmediately;
- (BOOL)isGuestViewVisible:(UIView *)view;
- (LCNPAppModel *)appForSwitcherState:(LCNPGuestState *)state;
- (BOOL)isHostPiPActive;
- (BOOL)signalVideoAction:(NSString *)action
                 forState:(LCNPGuestState *)state;
- (void)pauseVideoForState:(LCNPGuestState *)state;
- (BOOL)isStateFullyEnteredForVideoResume:(LCNPGuestState *)state;
- (void)resumeVideoForState:(LCNPGuestState *)state;
- (BOOL)state:(LCNPGuestState *)state
    hasStrongConflictWithApp:(LCNPAppModel *)app;
- (BOOL)state:(LCNPGuestState *)state
    looselyMatchesApp:(LCNPAppModel *)app;
- (BOOL)state:(LCNPGuestState *)state matchesApp:(LCNPAppModel *)app;
- (void)handleHostDidEnterBackground;
- (void)handleHostDidBecomeActive;
@end


#pragma mark 原生多任务装饰抑制（灰坞/标题栏由悬浮竖列替代）

// 官方 DecoratedAppSceneViewController.updateVerticalConstraints:
// hideWindowBar = MultitaskDockManager.isCollapsed && isMaximized，
// 成立时标题栏高度归 0 并重算客体安全区。只靠轮询置 isCollapsed 太晚：
// 客体创建时 setupDecoratedView 已按未折叠算出 44 高标题栏，且官方
// updateVerticalConstraints 带 0.3 秒动画，进应用原生窗口栏要露约一秒
// 才消失。改首帧拦截：钩 Decorated 创建（init 返回前同步藏，还没回
// runloop 渲染）与 updateVerticalConstraints（原方法前先置折叠、预藏
// 标题栏/缩放手柄，原方法无动画执行，约束首帧即归 0）。不直接拆视图、
// 不影响 closeWindow/minimizeWindow 保活。灰坞是 MultitaskDockManager
// 的独立 SwiftUI hosting view，showDock 钩子直接不展示（apps 列表照常
// 维护，切换/保活不受影响），轮询只兜底藏已挂上的 hosting view，
// 防旧版类名/钩子没装上时露出。
@interface UIViewController (LCNPGuestChromeHooks)
- (void)lcnp_minimizeWindow;
- (void)lcnp_closeWindow;
- (void)lcnp_appSceneVCAppDidExit:(id)viewController;
- (void)lcnp_updateVerticalConstraints;
- (id)lcnp_initWindowName:(id)windowName
                bundleId:(id)bundleId
                dataUUID:(id)dataUUID
                  rootVC:(id)rootVC;
@end

@implementation UIViewController (LCNPGuestChromeHooks)
- (void)lcnp_minimizeWindow {
    [[LCNPGuestManager sharedManager]
        noteNativeGuestDismissalForViewController:self minimize:YES];
    if (LCNPNativeMinimizeIMP != NULL) {
        LCNPNativeMinimizeIMP(self, NSSelectorFromString(@"minimizeWindow"));
    }
}
- (void)lcnp_closeWindow {
    [[LCNPGuestManager sharedManager]
        noteNativeGuestDismissalForViewController:self minimize:NO];
    if (LCNPNativeCloseIMP != NULL) {
        LCNPNativeCloseIMP(self, NSSelectorFromString(@"closeWindow"));
    }
}
- (void)lcnp_appSceneVCAppDidExit:(id)viewController {
    [[LCNPGuestManager sharedManager]
        noteNativeGuestDismissalForViewController:self minimize:NO];
    if (LCNPNativeExitIMP != NULL) {
        LCNPNativeExitIMP(self,
                          NSSelectorFromString(@"appSceneVCAppDidExit:"),
                          viewController);
    }
}
- (void)lcnp_updateVerticalConstraints {
    LCNPGuestManager *manager = [LCNPGuestManager sharedManager];
    // self 已存在且 view 已挂上 superview，说明官方 init 已访问过
    // MultitaskDockManager.shared.windowHostingView（init 第二句，
    // setupDecoratedView 在其后），shared 必已创建，此时取它不触发
    // 强解包 init。view 无 superview 时不碰 shared，只藏视图本身。
    if (self.isViewLoaded && self.view.superview != nil) {
        [manager forceNativeDockCollapsed];
        // 未最大化先同步补最大化再算约束：不然首帧是原生
        // 多任务小窗+标题栏，轮询补最大化时才铺满。
        [manager forceMaximizeIfNeededForViewController:self];
    }
    [manager hideNativeChromeViewsForViewController:self];
    if (LCNPNativeUpdateConstraintsIMP != NULL) {
        // 官方原方法把标题栏 alpha/高度放进 0.3 秒动画，首帧会露着
        // 淡出；无动画执行让约束与安全区当帧归位。
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        [UIView performWithoutAnimation:^{
            LCNPNativeUpdateConstraintsIMP(
                self, NSSelectorFromString(@"updateVerticalConstraints"));
        }];
        [CATransaction commit];
    }
    [manager hideNativeChromeViewsForViewController:self];
}
- (id)lcnp_initWindowName:(id)windowName
                bundleId:(id)bundleId
                dataUUID:(id)dataUUID
                  rootVC:(id)rootVC {
    id result = self;
    // 官方新版 init 内先把客体挂到 SwiftUI hosting（LCTabView）下，
    // 再按传入 rootVC addChild。桌面窗口是 key window 时宿主传进来
    // 的 rootVC 是插件桌面 VC，二次挂载触发 UIKit parent 冲突崩溃
    // （child should have parent hosting but requested desktop）。
    // rootVC 是插件自己的 VC 时换回原生主窗口 root，让客体只挂一处；
    // 桌面靠既有客体可见轮询隐藏，不依赖客体挂在桌面下。
    id effectiveRootVC = rootVC;
    @try {
        if ([rootVC isKindOfClass:[UIViewController class]] &&
            [NSStringFromClass([rootVC class]) hasPrefix:@"LCNP"]) {
            UIViewController *nativeRoot = nil;
            UIWindow *nativeWindow = nil;
            for (UIWindow *window in [LCNPEnv allWindows]) {
                UIViewController *candidate = window.rootViewController;
                if (candidate == nil || window.hidden ||
                    window.windowLevel != UIWindowLevelNormal ||
                    [NSStringFromClass([candidate class])
                        hasPrefix:@"LCNP"]) {
                    continue;
                }
                nativeRoot = candidate;
                nativeWindow = window;
                if ([NSStringFromClass([candidate class])
                        containsString:@"UIHostingController"]) {
                    break;
                }
            }
            if (nativeRoot != nil) {
                effectiveRootVC = nativeRoot;
                // 只换 rootVC 还不够：桌面窗层级在原生窗之上且是
                // key，客体挂原生层会被桌面盖住、场景不进前台，
                // 进程随即被终止（App 已被终止）。init 前先把 key
                // 还给原生窗，客体场景按前台创建。
                [nativeWindow makeKeyWindow];
            }
        }
    } @catch (NSException *exception) {
        effectiveRootVC = rootVC;
    }
    if (LCNPNativeDecoratedInitIMP != NULL) {
        result = LCNPNativeDecoratedInitIMP(
            self,
            NSSelectorFromString(@"initWindowName:bundleId:dataUUID:rootVC:"),
            windowName, bundleId, dataUUID, effectiveRootVC);
    }
    // 还在 init 调用栈内、未回 runloop 渲染：同步置折叠并藏标题栏/
    // 缩放手柄、重算约束，首帧就不露原生窗口栏。addRunningApp 异步
    // 触发的 showDock 随后被钩子拦下，灰坞同样不露。
    if ([result isKindOfClass:[UIViewController class]]) {
        [[LCNPGuestManager sharedManager]
            noteDecoratedViewControllerCreated:(UIViewController *)result];
        // 客体已创建立刻轮询交接：等展开动画走完藏桌面，不等
        // 2 秒轮询，免桌面长时间盖着客体场景。
        dispatch_async(dispatch_get_main_queue(), ^{
            [[LCNPGuestManager sharedManager] pollNow];
        });
    }
    return result;
}
@end

@interface NSObject (LCNPNativeDockHooks)
- (void)lcnp_showDock;
@end

@implementation NSObject (LCNPNativeDockHooks)
- (void)lcnp_showDock {
    // 不调用原 showDock：灰坞不出现、不抢边缘手势。self 就是坞管理器
    // 实例，直接置折叠不经 shared；再重申抑制状态兜底。
    [[LCNPGuestManager sharedManager] setNativeDockCollapsed:self];
    [[LCNPGuestManager sharedManager] hideNativeDockHostingViews];
    [[LCNPGuestManager sharedManager] suppressNativeMultitaskChrome];
}
@end

@implementation LCNPGuestManager

+ (instancetype)sharedManager {
    static LCNPGuestManager *manager = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        manager = [[LCNPGuestManager alloc] init];
        manager.states = [NSMutableArray array];
        manager.transitionWindows = [NSMutableSet set];
    });
    return manager;
}

+ (void)startGuestVideoAutoPauseClassic:(BOOL)classic {
    [LCNPGuestVideoAutoPause startClassic:classic];
}

#pragma mark 后台保活（无声音频）

// 此前插件只有 minimize 收起的“保活恢复”，没有后台保活：LC 切到
// 微信等后台几分钟，系统就把宿主/客体进程回收，回来只剩
// “App 已被终止”。LC 与 LiveProcess 的 Info.plist 都声明了 audio
// 后台模式，进后台循环播近乎无声的音频即可防回收，回前台停播。
// 宿主与每个客体进程各播各的（进程分开，宿主播保不住客体）。
//
// 第一版真机仍被终止，弱点有四：
// 1. 只在 DidEnterBackground 才开播，此时进程已在被挂起的路上，
//    客体自己收尾（暂停视频、deactivate 音频会话）还可能排在
//    我们后面，把刚开的保活一起掐掉，之后没人补救；
// 2. 信号太弱：采样 ±1 再乘音量 0.01，等于数字静音，系统可
//    判定无有效音频照样挂起；
// 3. setCategory/setActive/play 的失败全被忽略，失败了也不重试；
// 4. 宿主还要求已有客体状态才播，状态没登记上时宿主裸奔。
// 加强：WillResignActive 就提前开播（还在前台、权限最足），
// 进后台后借后台任务断言在 0.5/2/5/12 秒反复复查补播，盖过
// 客体自己的收尾；信号改 44.1kHz 低幅正弦（仍听不见，但不是
// 数字静音）；每步查返回值，失败换无 Mix 选项再试；中断开始、
// 路由变化、媒体服务重置都触发补播；看门狗 10 秒复查会话与
// 播放状态。MixWithOthers 不打断正在放的音乐，停播恢复进后台
// 前的音频类别，原本有音频在放时不 deactivate 会话，免得把
// 客体自己的播放一起掐了。
//
// 设置与判定口径换三合一同款（原单开关已去掉）：功能开关默认开、
// 保活时长选项（无限默认/15/30 分钟/1/2/4 小时，到时停播）、最小化
// 省电保护默认开（只在 LC 本体判定：没有运行任务就不保活/任务
// 关完停播；客体进程里由该应用自己播，关掉该应用即随进程停，
// 不按任务数停）。开关/省电保护切换立刻同步。
static AVAudioPlayer *LCNPKeepAlivePlayer = nil;
static NSTimer *LCNPKeepAliveTimer = nil;
static NSString *LCNPKeepAliveSavedCategory = nil;
static AVAudioSessionCategoryOptions LCNPKeepAliveSavedOptions = 0;
static BOOL LCNPKeepAliveOtherAudioWasPlaying = NO;
static BOOL LCNPKeepAliveInstalled = NO;
static NSDate *LCNPKeepAliveStartedAt = nil;
static BOOL LCNPKeepAliveExpired = NO;
// UIBackgroundTaskInvalid 是 extern 常量、非编译期常量，不能用作
// 静态变量初始值（CI 红叉：initializer element is not a compile-time
// constant），首次使用时再运行时赋值。
static UIBackgroundTaskIdentifier LCNPKeepAliveBGTask;
static BOOL LCNPKeepAliveBGTaskInitialized = NO;
static void LCNPKeepAliveEnsureBGTaskInitialized(void) {
    if (!LCNPKeepAliveBGTaskInitialized) {
        LCNPKeepAliveBGTask = UIBackgroundTaskInvalid;
        LCNPKeepAliveBGTaskInitialized = YES;
    }
}
static NSInteger LCNPKeepAliveRetryGeneration = 0;

static NSData *LCNPKeepAliveSilentWAV(void) {
    // 44.1kHz 单声道 2 秒、100Hz 低幅正弦：采样幅值 600
    // （约 -35dB）再乘播放音量 0.02，耳朵听不见，但信号
    // 明确非零，不会被当数字静音。整数周期拼接无咔哒声。
    const int rate = 44100, seconds = 2, bytes = rate * seconds * 2;
    NSMutableData *data = [NSMutableData dataWithLength:44 + bytes];
    unsigned char *b = data.mutableBytes;
    memcpy(b, "RIFF", 4);
    uint32_t riff = 36 + bytes; memcpy(b + 4, &riff, 4);
    memcpy(b + 8, "WAVEfmt ", 8);
    uint32_t fmt = 16; memcpy(b + 16, &fmt, 4);
    uint16_t audioFmt = 1, channels = 1, bits = 16;
    memcpy(b + 20, &audioFmt, 2); memcpy(b + 22, &channels, 2);
    uint32_t r = rate, byteRate = rate * 2;
    memcpy(b + 24, &r, 4); memcpy(b + 28, &byteRate, 4);
    uint16_t blockAlign = 2; memcpy(b + 32, &blockAlign, 2);
    memcpy(b + 34, &bits, 2);
    memcpy(b + 36, "data", 4);
    uint32_t dataSize = bytes; memcpy(b + 40, &dataSize, 4);
    int16_t *samples = (int16_t *)(b + 44);
    for (int i = 0; i < rate * seconds; i++) {
        samples[i] = (int16_t)(600.0 *
            sin(2.0 * M_PI * 100.0 * i / rate));
    }
    return data;
}

// 三合一最小化省电保护：只在 LC 本体判定，本体里没有运行任务
// 就不保活；客体进程里它自己就是那个任务，不按任务数停。
static BOOL LCNPKeepAlivePowerSaveShouldStop(void) {
    return [LCNPSettings backgroundKeepAlivePowerSaveEnabled] &&
        [LCNPEnv isHostProcess] &&
        [LCNPGuestManager sharedManager].states.count == 0;
}

static BOOL LCNPKeepAliveShouldRun(void) {
    if (![LCNPSettings backgroundKeepAliveEnabled]) return NO;
    if (LCNPKeepAliveExpired) return NO;
    if (LCNPKeepAlivePowerSaveShouldStop()) return NO;
    // Active 时不播（回前台停播）；Inactive（切后台途中、
    // 来电横幅等）就提前开播，别等挂起临界点。
    return UIApplication.sharedApplication.applicationState !=
        UIApplicationStateActive;
}

static void LCNPKeepAliveEndBGTask(void) {
    LCNPKeepAliveEnsureBGTaskInitialized();
    if (LCNPKeepAliveBGTask != UIBackgroundTaskInvalid) {
        [UIApplication.sharedApplication
            endBackgroundTask:LCNPKeepAliveBGTask];
        LCNPKeepAliveBGTask = UIBackgroundTaskInvalid;
    }
}

static void LCNPKeepAliveStop(void) {
    LCNPKeepAliveRetryGeneration += 1;
    [LCNPKeepAliveTimer invalidate];
    LCNPKeepAliveTimer = nil;
    LCNPKeepAliveStartedAt = nil;
    LCNPKeepAliveEndBGTask();
    // 播放器已没（媒体服务重置等）也不能早退：保存的类别/
    // otherAudio 判定必须清掉，下次开播重新保存，不恢复旧值。
    BOOL hadPlayer = LCNPKeepAlivePlayer != nil;
    BOOL hadSavedCategory = LCNPKeepAliveSavedCategory.length > 0;
    if (LCNPKeepAlivePlayer.isPlaying) [LCNPKeepAlivePlayer stop];
    LCNPKeepAlivePlayer = nil;
    AVAudioSession *session = [AVAudioSession sharedInstance];
    BOOL savedWasPlayback = [LCNPKeepAliveSavedCategory
        isEqualToString:AVAudioSessionCategoryPlayback];
    if (hadSavedCategory) {
        [session setCategory:LCNPKeepAliveSavedCategory
                 withOptions:LCNPKeepAliveSavedOptions error:nil];
    }
    LCNPKeepAliveSavedCategory = nil;
    LCNPKeepAliveSavedOptions = 0;
    // 进后台前类别已是 Playback 的（客体自己在放音乐/视频），
    // 不 deactivate，免得回前台把客体自己的播放一起掐了。
    // 从没开播过（无播放器无保存类别）也不 deactivate 误伤。
    if ((hadPlayer || hadSavedCategory) &&
        !LCNPKeepAliveOtherAudioWasPlaying &&
        !savedWasPlayback) {
        [session setActive:NO
               withOptions:
                   AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation
                     error:nil];
    }
    LCNPKeepAliveOtherAudioWasPlaying = NO;
}

static BOOL LCNPKeepAliveActivateSession(void) {
    AVAudioSession *session = [AVAudioSession sharedInstance];
    NSError *error = nil;
    BOOL ok = [session
        setCategory:AVAudioSessionCategoryPlayback
        withOptions:AVAudioSessionCategoryOptionMixWithOthers
              error:&error];
    if (ok) ok = [session setActive:YES error:&error];
    if (!ok) {
        // Mix 被拒（客体占着独占会话等）：退一步不带 Mix 再试，
        // 保活优先于不打断——真失败时进程会被系统回收。
        error = nil;
        ok = [session setCategory:AVAudioSessionCategoryPlayback
                            error:&error];
        if (ok) ok = [session setActive:YES error:&error];
    }
    return ok;
}

static void LCNPKeepAliveStart(void) {
    @try {
        if (!LCNPKeepAliveShouldRun()) return;
        AVAudioSession *session = [AVAudioSession sharedInstance];
        if (LCNPKeepAlivePlayer.isPlaying) {
            // 播放器还在播，但客体可能已把会话类别改走/
            // deactivate 掉（isPlaying 未必立刻变假）：类别
            // 不是 Playback 就重新激活，防假活。
            if (![session.category
                    isEqualToString:AVAudioSessionCategoryPlayback]) {
                LCNPKeepAliveActivateSession();
            }
            return;
        }
        if (LCNPKeepAliveSavedCategory == nil) {
            LCNPKeepAliveSavedCategory = session.category;
            LCNPKeepAliveSavedOptions = session.categoryOptions;
            LCNPKeepAliveOtherAudioWasPlaying =
                session.isOtherAudioPlaying;
        }
        if (!LCNPKeepAliveActivateSession()) return;
        if (LCNPKeepAlivePlayer == nil) {
            NSError *error = nil;
            LCNPKeepAlivePlayer = [[AVAudioPlayer alloc]
                initWithData:LCNPKeepAliveSilentWAV() error:&error];
            if (LCNPKeepAlivePlayer == nil) return;
            LCNPKeepAlivePlayer.numberOfLoops = -1;
            LCNPKeepAlivePlayer.volume = 0.02;
            [LCNPKeepAlivePlayer prepareToPlay];
        }
        if (![LCNPKeepAlivePlayer play]) {
            // 播放器已坏（媒体服务重置等）：扔掉，下轮重建。
            LCNPKeepAlivePlayer = nil;
            return;
        }
        if (LCNPKeepAliveStartedAt == nil) {
            LCNPKeepAliveStartedAt = [NSDate date];
        }
        [LCNPKeepAliveTimer invalidate];
        LCNPKeepAliveTimer = [NSTimer
            timerWithTimeInterval:10.0 repeats:YES
                            block:^(NSTimer *timer) {
            // 三合一同款看门狗：保活时长到时自动停播（0=无限）；
            // 省电保护下任务关完、开关被关、已回前台也停播；
            // 播放被系统打断停了或会话被客体改走：原地续播。
            CGFloat minutes =
                [LCNPSettings backgroundKeepAliveMinutes];
            if (minutes > 0 && LCNPKeepAliveStartedAt != nil &&
                [[NSDate date]
                    timeIntervalSinceDate:LCNPKeepAliveStartedAt] >=
                    minutes * 60) {
                LCNPKeepAliveExpired = YES;
                LCNPKeepAliveStop();
            } else if (!LCNPKeepAliveShouldRun()) {
                LCNPKeepAliveStop();
            } else {
                LCNPKeepAliveStart();
            }
        }];
        [[NSRunLoop mainRunLoop] addTimer:LCNPKeepAliveTimer
                                  forMode:NSRunLoopCommonModes];
    } @catch (NSException *exception) {
        // 保活失败绝不带崩宿主/客体。
    }
}

// 进后台后客体自己的收尾可能晚于我们开播并掐掉会话：借后台
// 任务断言争取执行窗口，在几个时间点复查补播。回前台/停播
// 时代次递增，旧复查自动作废。
static void LCNPKeepAliveScheduleRetries(void) {
    if (!LCNPKeepAliveShouldRun()) return;
    LCNPKeepAliveEnsureBGTaskInitialized();
    if (LCNPKeepAliveBGTask == UIBackgroundTaskInvalid) {
        LCNPKeepAliveBGTask = [UIApplication.sharedApplication
            beginBackgroundTaskWithName:@"LCNPKeepAlive"
                      expirationHandler:^{
            LCNPKeepAliveEndBGTask();
        }];
    }
    NSInteger generation = ++LCNPKeepAliveRetryGeneration;
    for (NSNumber *delay in @[@0.5, @2.0, @5.0, @12.0]) {
        dispatch_after(
            dispatch_time(DISPATCH_TIME_NOW,
                          (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
            dispatch_get_main_queue(), ^{
            if (generation != LCNPKeepAliveRetryGeneration) return;
            if (!LCNPKeepAliveShouldRun()) return;
            LCNPKeepAliveStart();
            if (delay.doubleValue >= 12.0) {
                // 复查完释放断言，之后靠音频本身保活。
                LCNPKeepAliveEndBGTask();
            }
        });
    }
}

+ (void)startBackgroundKeepAlive {
    if (LCNPKeepAliveInstalled) return;
    LCNPKeepAliveInstalled = YES;
    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    // 失去活跃就提前开播：此时还在前台，音频会话最容易激活，
    // 也赶在客体收尾之前把播放立起来。
    [center addObserverForName:UIApplicationWillResignActiveNotification
                        object:nil queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *note) {
        LCNPKeepAliveStart();
        LCNPKeepAliveScheduleRetries();
    }];
    [center addObserverForName:UIApplicationDidEnterBackgroundNotification
                        object:nil queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *note) {
        LCNPKeepAliveStart();
        LCNPKeepAliveScheduleRetries();
    }];
    [center addObserverForName:UIApplicationDidBecomeActiveNotification
                        object:nil queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *note) {
        LCNPKeepAliveStop(); // 回前台停播，不打断音乐
        LCNPKeepAliveExpired = NO; // 下次进后台重新计时
    }];
    [center addObserverForName:AVAudioSessionInterruptionNotification
                        object:nil queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *note) {
        // 中断开始（来电/其他应用抢音频）播放会被暂停；结束
        // 时系统未必自动恢复，两头都补播一次。
        LCNPKeepAliveStart();
        LCNPKeepAliveScheduleRetries();
    }];
    [center addObserverForName:AVAudioSessionRouteChangeNotification
                        object:nil queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *note) {
        // 耳机拔出等路由变化会暂停播放：补播。
        LCNPKeepAliveStart();
    }];
    [center addObserverForName:
                AVAudioSessionMediaServicesWereResetNotification
                        object:nil queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *note) {
        // 媒体服务重置后旧播放器必坏：扔掉重建。
        LCNPKeepAlivePlayer = nil;
        LCNPKeepAliveStart();
        LCNPKeepAliveScheduleRetries();
    }];
    // 装载时已在后台（客体后台拉起等）：直接开播。
    LCNPKeepAliveStart();
    LCNPKeepAliveScheduleRetries();
}

+ (void)syncBackgroundKeepAlive {
    LCNPKeepAliveExpired = NO;
    if (LCNPKeepAliveShouldRun()) {
        LCNPKeepAliveStart();
        LCNPKeepAliveScheduleRetries();
    } else {
        LCNPKeepAliveStop();
    }
}

#pragma mark 视频自动暂停/恢复（宿主信号）

// LC 自己的画中画在播时不发暂停信号（客体侧另有画中画判定兜底）。
- (BOOL)isHostPiPActive {
    @try {
        id manager = LCNPCallObjectClassMethod(@"PiPManager", @"shared");
        SEL active = NSSelectorFromString(@"isPiP");
        Method method = manager != nil
            ? class_getInstanceMethod([manager class], active) : NULL;
        if (method != NULL &&
            LCNPTypeEncodingMatches(method_getTypeEncoding(method),
                                    "B@:|c@:")) {
            return ((BOOL (*)(id, SEL))objc_msgSend)(manager, active);
        }
    } @catch (NSException *exception) {
    }
    return NO;
}

// 返回 YES 表示信号真发出了（容器+至少一个 bundle 名合法）。
// 标识只用客体自己的，或强标识确证的应用模型的局部值，绝不把
// 标题兜底配出的 folderName/dataUUID 写回客体身份。
- (BOOL)signalVideoAction:(NSString *)action
                 forState:(LCNPGuestState *)state {
    if (state == nil) return NO;
    @try {
        [self updateIdentifiersForState:state];
        NSString *container = state.dataUUID;
        NSString *folderName = state.folderName;
        if (container.length == 0 || folderName.length == 0) {
            LCNPAppModel *app = [self appForSwitcherState:state];
            BOOL strongApp = app != nil &&
                state.bundleId.length > 0 &&
                [state.bundleId isEqualToString:app.bundleId];
            if (strongApp) {
                // 兜底容器认选中容器，不认默认容器：选了非默认
                // 容器时客体侧按实际 HOME 容器注册信号名，
                // 用默认 UUID 拼名暂停/恢复永远对不上。
                if (container.length == 0) {
                    container = [LCNPEnv
                        selectedContainerFolderNameForApp:app];
                }
                if (folderName.length == 0) folderName = app.folderName;
            }
        }
        if (!LCNPVideoSignalComponentOK(container)) return NO;
        NSMutableSet<NSString *> *bundles = [NSMutableSet set];
        if (folderName.length > 0) {
            [bundles addObject:folderName];
            if ([folderName hasSuffix:@".app"]) {
                [bundles addObject:
                    [folderName stringByDeletingPathExtension]];
            }
        }
        if (state.bundleId.length > 0) {
            [bundles addObject:state.bundleId];
        }
        BOOL posted = NO;
        for (NSString *bundle in bundles) {
            if (!LCNPVideoSignalComponentOK(bundle)) continue;
            NSString *name = [NSString stringWithFormat:
                @"com.boshao1996.lc-iosnative.guest-video-%@.%@.%@",
                action, bundle, container];
            CFNotificationCenterPostNotification(
                CFNotificationCenterGetDarwinNotifyCenter(),
                (__bridge CFStringRef)name, NULL, NULL, YES);
            posted = YES;
        }
        return posted;
    } @catch (NSException *exception) {
        return NO;
    }
}

- (void)pauseVideoForState:(LCNPGuestState *)state {
    if (state == nil || [self isHostPiPActive]) return;
    // 暂停后必须重新完全进入应用页面才许续播，轮询据此判边沿。
    state.videoWasVisible = NO;
    state.lastVideoResumeAttemptAt = 0;
    [self signalVideoAction:@"background" forState:state];
}

// 完全进入应用页面才算数：客体几何可见还不够，桌面/任务卡盖着、
// 进出动画没走完时都不许续播（回桌面、切任务卡续播就是这么来的：
// 客体在覆盖层底下仍几何可见，轮询/回前台误发了 playing）。
- (BOOL)isStateFullyEnteredForVideoResume:(LCNPGuestState *)state {
    return state != nil && !state.transitioning &&
        !self.switcherPresented &&
        ![[LCNPDesktopManager sharedManager] isDesktopVisible] &&
        [self isStateForegroundVisible:state];
}

- (void)resumeVideoForState:(LCNPGuestState *)state {
    if (![self isStateFullyEnteredForVideoResume:state]) {
        // 被桌面/任务卡盖着或动画中拒绝：保持未恢复，覆盖层
        // 收起后的下一轮轮询再发，边沿不被消费掉。
        if (state != nil) state.videoWasVisible = NO;
        return;
    }
    // 信号真发出才记已恢复；容器标识不合法发不出时保持 NO，
    // 轮询隔几秒重试，不再永久漏恢复。
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (state.lastVideoResumeAttemptAt > 0 &&
        now - state.lastVideoResumeAttemptAt < 4.0) {
        state.videoWasVisible = NO;
        return;
    }
    state.lastVideoResumeAttemptAt = now;
    state.videoWasVisible =
        [self signalVideoAction:@"playing" forState:state];
    if (state.videoWasVisible) {
        state.lastVideoResumeAttemptAt = 0;
    }
}

- (void)handleHostDidEnterBackground {
    // 后台停 2 秒轮询：保活音频让进程不睡时轮询会整夜唤醒
    // 做客体发现/装饰抑制（后台没界面可藏），纯耗电发热。
    // 回前台 handleHostDidBecomeActive 重启并立即补一轮。
    [self.pollTimer invalidate];
    self.pollTimer = nil;
    // LC 切后台：全部运行客体暂停视频（画中画/AirPlay/纯音乐
    // 由客体侧判定挡住）。切回只恢复仍在前台的那个，保活在
    // 桌面底下的不恢复。
    if ([self isHostPiPActive]) return;
    for (LCNPGuestState *state in [self.states copy]) {
        [self pauseVideoForState:state];
    }
}

- (void)handleHostDidBecomeActive {
    if (self.monitoring && self.pollTimer == nil) {
        [self pollTick];
        self.pollTimer = [NSTimer scheduledTimerWithTimeInterval:2.0
                                                          target:self
                                                        selector:@selector(pollTick)
                                                        userInfo:nil
                                                         repeats:YES];
        [[NSRunLoop mainRunLoop] addTimer:self.pollTimer
                                  forMode:NSRunLoopCommonModes];
    }
    // 只恢复已完全进入应用页面的客体；桌面/任务卡盖着的不恢复，
    // 保活在桌面底下的更不恢复（resumeVideoForState 内统一把关）。
    for (LCNPGuestState *state in [self.states copy]) {
        [self resumeVideoForState:state];
    }
}

#pragma mark 多任务客体发现与轮询

- (Class)decoratedViewControllerClass {
    Class cls = NSClassFromString(@"DecoratedAppSceneViewController");
    if (cls == Nil) {
        // 新版 LC 类在 LiveContainerSwiftUI 模块下，裸名取不到时
        // 钩子全装不上，打开应用第一时间先露原生多任务窗口，
        // 等轮询兜底才藏。带模块前缀再取一次。
        cls = NSClassFromString(
            @"LiveContainerSwiftUI.DecoratedAppSceneViewController");
    }
    if (cls == Nil) {
        // 模块名随 LC 版本变时裸名/已知前缀都取不到，钩子全装不上，
        // 原生坞蓝箭头露满轮询间隔。扫类表按后缀兜底。
        int count = objc_getClassList(NULL, 0);
        if (count > 0) {
            Class *classes = (Class *)malloc(sizeof(Class) * count);
            count = objc_getClassList(classes, count);
            for (int i = 0; i < count; i++) {
                NSString *name = NSStringFromClass(classes[i]);
                if ([name hasSuffix:@".DecoratedAppSceneViewController"] ||
                    [name isEqualToString:@"DecoratedAppSceneViewController"]) {
                    cls = classes[i];
                    break;
                }
            }
            free(classes);
        }
    }
    return cls;
}

static Class LCNPClassWithSuffix(NSString *suffix) {
    Class cls = NSClassFromString(suffix);
    if (cls != Nil) return cls;
    cls = NSClassFromString(
        [@"LiveContainerSwiftUI." stringByAppendingString:suffix]);
    if (cls != Nil) return cls;
    int count = objc_getClassList(NULL, 0);
    if (count <= 0) return Nil;
    Class *classes = (Class *)malloc(sizeof(Class) * count);
    count = objc_getClassList(classes, count);
    NSString *dotted = [@"." stringByAppendingString:suffix];
    for (int i = 0; i < count; i++) {
        if ([NSStringFromClass(classes[i]) hasSuffix:dotted]) {
            cls = classes[i];
            break;
        }
    }
    free(classes);
    return cls;
}

// 只钩目标类自己直接实现的方法：继承来的方法绝不碰（改它等于改超类）。
static Method LCNPDirectInstanceMethod(Class cls, SEL selector) {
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

static BOOL LCNPInstallNativeHook(Class cls, SEL selector, Method hookedMethod,
                                  IMP *originalIMPOut) {
    if (cls == Nil || selector == NULL || hookedMethod == NULL) return NO;
    IMP hookIMP = method_getImplementation(hookedMethod);
    Method method = LCNPDirectInstanceMethod(cls, selector);
    if (method == NULL) return NO;
    // LC 版本改了私有方法签名就跳过钩子走轮询兜底，绝不按旧签名硬钩。
    if (!LCNPMethodSignaturesMatch(method, hookedMethod)) return NO;
    IMP current = method_getImplementation(method);
    if (current == hookIMP) return YES; // 已装，绝不重复装/存钩子当原始
    if (originalIMPOut != NULL) {
        if (*originalIMPOut == NULL) {
            *originalIMPOut = current;
        } else if (*originalIMPOut == hookIMP) {
            return NO;
        }
    }
    method_setImplementation(method, hookIMP);
    return YES;
}

- (void)setNativeDockCollapsed:(id)dockManager {
    if (dockManager == nil) return;
    // isCollapsed 是 @objc 属性才设；isDockHidden 非 @objc，
    // KVC 必抛未知键，绝不碰。
    SEL setCollapsed = NSSelectorFromString(@"setIsCollapsed:");
    Method method = class_getInstanceMethod([dockManager class],
                                            setCollapsed);
    if (method == NULL ||
        !LCNPTypeEncodingMatches(method_getTypeEncoding(method),
                                 "v@:B|v@:c")) {
        return;
    }
    @try {
        void (*setter)(id, SEL, BOOL) =
            (void (*)(id, SEL, BOOL))objc_msgSend;
        setter(dockManager, setCollapsed, YES);
        // 折叠态仍露蓝箭头按钮；官方 hideDockToSide 把坞
        // 滑到边外，配合摘 hosting view 双保险。
        LCNPCallVoidInstanceMethod(dockManager, @"hideDockToSide");
    } @catch (NSException *exception) {
    }
}

- (void)forceNativeDockCollapsed {
    // 只在 Decorated 客体已创建后调用（创建/updateVerticalConstraints
    // 钩子、已有客体状态的轮询）：官方 init 已先访问 shared 并把客体
    // view 挂到 windowHostingView，shared 必已存在，取它不触发 init。
    // 没客体时绝不调用——抢先碰 shared 会踩官方 init 的强解包崩溃。
    @try {
        Class dockClass = LCNPClassWithSuffix(@"MultitaskDockManager");
        id dockManager = dockClass != Nil
            ? LCNPCallObjectClassMethod(
                  NSStringFromClass(dockClass), @"shared")
            : nil;
        [self setNativeDockCollapsed:dockManager];
    } @catch (NSException *exception) {
    }
}

- (void)hideNativeChromeViewsForViewController:(UIViewController *)viewController {
    @try {
        if (viewController == nil || !viewController.isViewLoaded) return;
        // 不看 isMaximized：客体创建首帧常还没最大化，此前直接
        // 返回，标题栏/缩放手柄先露出来（打开应用第一时间先
        // 加载原生多任务窗口），等最大化+轮询才消失。首帧就藏，
        // 最大化由 forceMaximizeIfNeeded 同步补上。
        id navigationBarObject =
            LCNPValueForKeySafe(viewController, @"navigationBar");
        if ([navigationBarObject isKindOfClass:[UIView class]]) {
            UIView *navigationBar = (UIView *)navigationBarObject;
            navigationBar.hidden = YES;
            navigationBar.alpha = 0.0;
        }
        id resizeHandleObject =
            LCNPValueForKeySafe(viewController, @"resizeHandle");
        if ([resizeHandleObject isKindOfClass:[UIView class]]) {
            UIView *resizeHandle = (UIView *)resizeHandleObject;
            resizeHandle.hidden = YES;
            resizeHandle.alpha = 0.0;
        }
        // KVC 取不到时按类扫描：标题栏是 stack arranged 子视图，
        // 缩放手柄是普通子视图，藏掉后 stack 自动收起高度。
        for (UIView *subview in [viewController.view.subviews copy]) {
            NSString *name = NSStringFromClass([subview class]);
            if ([subview isKindOfClass:[UINavigationBar class]] ||
                [name containsString:@"ResizeHandle"]) {
                subview.hidden = YES;
                subview.alpha = 0.0;
            }
        }
        viewController.view.layer.borderWidth = 0.0;
        viewController.view.layer.cornerRadius = 0.0;
    } @catch (NSException *exception) {
    }
}

/// 客体首帧补最大化：新版 LC 不再按默认最大化创建时，打开
/// 应用第一时间先是原生多任务小窗，等轮询补最大化才铺满。
/// 创建/updateVerticalConstraints 钩子内同步补，首帧即全屏。
/// maximizeWindow 是开关式切换：只在 isMaximized 明确为 NO、
/// view 已进窗口且尺寸非空时调，每客体只补一次（与轮询共用
/// maximizeAttempted，防两边重复调横跳）。
- (void)forceMaximizeIfNeededForViewController:(UIViewController *)viewController {
    @try {
        if (viewController == nil || !viewController.isViewLoaded) return;
        id maximizedValue =
            LCNPValueForKeySafe(viewController, @"isMaximized");
        if (![maximizedValue isKindOfClass:[NSNumber class]] ||
            [maximizedValue boolValue]) {
            return;
        }
        UIView *guestView = viewController.view;
        if (guestView.window == nil ||
            CGRectGetWidth(guestView.window.bounds) <= 0 ||
            CGRectGetHeight(guestView.window.bounds) <= 0) {
            return;
        }
        LCNPGuestState *state = nil;
        for (LCNPGuestState *candidate in self.states) {
            if (candidate.guestViewController == viewController) {
                state = candidate;
                break;
            }
        }
        if (state != nil) {
            if (state.maximizeAttempted) return;
            state.maximizeAttempted = YES;
        }
        LCNPCallVoidInstanceMethod(viewController, @"maximizeWindow");
    } @catch (NSException *exception) {
    }
}

/// 首帧直接铺满：官方 init 按 320x480 小窗建 frame，
/// maximizeWindow 要等 view 进窗口才能调，21570e6 靠
/// 2 秒轮询才补上，原生小窗露满两秒。创建钩子内
/// 同步把 frame 拉到父视图/窗口全屏，首帧即全屏；
/// isMaximized 与安全区仍由官方 maximizeWindow 随后补。
- (void)stretchGuestViewToFullScreen:(UIViewController *)viewController {
    @try {
        if (viewController == nil || !viewController.isViewLoaded) return;
        UIView *guestView = viewController.view;
        CGRect target = CGRectZero;
        if (guestView.window != nil) {
            target = UIEdgeInsetsInsetRect(guestView.window.bounds,
                                           guestView.window.safeAreaInsets);
            if (guestView.superview != nil &&
                guestView.superview != guestView.window) {
                target = [guestView.superview convertRect:target
                                                 fromView:guestView.window];
            }
        } else if (guestView.superview != nil &&
                   CGRectGetWidth(guestView.superview.bounds) > 0 &&
                   CGRectGetHeight(guestView.superview.bounds) > 0) {
            target = guestView.superview.bounds;
        }
        if (CGRectGetWidth(target) <= 0 ||
            CGRectGetHeight(target) <= 0) {
            return;
        }
        if (!CGRectEqualToRect(guestView.frame, target)) {
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            guestView.frame = target;
            [CATransaction commit];
        }
    } @catch (NSException *exception) {
    }
}

/// 快速重试抑制：创建后 3 秒内每 50ms 补最大化/藏标题栏/
/// 置坞折叠，直到最大化且标题栏已藏。不等 2 秒轮询，
/// 原生窗口不再露两秒。每客体一条链，关联对象防重复。
- (void)startFastChromeSuppressionForViewController:(UIViewController *)viewController {
    if (viewController == nil) return;
    static const void *kFastSuppressKey = &kFastSuppressKey;
    if (objc_getAssociatedObject(viewController, kFastSuppressKey) != nil) {
        return;
    }
    objc_setAssociatedObject(viewController, kFastSuppressKey, @YES,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    __weak typeof(self) weakSelf = self;
    __weak UIViewController *weakVC = viewController;
    __block NSInteger remaining = 60;
    __block void (^tick)(void) = nil;
    void (^step)(void) = ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        UIViewController *vc = weakVC;
        if (strongSelf == nil || vc == nil || !vc.isViewLoaded) {
            tick = nil;
            return;
        }
        [strongSelf forceNativeDockCollapsed];
        [strongSelf hideNativeDockHostingViews];
        [strongSelf stretchGuestViewToFullScreen:vc];
        [strongSelf forceMaximizeIfNeededForViewController:vc];
        [strongSelf hideNativeChromeViewsForViewController:vc];
        [[LCNPFloatingBallManager sharedManager]
            installWakeGestureOnView:vc.view];
        id maximized = LCNPValueForKeySafe(vc, @"isMaximized");
        BOOL isMaximized = [maximized isKindOfClass:[NSNumber class]] &&
                           [maximized boolValue];
        id nav = LCNPValueForKeySafe(vc, @"navigationBar");
        BOOL navHidden = ![nav isKindOfClass:[UIView class]] ||
                         ((UIView *)nav).hidden ||
                         ((UIView *)nav).alpha <= 0.01;
        remaining -= 1;
        // showDock 是两层异步（addRunningApp 后再 showDock），
        // 最大化/标题栏好了坞可能还没挂上：链跑满 3 秒再停，
        // 每 50ms 摘坞 hosting view，蓝箭头不露。
        if (remaining <= 0) {
            objc_setAssociatedObject(vc, kFastSuppressKey, nil,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            tick = nil;
            return;
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(0.05 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), tick);
    };
    tick = step;
    dispatch_async(dispatch_get_main_queue(), tick);
}

- (void)noteDecoratedViewControllerCreated:(UIViewController *)viewController {
    @try {
        if (viewController == nil) return;
        [self forceNativeDockCollapsed];
        [self hideNativeChromeViewsForViewController:viewController];
        // 提前登记客体状态：addRunningApp 异步 showDock 被拦时轮询
        // 兜底已有客体可依，不等下一轮轮询发现。
        [self installStateForViewController:viewController];
        [self stretchGuestViewToFullScreen:viewController];
        [self forceMaximizeIfNeededForViewController:viewController];
        // 客体视图本身旁听触摸唤回悬浮球：客体触摸不经宿主
        // 窗口手势/UIApplication sendEvent 时，挂在客体视图
        // 与父视图链上才收得到（不拦截客体触摸）。
        [[LCNPFloatingBallManager sharedManager]
            installWakeGestureOnView:viewController.view];
        UIView *ancestor = viewController.view.superview;
        while (ancestor != nil) {
            [[LCNPFloatingBallManager sharedManager]
                installWakeGestureOnView:ancestor];
            ancestor = ancestor.superview;
        }
        [self hideNativeDockHostingViews];
        [self startFastChromeSuppressionForViewController:viewController];
        [self hideNativeChromeViewsForViewController:viewController];
        // setupDecoratedView 里那次 updateVerticalConstraints 是在
        // 未折叠状态下算的（标题栏 44 高）；现已置折叠，同步无动画
        // 重算，首帧标题栏高度与安全区即归位。钩子内不递归。
        LCNPCallVoidInstanceMethod(viewController,
                                   @"updateVerticalConstraints");
        [self hideNativeChromeViewsForViewController:viewController];
    } @catch (NSException *exception) {
    }
}

- (void)installNativeChromeHooksIfNeeded {
    @try {
        Class decoratedClass = [self decoratedViewControllerClass];
        if (decoratedClass != Nil) {
            struct { SEL original; SEL hooked; IMP *originalIMP; } pairs[] = {
                { NSSelectorFromString(@"minimizeWindow"),
                  @selector(lcnp_minimizeWindow),
                  (IMP *)&LCNPNativeMinimizeIMP },
                { NSSelectorFromString(@"closeWindow"),
                  @selector(lcnp_closeWindow),
                  (IMP *)&LCNPNativeCloseIMP },
                { NSSelectorFromString(@"appSceneVCAppDidExit:"),
                  @selector(lcnp_appSceneVCAppDidExit:),
                  (IMP *)&LCNPNativeExitIMP },
            };
            for (NSUInteger i = 0; i < 3; i++) {
                if (LCNPNativeChromeHooksInstalled[i]) continue;
                Method hooked = class_getInstanceMethod(
                    [UIViewController class], pairs[i].hooked);
                if (hooked == NULL) continue;
                LCNPNativeChromeHooksInstalled[i] = LCNPInstallNativeHook(
                    decoratedClass, pairs[i].original,
                    hooked, pairs[i].originalIMP);
            }
            // 首帧拦截：创建与约束更新。只钩 Decorated 直接实现的方法，
            // 旧版缺任一方法时该钩子跳过，轮询兜底照常。
            if (!LCNPNativeUpdateConstraintsHookInstalled) {
                Method hooked = class_getInstanceMethod(
                    [UIViewController class],
                    @selector(lcnp_updateVerticalConstraints));
                if (hooked != NULL) {
                    LCNPNativeUpdateConstraintsHookInstalled =
                        LCNPInstallNativeHook(
                            decoratedClass,
                            NSSelectorFromString(@"updateVerticalConstraints"),
                            hooked,
                            (IMP *)&LCNPNativeUpdateConstraintsIMP);
                }
            }
            if (!LCNPNativeDecoratedInitHookInstalled) {
                Method hooked = class_getInstanceMethod(
                    [UIViewController class],
                    @selector(lcnp_initWindowName:bundleId:dataUUID:rootVC:));
                if (hooked != NULL) {
                    LCNPNativeDecoratedInitHookInstalled =
                        LCNPInstallNativeHook(
                            decoratedClass,
                            NSSelectorFromString(
                                @"initWindowName:bundleId:dataUUID:rootVC:"),
                            hooked,
                            (IMP *)&LCNPNativeDecoratedInitIMP);
                }
            }
        }
        if (!LCNPNativeDockHookInstalled) {
            Class dockClass = LCNPClassWithSuffix(@"MultitaskDockManager");
            Method hooked = class_getInstanceMethod(
                [NSObject class], @selector(lcnp_showDock));
            if (dockClass != Nil && hooked != NULL) {
                // showDock 钩子不调原始实现，无需保存原始 IMP。
                LCNPNativeDockHookInstalled = LCNPInstallNativeHook(
                    dockClass, NSSelectorFromString(@"showDock"),
                    hooked, NULL);
            }
        }
    } @catch (NSException *exception) {
    }
}

- (BOOL)callPluginGuestDismissalSelector:(NSString *)selectorName
                      onViewController:(UIViewController *)viewController {
    LCNPPluginGuestDismissalDepth += 1;
    BOOL called = LCNPCallVoidInstanceMethod(viewController, selectorName);
    LCNPPluginGuestDismissalDepth -= 1;
    return called;
}

- (void)noteNativeGuestDismissalForViewController:(UIViewController *)viewController
                                         minimize:(BOOL)minimize {
    // 原生最小化/关闭/客体退出：动作前同步露并锁定插件桌面，
    // 不等下一轮轮询，客体一缩/一关只露插件桌面不闪 LC 原生列表。
    // 插件自己切换/关闭时深度 >0 跳过；逃生回原生界面时桌面模块
    // 自己拒绝抢回（prepareDesktopForNativeGuestDismissal 返回 NO）。
    @try {
        if (LCNPPluginGuestDismissalDepth > 0 || viewController == nil) {
            return;
        }
        UIView *guestView = viewController.isViewLoaded
            ? viewController.view : nil;
        if (![self isGuestViewVisible:guestView]) return;
        if (![[LCNPDesktopManager sharedManager]
                prepareDesktopForNativeGuestDismissal]) {
            return;
        }
        for (LCNPGuestState *state in self.states) {
            if (state.guestViewController == viewController) {
                if (minimize) {
                    // 原生最小化保活前截一张（不等客体渲染，见
                    // captureSnapshotForState），切换器卡片才有
                    // 预览；轮询已不再定期截图兜底。
                    [self captureSnapshotForState:state];
                    [self pauseVideoForState:state];
                    state.minimizedByPlugin = YES;
                    state.hiddenFallback = NO;
                }
                break;
            }
        }
        self.pendingOrientationApp = nil;
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(0.50 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (strongSelf == nil || strongSelf.switcherPresented) return;
            for (LCNPGuestState *state in strongSelf.states) {
                if ([strongSelf isStateForegroundVisible:state] &&
                    ![[LCNPDesktopManager sharedManager]
                        isDesktopVisible]) {
                    [strongSelf applyOrientationForState:state];
                    return;
                }
            }
            if ([[LCNPDesktopManager sharedManager] isDesktopVisible]) {
                [LCNPEnv requestDesktopInterfaceOrientations];
            }
        });
    } @catch (NSException *exception) {
    }
}

/// 原生坞 hosting view 直接摘除：蓝箭头就是折叠坞按钮，
/// showDock 异步把 hosting view 加到主窗口并淡入。只靠
/// showDock 钩子拦不住时（类名/签名变了钩子没装上），
/// 客体创建与快速抑制链里每 50ms 扫一遍摘掉，不等
/// 2 秒轮询露满两秒。贴边窄宽的 Hosting 子视图才摘，
/// 桌面/悬浮球在各自窗口不会误伤。
- (void)hideNativeDockHostingViews {
    @try {
        for (UIWindow *window in [LCNPEnv allWindows]) {
            if (window.windowLevel != UIWindowLevelNormal) continue;
            for (UIView *subview in [window.subviews copy]) {
                if (subview == window.rootViewController.view) continue;
                NSString *className = NSStringFromClass([subview class]);
                if ([className rangeOfString:@"Hosting"].location ==
                        NSNotFound) {
                    continue;
                }
                CGRect frame = subview.frame;
                BOOL nearEdge = CGRectGetMinX(frame) < 24.0 ||
                    CGRectGetMaxX(frame) >
                        CGRectGetWidth(window.bounds) - 24.0;
                if (nearEdge && CGRectGetWidth(frame) <= 160.0 &&
                    CGRectGetHeight(frame) >= 40.0) {
                    subview.hidden = YES;
                    subview.alpha = 0.0;
                    subview.userInteractionEnabled = NO;
                    [subview removeFromSuperview];
                }
            }
        }
    } @catch (NSException *exception) {
    }
}

- (void)suppressNativeMultitaskChrome {
    if (LCNPSuppressingNativeChrome) return;
    LCNPSuppressingNativeChrome = YES;
    @try {
        [self installNativeChromeHooksIfNeeded];
        // 绝不抢先碰 MultitaskDockManager.shared：官方 init 里
        // keyWindow!.rootViewController!.view.subviews.first! 全是强解包，
        // Swift trap 抓不住；且首个窗口可能是插件桌面窗，windowHostingView
        // 会挂错窗口。已有客体状态说明官方已在 Decorated init 里创建过
        // shared，此时取它只是拿现成单例，不触发 init。没客体时只装钩子：
        // 创建/updateVerticalConstraints 钩子首帧藏标题栏，showDock
        // 钩子拦灰坞；本轮询只兜底（旧版钩子没装上、状态被外部改回）。
        BOOL hasGuest = self.states.count > 0;
        id dockManager = nil;
        BOOL dockCollapsed = NO;
        if (hasGuest) {
            dockManager = LCNPCallObjectClassMethod(
                @"MultitaskDockManager", @"shared");
            if (dockManager == nil) {
                dockManager = LCNPCallObjectClassMethod(
                    @"LiveContainerSwiftUI.MultitaskDockManager", @"shared");
            }
        }
        if (dockManager != nil) {
            [self setNativeDockCollapsed:dockManager];
            id collapsed = LCNPValueForKeySafe(dockManager, @"isCollapsed");
            dockCollapsed = [collapsed isKindOfClass:[NSNumber class]] &&
                            [collapsed boolValue];
        }
        if (hasGuest) [self hideNativeDockHostingViews];
        // 每个客体：最大化 + 收标题栏。已收好就跳过，不反复触发
        // 官方 0.3 秒约束动画/安全区重算。
        for (LCNPGuestState *state in self.states) {
            UIViewController *viewController = state.guestViewController;
            if (viewController == nil || !viewController.isViewLoaded) {
                continue;
            }
            id maximizedValue =
                LCNPValueForKeySafe(viewController, @"isMaximized");
            BOOL isMaximized =
                [maximizedValue isKindOfClass:[NSNumber class]] &&
                [maximizedValue boolValue];
            [[LCNPFloatingBallManager sharedManager]
                installWakeGestureOnView:viewController.view];
            if (!isMaximized) {
                [self stretchGuestViewToFullScreen:viewController];
                [self startFastChromeSuppressionForViewController:viewController];
                // maximizeWindow 是开关式切换且内部按 window 尺寸算 frame：
                // 无窗口/空尺寸时调会算出 inf/nan frame；每轮重复调会
                // 最大化/还原反复横跳。每客体只补一次，窗口就绪才调。
                UIView *guestView = viewController.view;
                if (!state.maximizeAttempted &&
                    [self isStateForegroundVisible:state] &&
                    !state.transitioning && guestView.window != nil &&
                    CGRectGetWidth(guestView.window.bounds) > 0 &&
                    CGRectGetHeight(guestView.window.bounds) > 0) {
                    state.maximizeAttempted = YES;
                    LCNPCallVoidInstanceMethod(viewController,
                                               @"maximizeWindow");
                }
                continue;
            }
            state.maximizeAttempted = NO;
            id navigationBarObject =
                LCNPValueForKeySafe(viewController, @"navigationBar");
            UIView *navigationBar =
                [navigationBarObject isKindOfClass:[UIView class]]
                    ? (UIView *)navigationBarObject : nil;
            if (navigationBar != nil &&
                (!navigationBar.hidden || navigationBar.alpha > 0.01)) {
                if (dockCollapsed &&
                    viewController.view.window != nil) {
                    // 官方路径：高度归 0 + 安全区重算，客体铺满。
                    LCNPCallVoidInstanceMethod(viewController,
                                               @"updateVerticalConstraints");
                } else {
                    // 坞类取不到的旧版兜底：至少标题栏本身不露。
                    navigationBar.hidden = YES;
                    navigationBar.alpha = 0.0;
                }
            }
            id resizeHandleObject =
                LCNPValueForKeySafe(viewController, @"resizeHandle");
            if ([resizeHandleObject isKindOfClass:[UIView class]]) {
                UIView *resizeHandle = (UIView *)resizeHandleObject;
                resizeHandle.hidden = YES;
                resizeHandle.alpha = 0.0;
            }
        }
    } @catch (NSException *exception) {
    } @finally {
        LCNPSuppressingNativeChrome = NO;
    }
}

- (void)collectFromView:(UIView *)view
                  depth:(NSInteger)depth
                   into:(NSMutableArray<UIViewController *> *)bucket {
    if (view == nil || depth > 12) return;
    Class decoratedClass = [self decoratedViewControllerClass];
    if (decoratedClass == Nil) return;
    @try {
        UIResponder *responder = view.nextResponder;
        if ([responder isKindOfClass:decoratedClass]) {
            UIViewController *viewController = (UIViewController *)responder;
            if (![bucket containsObject:viewController]) {
                [bucket addObject:viewController];
            }
        }
        for (UIView *subview in view.subviews) {
            [self collectFromView:subview depth:depth + 1 into:bucket];
        }
    } @catch (NSException *exception) {
    }
}

- (void)collectFromViewController:(UIViewController *)viewController
                             into:(NSMutableArray<UIViewController *> *)bucket
                            depth:(NSInteger)depth {
    if (viewController == nil || depth > 16) return;
    Class decoratedClass = [self decoratedViewControllerClass];
    if (decoratedClass == Nil) return;
    @try {
        if ([viewController isKindOfClass:decoratedClass] &&
            ![bucket containsObject:viewController]) {
            [bucket addObject:viewController];
        }
        for (UIViewController *child in viewController.childViewControllers) {
            [self collectFromViewController:child into:bucket depth:depth + 1];
        }
        if (viewController.presentedViewController != nil) {
            [self collectFromViewController:viewController.presentedViewController
                                       into:bucket
                                      depth:depth + 1];
        }
    } @catch (NSException *exception) {
    }
}

- (NSArray<UIViewController *> *)discoverGuestViewControllers {
    // 短时缓存（0.25 秒）：一轮轮询里 pollTick/orderedSwitcherStates/
    // 竖列重建链会连着发现多次，全窗 VC+视图递归只真扫一次；
    // 客体新出现最多晚 0.25 秒被发现，轮询 2 秒一轮不受影响。
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (self.discoveredGuestCache != nil &&
        now - self.discoveredGuestCacheAt < 0.25) {
        return self.discoveredGuestCache;
    }
    NSMutableArray<UIViewController *> *bucket = [NSMutableArray array];
    if ([self decoratedViewControllerClass] == Nil) return bucket;
    @try {
        for (UIWindow *window in [LCNPEnv allWindows]) {
            [self collectFromViewController:window.rootViewController
                                       into:bucket depth:0];
            [self collectFromView:window depth:0 into:bucket];
        }
    } @catch (NSException *exception) {
    }
    self.discoveredGuestCache = [bucket copy];
    self.discoveredGuestCacheAt = now;
    return self.discoveredGuestCache;
}

- (BOOL)isGuestViewVisible:(UIView *)view {
    @try {
        if (view == nil || view.hidden || view.alpha <= 0.01 ||
            view.window == nil) {
            return NO;
        }
        UIWindow *window = view.window;
        if (window.hidden || window.alpha <= 0.01) return NO;
        CGRect frameInWindow = [view convertRect:view.bounds toView:nil];
        return !CGRectIsEmpty(frameInWindow) &&
               CGRectIntersectsRect(frameInWindow, window.bounds);
    } @catch (NSException *exception) {
        return NO;
    }
}

- (BOOL)isStateForegroundVisible:(LCNPGuestState *)state {
    if (state == nil || state.minimizedByPlugin || state.hiddenFallback) {
        return NO;
    }
    if ([self isGuestViewVisible:state.guestView]) return YES;
    UIView *loadedView = state.guestViewController.isViewLoaded
        ? state.guestViewController.view : nil;
    return loadedView != state.guestView &&
           [self isGuestViewVisible:loadedView];
}

- (void)noteVisibleState:(LCNPGuestState *)state {
    if (state == nil || state == self.lastVisibleState) return;
    self.previousState = self.lastVisibleState;
    self.lastVisibleState = state;
}

- (void)markStateForeground:(LCNPGuestState *)state {
    if (state == nil) return;
    state.minimizedByPlugin = NO;
    state.hiddenFallback = NO;
    [self noteVisibleState:state];
}

/// 客体完全进入前台后按其声明/旋转锁定请求宿主场景方向。
/// 冷启动先记 pending 模型，客体出现后认准同一应用再请求，
/// 不在桌面打开克隆动画中途旋转打乱克隆几何；恢复/竖列/
/// 切换卡在交接完成点调用，轮询只兜底 launch URL 带回等路径。
- (void)applyOrientationForState:(LCNPGuestState *)state {
    if (state == nil || state.transitioning || self.switcherPresented ||
        [[LCNPDesktopManager sharedManager] isDesktopVisible] ||
        ![self isStateForegroundVisible:state]) {
        return;
    }
    id maximizedValue = LCNPValueForKeySafe(
        state.guestViewController, @"isMaximized");
    // 取不到按最大化算：插件本就把客体撑满屏，明确小窗才不补横屏。
    BOOL maximized = ![maximizedValue isKindOfClass:[NSNumber class]] ||
        [maximizedValue boolValue];
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (state == self.lastOrientationState &&
        maximized == self.lastOrientationMaximized &&
        now - self.lastOrientationCheckAt < 10.0) {
        UIWindowScene *scene = [LCNPEnv foregroundWindowScene];
        UIInterfaceOrientation current = scene.interfaceOrientation;
        UIInterfaceOrientationMask mask =
            [LCNPEnv currentSupportedInterfaceOrientations];
        // 必须仍是上次为该客体设定的掩码才可跳过：回桌面后
        // desired 已换成桌面竖屏，10 秒内恢复同一横屏客体时
        // 当前竖屏虽在桌面掩码内，也必须重新请求横屏。
        if (mask == self.lastOrientationMask &&
            current != UIInterfaceOrientationUnknown &&
            (mask & (1 << current)) != 0) {
            return;
        }
    }
    LCNPAppModel *app = nil;
    LCNPAppModel *pending = self.pendingOrientationApp;
    if (pending != nil &&
        ((pending.folderName.length > 0 &&
          [pending.folderName isEqualToString:state.folderName]) ||
         (pending.bundleId.length > 0 &&
          [pending.bundleId isEqualToString:state.bundleId]) ||
         [self state:state matchesApp:pending] ||
         [self state:state looselyMatchesApp:pending])) {
        app = pending;
    }
    if (app == nil) app = [self appForSwitcherState:state];
    if (app == nil) return;
    self.lastOrientationState = state;
    self.lastOrientationCheckAt = now;
    if (app == pending) self.pendingOrientationApp = nil;
    self.lastOrientationMaximized = maximized;
    [LCNPEnv requestInterfaceOrientationsForApp:app
                                    maximized:maximized];
    self.lastOrientationMask =
        [LCNPEnv currentSupportedInterfaceOrientations];
}

- (void)applyOrientationForVisibleGuest {
    LCNPGuestState *state = self.lastVisibleState;
    if (state == nil || ![self isStateForegroundVisible:state]) {
        state = nil;
        for (LCNPGuestState *candidate in self.states) {
            if ([self isStateForegroundVisible:candidate]) {
                state = candidate;
                break;
            }
        }
    }
    [self applyOrientationForState:state];
}

- (BOOL)hasVisibleGuestWindow {
    @try {
        for (LCNPGuestState *state in self.states) {
            if ([self isStateForegroundVisible:state]) return YES;
        }
        if (self.states.count == 0) {
            for (UIViewController *viewController in
                 [self discoverGuestViewControllers]) {
                UIView *loadedView = viewController.isViewLoaded
                    ? viewController.view : nil;
                if ([self isGuestViewVisible:loadedView]) return YES;
            }
        }
    } @catch (NSException *exception) {
    }
    return NO;
}

- (void)updateIdentifiersForState:(LCNPGuestState *)state {
    UIViewController *viewController = state.guestViewController;
    if (viewController == nil) return;
    // 节流：匹配判定（hasStrongConflict/matchesApp/宽松/歧义）
    // 每对都调这里，一轮循环内只真刷一次 KVC/私有方法，
    // 其余读已刷字段；0.3 秒后下轮匹配自然再刷。
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (now - state.lastIdentifiersUpdateAt < 0.3) return;
    state.lastIdentifiersUpdateAt = now;
    @try {
        NSString *title = LCNPStringFromObject(viewController.title);
        if (title.length > 0) state.title = title;
        NSString *dataUUID = LCNPStringFromObject(
            LCNPValueForKeySafe(viewController, @"dataUUID"));
        id appSceneViewController =
            LCNPCallObjectInstanceMethod(viewController, @"appSceneVC");
        if (appSceneViewController == nil) {
            appSceneViewController =
                LCNPValueForKeySafe(viewController, @"appSceneVC");
        }
        if (appSceneViewController != nil) {
            NSString *bundleId = LCNPStringFromObject(
                LCNPCallObjectInstanceMethod(appSceneViewController,
                                             @"bundleId"));
            if (bundleId.length == 0) {
                bundleId = LCNPStringFromObject(
                    LCNPValueForKeySafe(appSceneViewController, @"bundleId"));
            }
            if (bundleId.length > 0) state.bundleId = bundleId;
            if (dataUUID.length == 0) {
                dataUUID = LCNPStringFromObject(
                    LCNPValueForKeySafe(appSceneViewController, @"dataUUID"));
            }
        }
        if (dataUUID.length > 0) state.dataUUID = dataUUID;
    } @catch (NSException *exception) {
    }
}

- (void)installStateForViewController:(UIViewController *)viewController {
    if (viewController == nil || !viewController.isViewLoaded) return;
    UIView *guestView = viewController.view;
    if (guestView == nil) return;
    if (self.states == nil) self.states = [NSMutableArray array];
    LCNPGuestState *state = nil;
    for (LCNPGuestState *candidate in self.states) {
        if (candidate.guestViewController == viewController ||
            candidate.guestView == guestView) {
            state = candidate;
            break;
        }
    }
    if (state == nil) {
        id associated = objc_getAssociatedObject(guestView, LCNPGuestStateKey);
        if ([associated isKindOfClass:[LCNPGuestState class]]) {
            state = (LCNPGuestState *)associated;
        }
    }
    if (state == nil) {
        state = [[LCNPGuestState alloc] init];
        state.originalTransform = CGAffineTransformIdentity;
        state.originalAlpha = 1.0;
        objc_setAssociatedObject(guestView, LCNPGuestStateKey, state,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    state.guestView = guestView;
    state.guestViewController = viewController;
    // 已发出真关闭的客体：终止屏/残留视图还在宿主层级时发现
    // 流程会反复碰到它，绝不重新登记，否则切换器刷新把刚
    // 上滑关掉的卡捞回来。关闭核实失败时会清标记再登记。
    if (state.closeRequested) return;
    if (![self.states containsObject:state]) {
        [self.states addObject:state];
    }
    [self updateIdentifiersForState:state];
}

- (void)cleanupDeadStates {
    NSMutableArray<LCNPGuestState *> *alive = [NSMutableArray array];
    for (LCNPGuestState *state in self.states ?: @[]) {
        if (state.guestView == nil ||
            state.guestViewController == nil) {
            continue;
        }
        // 视图已被宿主摘除且不在关闭核实中：原生关闭未走钩子
        // 的死状态不长期残留（isGuestRunning 不再误报）。
        // closeRequested 的留给关闭核实流程自己收尾；
        // 刚启动视图还没挂上时 transitioning/前台可见放行。
        if (state.guestView.superview == nil &&
            !state.closeRequested && !state.transitioning &&
            ![self isStateForegroundVisible:state]) {
            continue;
        }
        [alive addObject:state];
    }
    self.states = alive;
    // 三合一同款：任务关完立刻停保活（省电保护开时），
    // 不等看门狗兜底。
    if (alive.count == 0 && LCNPKeepAlivePlayer.isPlaying &&
        LCNPKeepAlivePowerSaveShouldStop()) {
        LCNPKeepAliveStop();
    }
    if (self.lastVisibleState != nil &&
        ![alive containsObject:self.lastVisibleState]) {
        self.lastVisibleState = nil;
    }
    if (self.previousState != nil &&
        ![alive containsObject:self.previousState]) {
        self.previousState = nil;
    }
}

- (void)startHostMonitoring {
    // 同步先装钩子：客体可能在 LC 启动恢复/点图标时立刻创建，
    // 等 dispatch_async 的 pollTick 再装就晚一帧露原生窗口栏/灰坞。
    if ([NSThread isMainThread]) {
        [self installNativeChromeHooksIfNeeded];
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            if (self.monitoring) return;
            self.monitoring = YES;
            [[NSNotificationCenter defaultCenter]
                addObserver:self
                   selector:@selector(handleHostDidEnterBackground)
                       name:UIApplicationDidEnterBackgroundNotification
                     object:nil];
            [[NSNotificationCenter defaultCenter]
                addObserver:self
                   selector:@selector(handleHostDidBecomeActive)
                       name:UIApplicationDidBecomeActiveNotification
                     object:nil];
            [self pollTick];
            // 轮询只做可见性/状态判断（发现客体、藏原生装饰、
            // 桌面与悬浮球同步、视频恢复边沿），不再截图；
            // 2 秒一轮足够兜底，显式路径不等轮询。
            self.pollTimer = [NSTimer scheduledTimerWithTimeInterval:2.0
                                                              target:self
                                                            selector:@selector(pollTick)
                                                            userInfo:nil
                                                             repeats:YES];
            [[NSRunLoop mainRunLoop] addTimer:self.pollTimer
                                      forMode:NSRunLoopCommonModes];
        } @catch (NSException *exception) {
            self.monitoring = NO;
        }
    });
}

- (void)pollNow {
    [self pollTick];
}

- (void)pollTick {
    @try {
        for (UIViewController *viewController in
             [self discoverGuestViewControllers]) {
            @try {
                [self installStateForViewController:viewController];
            } @catch (NSException *exception) {
            }
        }
        [self cleanupDeadStates];
        [self suppressNativeMultitaskChrome];
    } @catch (NSException *exception) {
    }
    @try {
        BOOL anyVisible = NO;
        for (LCNPGuestState *state in self.states) {
            // 标记自愈：非过渡中且真实视图已可见，旧最小化标记
            // 必是 launch URL 官方带回后残留，清掉免得桌面盖客体。
            if (!state.transitioning &&
                (state.minimizedByPlugin || state.hiddenFallback) &&
                [self isGuestViewVisible:state.guestView]) {
                state.minimizedByPlugin = NO;
                state.hiddenFallback = NO;
            }
            if (![self isStateForegroundVisible:state]) {
                state.videoWasVisible = NO;
                continue;
            }
            anyVisible = YES;
            if ([self isStateFullyEnteredForVideoResume:state]) {
                [self applyOrientationForState:state];
                if (!state.videoWasVisible) {
                    // 客体已完全进入应用页面（启动链接带回等路径）：
                    // 恢复被自动暂停的视频。信号发不出时
                    // resumeVideoForState 保持 NO，下一轮再试。
                    [self resumeVideoForState:state];
                }
            } else {
                // 桌面/任务卡盖着或进出动画中：几何可见也不算进入
                // 应用页面，不续播、不记已可见，覆盖层收起后的
                // 下一轮轮询再续播。
                state.videoWasVisible = NO;
            }
            [self noteVisibleState:state];
            // 轮询绝不截图：旧版每 5 秒在主线程同步等客体渲染
            // 截一张，客体卡时单次堵数秒。快照只在最小化、
            // 打开切换器、关闭等真正需要预览时显式截，预览
            // 用稍旧图即可。
        }
        [[LCNPDesktopManager sharedManager]
            guestVisibilityChanged:anyVisible];
        [[LCNPFloatingBallManager sharedManager]
            refreshFloatingBallVisibility];
    } @catch (NSException *exception) {
    }
}

- (UIImage *)renderedImageFromView:(UIView *)view {
    if (view == nil || CGRectIsEmpty(view.bounds)) return nil;
    // 客体是远程场景视图：drawViewHierarchy 经常只得到空白/纯色。
    // snapshotView 走系统合成、快照视图再渲染成图。必须用
    // afterScreenUpdates:NO 只取已合成的画面：YES 会在主线程
    // 同步等客体渲染新帧，客体卡时单次堵数秒；没新帧就用
    // 上一帧，预览稍旧可接受，绝不为一张预览图堵主线程。
    UIView *snapshotView = [view snapshotViewAfterScreenUpdates:NO];
    if (snapshotView == nil) return nil;
    UIGraphicsImageRendererFormat *format =
        [UIGraphicsImageRendererFormat defaultFormat];
    CGFloat width = CGRectGetWidth(view.bounds);
    // 渲染尺寸封顶：图宽最多 540px，预览/收回动画够用，
    // 不按客体全分辨率在主线程光栅化。
    format.scale = width > 0 ? MIN(1.0, 540.0 / width) : 1.0;
    format.opaque = YES;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc]
        initWithSize:view.bounds.size format:format];
    UIImage *image = [renderer imageWithActions:
        ^(UIGraphicsImageRendererContext *context) {
        [snapshotView drawViewHierarchyInRect:view.bounds
                           afterScreenUpdates:NO];
    }];
    return image.size.width > 0 && image.size.height > 0 ? image : nil;
}

- (BOOL)snapshotImageLooksBlank:(UIImage *)image {
    if (image == nil || image.CGImage == NULL) return YES;
    // 抽样 16x16：几乎全同色视为截到了空白/纯色底，不能覆盖旧真快照，
    // 空白图不覆盖旧真快照。
    const NSInteger side = 16;
    unsigned char pixels[16 * 16 * 4] = {0};
    CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
    CGContextRef context = CGBitmapContextCreate(
        pixels, side, side, 8, side * 4, colorSpace,
        kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(colorSpace);
    if (context == NULL) return NO;
    CGContextDrawImage(context, CGRectMake(0, 0, side, side), image.CGImage);
    CGContextRelease(context);
    NSInteger different = 0;
    for (NSInteger index = 1; index < side * side; index++) {
        NSInteger delta = 0;
        for (NSInteger channel = 0; channel < 3; channel++) {
            delta += labs((NSInteger)pixels[index * 4 + channel] -
                          (NSInteger)pixels[channel]);
        }
        if (delta > 36) different += 1;
    }
    return different < 4;
}

/// 只在最小化/打开切换器/关闭等真正需要预览时显式调用，
/// 轮询不调用。全程 afterScreenUpdates:NO，不同步等客体
/// 渲染；渲染成图另有节流（见 nextSnapshotAt），节流期内
/// 只刷新活快照视图，图用稍旧的旧图，预览始终有图可用。
- (void)captureSnapshotForState:(LCNPGuestState *)state {
    [self captureSnapshotForState:state renderImage:YES];
}

- (void)captureSnapshotForState:(LCNPGuestState *)state
                    renderImage:(BOOL)renderImage {
    UIView *guestView = state.guestView;
    if (guestView == nil || guestView.hidden ||
        CGRectIsEmpty(guestView.bounds)) {
        return;
    }
    NSTimeInterval attemptAt = [NSDate timeIntervalSinceReferenceDate];
    @try {
        // 远程场景渲染成图常空白，但 snapshotView 本体带真画面，
        // 留住它给切换器卡片直接缩放显示。
        UIView *liveSnapshot = [guestView snapshotViewAfterScreenUpdates:NO];
        if (liveSnapshot != nil &&
            !CGRectIsEmpty(liveSnapshot.bounds)) {
            [liveSnapshot removeFromSuperview];
            state.snapshotView = liveSnapshot;
        }
        if (!renderImage) {
            // 首页返回/切换动画只用活快照克隆：不在动画首帧
            // 同步渲染成图、抽样查空白或截整窗裁剪。旧图保留
            // 作兜底，下一次显式截图再刷新。
            return;
        }
        if (attemptAt < state.nextSnapshotAt) {
            // 刚截过（成功图还新鲜，或刚失败/空白）：活快照
            // 已刷新，成图用旧图，不连点反复全屏渲染。
            return;
        }
        // 先记失败退避，成功后在下面改成 2 秒新鲜期。
        state.nextSnapshotAt = attemptAt + 3.0;
        UIImage *image = [self renderedImageFromView:guestView];
        BOOL imageBlank = [self snapshotImageLooksBlank:image];
        if (imageBlank && guestView.window != nil) {
            // 客体视图本身截不到远程画面时截整个窗口再裁客体区域。
            UIImage *windowImage =
                [self renderedImageFromView:guestView.window];
            CGRect frame = [guestView convertRect:guestView.bounds toView:nil];
            CGFloat scale = windowImage.scale;
            CGRect crop = CGRectMake(frame.origin.x * scale,
                                     frame.origin.y * scale,
                                     frame.size.width * scale,
                                     frame.size.height * scale);
            CGImageRef cropped = windowImage.CGImage != NULL
                ? CGImageCreateWithImageInRect(windowImage.CGImage, crop)
                : NULL;
            if (cropped != NULL) {
                UIImage *croppedImage = [UIImage imageWithCGImage:cropped
                                                             scale:scale
                                                       orientation:UIImageOrientationUp];
                CGImageRelease(cropped);
                if (![self snapshotImageLooksBlank:croppedImage]) {
                    image = croppedImage;
                    imageBlank = NO;
                }
            }
        }
        if (image != nil && !imageBlank) {
            state.snapshotImage = image;
            state.nextSnapshotAt = attemptAt + 2.0;
        }
    } @catch (NSException *exception) {
        // 快照失败保留旧快照。
    }
}

- (void)restoreGuestViewAppearance:(LCNPGuestState *)state {
    UIView *guestView = state.guestView;
    if (guestView == nil) {
        return;
    }
    guestView.transform = state.originalTransform;
    guestView.alpha = state.originalAlpha;
    guestView.layer.cornerRadius = state.originalCornerRadius;
    guestView.clipsToBounds = state.originalClipsToBounds;
}

- (CGRect)targetFrameForState:(LCNPGuestState *)state {
    CGRect frame = [[LCNPDesktopManager sharedManager]
        iconFrameForGuestBundleId:state.bundleId
                            title:state.title
                         dataUUID:state.dataUUID];
    if (!CGRectIsEmpty(frame)) {
        return frame;
    }
    CGRect dockFrame = [[LCNPDesktopManager sharedManager] dockFrame];
    if (!CGRectIsEmpty(dockFrame)) {
        return CGRectMake(CGRectGetMidX(dockFrame) - 30.0,
                          CGRectGetMidY(dockFrame) - 30.0, 60.0, 60.0);
    }
    CGRect screenBounds = [UIScreen mainScreen].bounds;
    return CGRectMake(CGRectGetMidX(screenBounds) - 30.0,
                      CGRectGetHeight(screenBounds) - 90.0, 60.0, 60.0);
}

- (UIView *)transitionCloneForState:(LCNPGuestState *)state
                              frame:(CGRect)frame {
    UIView *clone = [[UIView alloc] initWithFrame:frame];
    clone.clipsToBounds = YES;
    clone.layer.cornerCurve = kCACornerCurveContinuous;
    clone.userInteractionEnabled = NO;
    UIView *liveSnapshot = state.snapshotView;
    UIImage *snapshot = state.snapshotImage;
    if ((liveSnapshot != nil && !CGRectIsEmpty(liveSnapshot.bounds)) ||
        snapshot != nil) {
        UIView *snapshotContent = nil;
        if (liveSnapshot != nil && !CGRectIsEmpty(liveSnapshot.bounds)) {
            // 活快照走系统合成，首页返回不再等同步渲染成图；
            // 动画结束在 animateTransitionClone 里复位几何，
            // 切换卡下次仍可按原 bounds 缩放复用。
            [liveSnapshot removeFromSuperview];
            liveSnapshot.transform = CGAffineTransformIdentity;
            liveSnapshot.alpha = 1.0;
            liveSnapshot.clipsToBounds = YES;
            snapshotContent = liveSnapshot;
        } else {
            UIImageView *imageView =
                [[UIImageView alloc] initWithImage:snapshot];
            imageView.contentMode = UIViewContentModeScaleAspectFill;
            snapshotContent = imageView;
        }
        snapshotContent.frame = clone.bounds;
        snapshotContent.autoresizingMask =
            UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        snapshotContent.userInteractionEnabled = NO;
        snapshotContent.tag = 3001;
        [clone addSubview:snapshotContent];
        // 打开时盖在快照上的图标层（默认藏，关闭收回不用）：
        // 图标原位展开、快照淡入，照原生 iOS，不露迷你应用画面。
        LCNPAppModel *app = [self appForSwitcherState:state];
        UIImage *iconImage = [self iconForSwitcherState:state app:app];
        clone.backgroundColor = LCNPAverageColorForImage(iconImage);
        UIImageView *icon = [[UIImageView alloc] initWithImage:iconImage];
        icon.frame = clone.bounds;
        icon.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin |
            UIViewAutoresizingFlexibleRightMargin |
            UIViewAutoresizingFlexibleTopMargin |
            UIViewAutoresizingFlexibleBottomMargin;
        icon.contentMode = UIViewContentModeScaleAspectFill;
        icon.clipsToBounds = YES;
        icon.layer.cornerRadius = CGRectGetWidth(frame) * 0.225;
        icon.layer.cornerCurve = kCACornerCurveContinuous;
        icon.alpha = 0.0;
        icon.tag = 3002;
        [clone addSubview:icon];
        return clone;
    }
    // 没截到真画面也不许空白纯色：液态玻璃海报 + 桌面同源图标 + 名称。
    UIVisualEffectView *glass = LCNPStyleGlass(LCNPCreateLiquidGlassView(LCNPStyleCorner(28.0)));
    // 无快照海报玻璃压低透明度，展开到全屏也不整屏白雾。
    glass.alpha = 0.45;
    glass.tag = 3004;
    glass.frame = clone.bounds;
    glass.autoresizingMask =
        UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [clone addSubview:glass];
    LCNPAppModel *app = [self appForSwitcherState:state];
    UIImageView *icon = [[UIImageView alloc]
        initWithImage:[self iconForSwitcherState:state app:app]];
    CGFloat iconSize = MIN(112.0, MIN(CGRectGetWidth(frame),
                                      CGRectGetHeight(frame)) * 0.30);
    icon.frame = CGRectMake((CGRectGetWidth(frame) - iconSize) / 2.0,
                            (CGRectGetHeight(frame) - iconSize) / 2.0 - 18.0,
                            iconSize, iconSize);
    icon.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin |
        UIViewAutoresizingFlexibleRightMargin |
        UIViewAutoresizingFlexibleTopMargin |
        UIViewAutoresizingFlexibleBottomMargin;
    icon.layer.cornerRadius = iconSize * 0.225;
    icon.layer.cornerCurve = kCACornerCurveContinuous;
    icon.clipsToBounds = YES;
    icon.contentMode = UIViewContentModeScaleAspectFill;
    icon.tag = 3002;
    [clone addSubview:icon];
    UILabel *name = [[UILabel alloc] initWithFrame:CGRectMake(
        24.0, CGRectGetMidY(frame) + iconSize / 2.0 - 6.0,
        MAX(0.0, CGRectGetWidth(frame) - 48.0), 28.0)];
    name.autoresizingMask = UIViewAutoresizingFlexibleWidth |
        UIViewAutoresizingFlexibleTopMargin |
        UIViewAutoresizingFlexibleBottomMargin;
    name.text = app.effectiveDisplayName.length > 0
        ? app.effectiveDisplayName
        : (state.title.length > 0 ? state.title : @"应用");
    name.font = [UIFont systemFontOfSize:19.0
                                   weight:UIFontWeightSemibold];
    name.textColor = [UIColor whiteColor];
    name.textAlignment = NSTextAlignmentCenter;
    name.layer.shadowColor = [UIColor blackColor].CGColor;
    name.layer.shadowOpacity = 0.35;
    name.layer.shadowRadius = 6.0;
    name.layer.shadowOffset = CGSizeZero;
    name.tag = 3003;
    [clone addSubview:name];
    return clone;
}

/// 在插件桌面之上播放客体快照圆角收回/展开。真实客体与 LC 原生列表
/// 同在 LC 主窗口，绝不直接缩放真实客体视图（会露原生列表）；
/// 桌面先同步露出，快照克隆在桌面上动画，客体在底下保活最小化/恢复。
- (void)animateTransitionCloneForState:(LCNPGuestState *)state
                             fromFrame:(CGRect)fromFrame
                               toFrame:(CGRect)toFrame
                          cornerRadius:(CGFloat)cornerRadius
                            completion:(void (^)(void))completion {
    UIWindowScene *scene = [LCNPEnv foregroundWindowScene];
    if (scene == nil || CGRectIsEmpty(fromFrame) || CGRectIsEmpty(toFrame) ||
        UIAccessibilityIsReduceMotionEnabled()) {
        if (completion != nil) completion();
        return;
    }
    // 淡入淡出样式：全屏快照交叉淡入/淡出，不缩放不收回图标；
    // 原生展开/收回参数一字不改。Reduce Motion 上面已直达。
    BOOL fadeStyle = LCNPLaunchAnimationStyle() == 1;
    BOOL fadeOpening = CGRectGetWidth(toFrame) >= 120.0;
    if (fadeStyle) {
        fromFrame = scene.coordinateSpace.bounds;
        toFrame = scene.coordinateSpace.bounds;
        cornerRadius = 0.0;
    }
    UIWindow *window = [[UIWindow alloc] initWithWindowScene:scene];
    LCNPApplyAppearanceModeToWindow(window);
    window.frame = scene.coordinateSpace.bounds;
    // 桌面 Normal+1 之上、切换器 StatusBar+1 与悬浮球 StatusBar+2 之下。
    window.windowLevel = UIWindowLevelNormal + 2.0;
    window.backgroundColor = [UIColor clearColor];
    LCNPSceneRootViewController *root =
        [[LCNPSceneRootViewController alloc] init];
    root.view.backgroundColor = [UIColor clearColor];
    root.view.userInteractionEnabled = NO;
    window.rootViewController = root;
    UIView *clone = [self transitionCloneForState:state frame:fromFrame];
    clone.layer.cornerRadius = cornerRadius;
    BOOL opening = fadeStyle ? fadeOpening
        : CGRectGetWidth(toFrame) >= 120.0;
    if (opening) {
        // 打开窗口弹出四周扩大到全屏，不挂阴影。
        toFrame = scene.coordinateSpace.bounds;
    } else {
        clone.layer.shadowColor = [UIColor blackColor].CGColor;
        clone.layer.shadowOpacity = 0.22;
        clone.layer.shadowRadius = 18.0;
        clone.layer.shadowOffset = CGSizeMake(0.0, 8.0);
    }
    // 显式 shadowPath：无 path 时阴影逐帧离屏重算，是展开掉帧主因；
    // 给定 path 后只插值路径，渲染服务器直接合成。
    clone.layer.shadowPath = [UIBezierPath
        bezierPathWithRoundedRect:clone.bounds
                     cornerRadius:cornerRadius].CGPath;
    [root.view addSubview:clone];
    [self.transitionWindows addObject:window];
    window.hidden = NO;
    __weak typeof(self) weakSelf = self;
    __block BOOL completed = NO;
    void (^finish)(void) = ^{
        if (completed) return;
        completed = YES;
        __strong typeof(weakSelf) strongSelf = weakSelf;
        void (^teardown)(void) = ^{
            UIView *liveSnapshot = state.snapshotView;
            if (liveSnapshot != nil &&
                liveSnapshot.superview == clone) {
                [liveSnapshot removeFromSuperview];
                CGRect restoreBounds = state.guestView.bounds;
                if (CGRectIsEmpty(restoreBounds)) {
                    restoreBounds = scene.coordinateSpace.bounds;
                }
                liveSnapshot.transform = CGAffineTransformIdentity;
                liveSnapshot.alpha = 1.0;
                liveSnapshot.autoresizingMask = UIViewAutoresizingNone;
                liveSnapshot.frame = restoreBounds;
            }
            window.hidden = YES;
            [strongSelf.transitionWindows removeObject:window];
            if (completion != nil) completion();
        };
        if (opening && clone.alpha > 0.01) {
            // 打开交接：全屏快照克隆淡出露底下真实客体，
            // 不在展开末帧整层撤掉硬切。
            [UIView animateWithDuration:0.14 delay:0.0
                                options:UIViewAnimationOptionCurveEaseOut |
                                        UIViewAnimationOptionBeginFromCurrentState
                             animations:^{
                clone.alpha = 0.0;
            } completion:^(BOOL finished) {
                teardown();
            }];
        } else {
            teardown();
        }
    };
    // 硬兜底：动画 completion 被打断/暂停时也必须撤过渡窗并回调，
    // 否则恢复保活客体时桌面永远不藏，第二次点应用像没进去。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)((opening ? 0.85 : 0.6) * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), finish);
    if (fadeStyle) {
        UIView *snap = [clone viewWithTag:3001];
        UIView *icon = [clone viewWithTag:3002];
        if (snap != nil) {
            snap.frame = clone.bounds;
            snap.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                UIViewAutoresizingFlexibleHeight;
            snap.alpha = 1.0;
        }
        // 淡入淡出只淡快照/底色，不显图标：有快照藏图标层，
        // 无快照海报的图标/名称/玻璃也藏，只留图标平均色底色交叉淡。
        if (icon != nil) {
            icon.hidden = YES;
            if (snap == nil &&
                [icon isKindOfClass:[UIImageView class]]) {
                clone.backgroundColor = LCNPAverageColorForImage(
                    [(UIImageView *)icon image]);
            }
        }
        [clone viewWithTag:3003].hidden = YES;
        [clone viewWithTag:3004].hidden = YES;
        clone.layer.shadowOpacity = 0.0;
        clone.layer.shadowPath = nil;
        clone.alpha = opening ? 0.0 : 1.0;
        [clone layoutIfNeeded];
        [CATransaction flush];
        // 打开：快照淡入盖桌面/切换卡；回桌面：快照淡出露桌面。
        // 约 0.30 秒交叉过渡
        // 自动叠加；横屏 frame 用场景坐标，不改方向。
        [UIView animateWithDuration:0.30 delay:0.0
                            options:UIViewAnimationOptionCurveEaseInOut |
                                    UIViewAnimationOptionBeginFromCurrentState
                         animations:^{
            clone.alpha = opening ? 1.0 : 0.0;
        } completion:^(BOOL finished) {
            finish();
        }];
        return;
    }
    // 打开分两条路径：
    // 1) 切换器大卡展开（fromFrame 宽高接近卡面）→ 内容连续放大，无图标淡出
    // 2) 桌面图标打开（fromFrame 较小）→ 图标淡出 + 快照揭示（原 C 效果）
    UIView *snapshotView = [clone viewWithTag:3001];
    UIView *iconView = [clone viewWithTag:3002];
    LCNPOpenEffectParams openParams = LCNPOpenEffectParamsCurrent();
    // 卡面判定：宽度超过屏宽 40% 视为切换器点卡，走原生卡展开。
    CGFloat screenW = CGRectGetWidth(toFrame);
    BOOL fromSwitcherCard = opening &&
        CGRectGetWidth(fromFrame) > screenW * 0.40;

    if (opening) {
        if (fromSwitcherCard) {
            // 原生切换器：卡片内容（快照）贴满，直接可见，无图标层。
            if (iconView != nil) iconView.alpha = 0.0;
            if (snapshotView != nil) {
                snapshotView.frame = clone.bounds;
                snapshotView.autoresizingMask =
                    UIViewAutoresizingFlexibleWidth |
                    UIViewAutoresizingFlexibleHeight;
                snapshotView.alpha = 1.0;
            } else {
                [clone viewWithTag:3004].alpha = 0.35;
                [clone viewWithTag:3003].alpha = 0.0;
            }
            // 去掉阴影，避免大卡展开时阴影拖影。
            clone.layer.shadowOpacity = 0.0;
            clone.layer.shadowPath = nil;
        } else {
            // 图标打开：图标居中小尺寸淡出，快照贴满窗口长大。
            CGFloat iconSide = MIN(CGRectGetWidth(fromFrame), 72.0);
            iconView.frame = CGRectMake(
                (CGRectGetWidth(clone.bounds) - iconSide) / 2.0,
                (CGRectGetHeight(clone.bounds) - iconSide) / 2.0,
                iconSide, iconSide);
            iconView.autoresizingMask =
                UIViewAutoresizingFlexibleLeftMargin |
                UIViewAutoresizingFlexibleRightMargin |
                UIViewAutoresizingFlexibleTopMargin |
                UIViewAutoresizingFlexibleBottomMargin;
            iconView.layer.cornerRadius = iconSide * 0.225;
            iconView.layer.cornerCurve = kCACornerCurveContinuous;
            iconView.clipsToBounds = YES;
            iconView.alpha = 1.0;
            if (snapshotView != nil) {
                snapshotView.frame = clone.bounds;
                snapshotView.autoresizingMask =
                    UIViewAutoresizingFlexibleWidth |
                    UIViewAutoresizingFlexibleHeight;
                snapshotView.alpha = 0.0;
            } else {
                [clone viewWithTag:3004].alpha = 0.0;
                [clone viewWithTag:3003].alpha = 0.0;
                clone.backgroundColor = LCNPAverageColorForImage(
                    [(UIImageView *)iconView image]);
            }
        }
    }
    if (!opening) {
        CGFloat endRadius = 13.2;
        CABasicAnimation *shadowAnim =
            [CABasicAnimation animationWithKeyPath:@"shadowPath"];
        shadowAnim.fromValue = (__bridge id)clone.layer.shadowPath;
        shadowAnim.toValue = (__bridge id)[UIBezierPath
            bezierPathWithRoundedRect:CGRectMake(0, 0,
                CGRectGetWidth(toFrame), CGRectGetHeight(toFrame))
                         cornerRadius:endRadius].CGPath;
        shadowAnim.duration = 0.38;
        shadowAnim.timingFunction = [CAMediaTimingFunction
            functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
        clone.layer.shadowPath = (__bridge CGPathRef)shadowAnim.toValue;
        [clone.layer addAnimation:shadowAnim forKey:@"lcnpShadowPath"];
    }
    if (opening) {
        // 圆角与 frame 同程弹簧，贴近原生连续变形。
        [clone layoutIfNeeded];
        [CATransaction flush];
        CASpringAnimation *radiusAnim =
            [CASpringAnimation animationWithKeyPath:@"cornerRadius"];
        radiusAnim.fromValue = @(clone.layer.cornerRadius);
        radiusAnim.toValue = @0.0;
        radiusAnim.mass = 1.0;
        CGFloat omega = 2.0 * M_PI / openParams.duration;
        radiusAnim.stiffness = omega * omega;
        radiusAnim.damping = 2.0 * openParams.damping * omega;
        radiusAnim.initialVelocity = fromSwitcherCard ? 0.15 : 0.0;
        radiusAnim.duration = radiusAnim.settlingDuration;
        clone.layer.cornerRadius = 0.0;
        [clone.layer addAnimation:radiusAnim
                           forKey:@"lcnpLaunchCornerRadius"];

        if (!fromSwitcherCard) {
            // 仅图标打开路径：快照淡入、图标淡出放大。
            [UIView animateWithDuration:openParams.iconFadeDuration
                                  delay:openParams.iconFadeDelay
                                options:UIViewAnimationOptionCurveEaseOut |
                                        UIViewAnimationOptionBeginFromCurrentState
                             animations:^{
                snapshotView.alpha = 1.0;
            } completion:nil];
            [UIView animateWithDuration:openParams.iconFadeDuration
                                  delay:openParams.iconFadeDelay
                                options:UIViewAnimationOptionCurveEaseOut |
                                        UIViewAnimationOptionBeginFromCurrentState
                             animations:^{
                iconView.alpha = 0.0;
                iconView.transform = CGAffineTransformMakeScale(
                    openParams.iconScale, openParams.iconScale);
            } completion:nil];
        }

        [UIView animateWithDuration:openParams.duration
                              delay:0.0
             usingSpringWithDamping:openParams.damping
              initialSpringVelocity:openParams.velocity
                            options:UIViewAnimationOptionBeginFromCurrentState |
                                    UIViewAnimationOptionAllowUserInteraction
                         animations:^{
            clone.frame = toFrame;
            clone.transform = CGAffineTransformIdentity;
        } completion:^(BOOL finished) {
            finish();
        }];
    } else {
        // 收回：缩回目标框 + 圆角 + 淡出，时长略贴近原生。
        [UIView animateWithDuration:0.38 delay:0.0
             usingSpringWithDamping:0.90
              initialSpringVelocity:0.12
                            options:UIViewAnimationOptionBeginFromCurrentState |
                                    UIViewAnimationOptionAllowUserInteraction
                         animations:^{
            clone.frame = toFrame;
            clone.layer.cornerRadius = 13.2;
            clone.alpha = 0.0;
        } completion:^(BOOL finished) {
            finish();
        }];
    }
}

- (void)minimizeStateKeepingAlive:(LCNPGuestState *)state
                       generation:(NSUInteger)generation
                       completion:(void (^)(void))completion {
    UIView *guestView = state.guestView;
    BOOL minimizeAvailable = [self
        callPluginGuestDismissalSelector:@"minimizeWindow"
                      onViewController:state.guestViewController];
    if (!minimizeAvailable) {
        guestView.hidden = YES;
        state.hiddenFallback = YES;
        state.minimizedByPlugin = NO;
        [self restoreGuestViewAppearance:state];
        state.transitioning = NO;
        if (completion != nil) completion();
        return;
    }
    // LC minimizeWindow 自己还会缩放/淡出 0.3 秒，但此时插件桌面已同步
    // 盖在 LC 主窗口之上、快照克隆在桌面上收回，底下动画与原生列表
    // 全程看不见。先标记保活，轮询不误判前台。
    state.hiddenFallback = NO;
    state.minimizedByPlugin = YES;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(0.42 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf == nil || state.dismissGeneration != generation) {
            if (completion != nil) completion();
            return;
        }
        if (!guestView.hidden) {
            guestView.hidden = YES;
            state.hiddenFallback = YES;
            state.minimizedByPlugin = NO;
        }
        [strongSelf restoreGuestViewAppearance:state];
        state.transitioning = NO;
        if (completion != nil) completion();
    });
}

- (void)dismissStateToDesktop:(LCNPGuestState *)state {
    [self dismissStateToDesktop:state animated:NO completion:nil];
}

- (void)dismissStateToDesktop:(LCNPGuestState *)state
                   completion:(void (^)(void))completion {
    [self dismissStateToDesktop:state animated:YES completion:completion];
}

/// animated=YES：单击回应用页，快照在插件桌面上收回图标；
/// animated=NO：切换应用时只保活最小化，切换器/目标客体盖住过程。
- (void)dismissStateToDesktop:(LCNPGuestState *)state
                     animated:(BOOL)animated
                   completion:(void (^)(void))completion {
    UIView *guestView = state.guestView;
    [self captureSnapshotForState:state renderImage:NO];
    if (state.snapshotView == nil && state.snapshotImage == nil) {
        [self captureSnapshotForState:state renderImage:YES];
    }
    state.dismissGeneration += 1;
    NSUInteger generation = state.dismissGeneration;
    CGRect fromFrame = guestView != nil
        ? [guestView convertRect:guestView.bounds toView:nil]
        : [UIScreen mainScreen].bounds;
    if (CGRectIsEmpty(fromFrame)) {
        fromFrame = [UIScreen mainScreen].bounds;
    }
    CGRect targetFrame = [self targetFrameForState:state];
    if (!animated) {
        [self minimizeStateKeepingAlive:state
                             generation:generation
                             completion:completion];
        return;
    }
    // 顺序不能反：先同步露插件桌面并锁定，再最小化客体、播快照动画。
    // 旧顺序把桌面压到 LC 主窗口之下，客体一缩先露 LC 原生 App 列表，
    // 缩到中间才切插件桌面（视频 8.6 秒问题）。
    [[LCNPDesktopManager sharedManager] prepareDesktopForGuestReturn];
    __block BOOL minimizeFinished = NO;
    __block BOOL animationFinished = NO;
    void (^finishIfReady)(void) = ^{
        if (!minimizeFinished || !animationFinished) return;
        [self syncDesktopAfterGuestRemoval];
        if (completion != nil) completion();
    };
    [self minimizeStateKeepingAlive:state generation:generation completion:^{
        minimizeFinished = YES;
        finishIfReady();
    }];
    [self animateTransitionCloneForState:state
                               fromFrame:fromFrame
                                 toFrame:targetFrame
                            cornerRadius:28.0
                              completion:^{
        animationFinished = YES;
        finishIfReady();
    }];
}

- (BOOL)returnVisibleGuestToDesktop {
    return [self returnVisibleGuestToDesktopWithCompletion:nil];
}

- (BOOL)returnVisibleGuestToDesktopWithCompletion:
    (void (^)(void))completion {
    @try {
        [self dismissAppSwitcher];
        [self cleanupDeadStates];
        NSMutableArray<LCNPGuestState *> *visibleStates =
            [NSMutableArray array];
        for (LCNPGuestState *state in self.states) {
            if ([self isStateForegroundVisible:state]) {
                [visibleStates addObject:state];
            }
        }
        if (visibleStates.count == 0) {
            // 已有可见客体时不全窗递归发现：状态由创建钩子与
            // 轮询维护，递归扫全部窗口/视图堵在回桌面动画首帧。
            // 一份状态都没有时才发现兜底，防漏收未登记客体。
            for (UIViewController *viewController in
                 [self discoverGuestViewControllers]) {
                [self installStateForViewController:viewController];
            }
            [self cleanupDeadStates];
            for (LCNPGuestState *state in self.states) {
                if ([self isStateForegroundVisible:state]) {
                    [visibleStates addObject:state];
                }
            }
        }
        if (visibleStates.count == 0) return NO;
        self.pendingOrientationApp = nil;
        for (LCNPGuestState *state in visibleStates) {
            [self pauseVideoForState:state];
        }
        LCNPGuestState *topState = self.lastVisibleState != nil &&
            [visibleStates containsObject:self.lastVisibleState]
            ? self.lastVisibleState : visibleStates.firstObject;
        [self noteVisibleState:topState];
        // 动画开始前同步露插件桌面，全程只露桌面 + 快照收回图标。
        [[LCNPDesktopManager sharedManager] prepareDesktopForGuestReturn];

        __block NSUInteger remaining = visibleStates.count;
        __weak typeof(self) weakSelf = self;
        void (^oneFinished)(void) = ^{
            remaining -= 1;
            if (remaining > 0) return;
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (strongSelf == nil) return;
            if ([strongSelf hasVisibleGuestWindow]) {
                if ([strongSelf
                        returnVisibleGuestToDesktopWithCompletion:completion]) {
                    return;
                }
            }
            [[LCNPDesktopManager sharedManager] showDesktopFromFloatingBall];
            if (completion != nil) completion();
        };
        for (LCNPGuestState *state in visibleStates) {
            state.transitioning = YES;
            state.originalTransform = state.guestView.transform;
            state.originalCornerRadius = state.guestView.layer.cornerRadius;
            state.originalClipsToBounds = state.guestView.clipsToBounds;
            state.originalAlpha = state.guestView.alpha;
            // 只动画最上层客体，其余在桌面之下直接保活最小化。
            [self dismissStateToDesktop:state
                               animated:state == topState
                             completion:oneFinished];
        }
        return YES;
    } @catch (NSException *exception) {
        return NO;
    }
}

- (void)noteGuestLaunchForApp:(LCNPAppModel *)app {
    @try {
        LCNPGuestState *state = [self stateForApp:app];
        // 主动点开即清旧保活标记：恢复判定看真实 hidden/alpha/
        // superview，不靠标记；若恢复被拒走 launch URL，官方会把
        // 已最小化客体带回 LC 窗口，标记不清轮询会误判客体仍
        // 不可见，插件桌面一直盖住，第二次点开像根本没进去。
        if (state != nil) {
            state.minimizedByPlugin = NO;
            state.hiddenFallback = NO;
            if (app.folderName.length > 0) {
                state.folderName = app.folderName;
            }
        }
        NSDictionary *info = [LCNPEnv appInfoDictionaryForApp:app];
        BOOL classicLaunch = state == nil &&
            ([info[@"MultitaskSpecified"] integerValue] == 1 ||
             [info[@"classicMode"] boolValue]);
        if (classicLaunch) {
            // 经典/明确非多任务冷启动由客体自身驱动方向，
            // 先放开上一个多任务客体留下的插件限制。
            self.pendingOrientationApp = nil;
            [LCNPEnv releaseInterfaceOrientationRestriction];
        } else {
            self.pendingOrientationApp = app;
        }
        [self noteVisibleState:state];
    } @catch (NSException *exception) {
    }
}

- (void)clearMinimizedMarks {
    for (LCNPGuestState *state in self.states) {
        state.minimizedByPlugin = NO;
    }
}

#pragma mark 原生堆叠应用切换器

// 原生 iOS 上滑停留式切换器：桌面壁纸模糊变亮背景，约屏宽/屏高
// 72% 的大圆角卡居中左右重叠堆叠，邻卡露边，每卡上方小图标 +
// 应用名左对齐，底部不放图标排。横滑吸附切换、点卡进入、上滑卡关闭、点空白回
// 桌面。只列已打开/运行中的客体（含最小化保活），未打开的已安装
// 应用绝不进卡片；已安装列表仅用于给运行客体匹配图标/名称。
// 预览用客体快照（最小化前截、打开切换器时给前台客体补截，
// 轮询不定期截），没有快照用桌面绝不放图标海报。

- (BOOL)isStateOpenedForSwitcher:(LCNPGuestState *)state {
    @try {
        UIView *guestView = state.guestView;
        UIViewController *guestViewController = state.guestViewController;
        // DecoratedAppSceneViewController 只在应用启动时创建并挂进
        // LC 的窗口宿主视图；未打开应用没有客体视图。关闭/退出后
        // 视图会从宿主摘除，这类残留状态也不能再进切换器。
        if (guestView == nil || guestViewController == nil ||
            guestView.superview == nil) {
            return NO;
        }
        // 已发出真关闭（含原生标题栏关闭）：异步终止期间视图
        // 还在、甚至终止屏还几何可见，也绝不进切换器/竖列。
        if (state.closeRequested) return NO;
        id terminationRequested = LCNPValueForKeySafe(
            guestViewController, @"isAppTerminationRequested");
        if ([terminationRequested isKindOfClass:[NSNumber class]] &&
            [terminationRequested boolValue]) {
            return NO;
        }
        id appSceneViewController =
            LCNPCallObjectInstanceMethod(guestViewController, @"appSceneVC");
        if (appSceneViewController == nil) {
            appSceneViewController =
                LCNPValueForKeySafe(guestViewController, @"appSceneVC");
        }
        if (appSceneViewController != nil &&
            [appSceneViewController respondsToSelector:
                NSSelectorFromString(@"isAppRunning")]) {
            id running = LCNPValueForKeySafe(appSceneViewController,
                                             @"isAppRunning");
            if ([running isKindOfClass:[NSNumber class]] &&
                ![running boolValue] &&
                ![self isStateForegroundVisible:state]) {
                // 刚启动、进程号还没回填时客体在前台，上面已放行；
                // 非前台且进程已不在，就是已退出/已关闭，不留卡。
                return NO;
            }
        }
        return YES;
    } @catch (NSException *exception) {
        return NO;
    }
}

- (NSArray<LCNPGuestState *> *)orderedSwitcherStates {
    for (UIViewController *viewController in [self discoverGuestViewControllers]) {
        [self installStateForViewController:viewController];
    }
    [self cleanupDeadStates];
    NSMutableArray<LCNPGuestState *> *ordered = [NSMutableArray array];
    // 当前可见在前，上一个其次，其余按发现顺序；隐藏保活的也算运行中。
    // 数据源只有已打开客体状态，绝不拿全部已安装应用补卡。
    for (LCNPGuestState *candidate in @[self.lastVisibleState ?: [NSNull null],
                                        self.previousState ?: [NSNull null]]) {
        if ([candidate isKindOfClass:[LCNPGuestState class]] &&
            [self isStateOpenedForSwitcher:candidate] &&
            ![ordered containsObject:candidate]) {
            [ordered addObject:candidate];
        }
    }
    for (LCNPGuestState *state in self.states) {
        if ([self isStateOpenedForSwitcher:state] &&
            ![ordered containsObject:state]) {
            [ordered addObject:state];
        }
    }
    return ordered;
}

- (LCNPAppModel *)appForSwitcherState:(LCNPGuestState *)state {
    NSArray<LCNPAppModel *> *apps =
        [[LCNPDesktopManager sharedManager] installedAppsForSwitcherIconLookup];
    // 只找模型供显示/启动，绝不把配出的 folderName 写回客体身份：
    // 标题兜底配错时写回会让后续关闭/信号沿用错误身份。
    NSMutableArray<LCNPAppModel *> *strongMatches = [NSMutableArray array];
    for (LCNPAppModel *app in apps) {
        if ([self state:state matchesApp:app]) {
            [strongMatches addObject:app];
        }
    }
    if (strongMatches.count == 1) return strongMatches.firstObject;
    if (strongMatches.count > 1) {
        // 多个已装副本都对得上：优先容器 UUID / folderName
        // 精确一致的；仍分不清就返回 nil，调用方按原客体对象
        // 操作，不拿猜的模型去启动/关闭。
        for (LCNPAppModel *app in strongMatches) {
            if ((state.dataUUID.length > 0 &&
                 [state.dataUUID isEqualToString:app.dataUUID]) ||
                (state.folderName.length > 0 &&
                 [state.folderName isEqualToString:app.folderName])) {
                return app;
            }
        }
        return nil;
    }
    // 强标识对不上时再按标题兜底找图标（只用于显示/启动入口，
    // 关闭仍按原客体对象，不会关错应用）。同名已装应用不止一个
    // 时不猜，返回 nil。
    if (state.title.length > 0) {
        LCNPAppModel *titleMatch = nil;
        for (LCNPAppModel *app in apps) {
            if ([self state:state hasStrongConflictWithApp:app]) {
                continue;
            }
            if ([app.displayName isEqualToString:state.title] ||
                [app.folderName isEqualToString:state.title]) {
                if (titleMatch != nil) return nil;
                titleMatch = app;
            }
        }
        return titleMatch;
    }
    return nil;
}


#pragma mark - 多任务管理：切换卡样式

// 样式存插件 defaults（应用组 + standard 双写，与设置页
// 同一键）；默认原生堆叠，旧用户无存值即原生。
- (NSInteger)currentSwitcherCardStyle {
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

- (BOOL)presentAppSwitcher {
    @try {
        // 点卡放大退出中不重开，免得两套动画抢同一窗口；
        // 回桌面缩回的旧窗口直接藏掉，不盖住新切换器。
        if (self.switcherDismissing) return NO;
        if (self.switcherExitingWindow != nil) {
            self.switcherExitingWindow.hidden = YES;
            self.switcherExitingWindow = nil;
        }
        NSArray<LCNPGuestState *> *states = [self orderedSwitcherStates];
        if (states.count == 0) return NO;
        if (!self.switcherPresented) {
            // 切换器盖住当前应用：暂停它真正在播的视频，点卡
            // 切回才恢复；取消回桌面保持暂停。
            for (LCNPGuestState *state in states) {
                if ([self isStateForegroundVisible:state]) {
                    [self pauseVideoForState:state];
                }
            }
        }
        // 打开前给前台客体补一张最新活快照，卡片预览是真画面；
        // 不同步渲染成图堵切换卡入场首帧。
        for (LCNPGuestState *state in states) {
            if ([self isStateForegroundVisible:state]) {
                [self captureSnapshotForState:state renderImage:NO];
            }
        }
        LCNPGuestState *previouslySelected = nil;
        if (self.switcherPresented && self.switcherSelectedIndex >= 0 &&
            self.switcherSelectedIndex < (NSInteger)self.switcherStates.count) {
            previouslySelected =
                self.switcherStates[self.switcherSelectedIndex];
        }
        self.switcherStates = states;
        NSInteger selected = previouslySelected != nil
            ? (NSInteger)[states indexOfObject:previouslySelected]
            : NSNotFound;
        if (selected == NSNotFound) {
            selected = 0;
            for (NSInteger index = 0; index < (NSInteger)states.count; index++) {
                if ([self isStateForegroundVisible:states[index]]) {
                    selected = index;
                    break;
                }
            }
        }
        self.switcherSelectedIndex = MAX(0, MIN(selected,
                                                (NSInteger)states.count - 1));
        if (![self ensureSwitcherWindow]) return NO;
        if (!self.switcherPresented) self.switcherHasEntered = NO;
        self.switcherPresented = YES;
        self.switcherWindow.hidden = NO;
        [self buildAppSwitcherAnimated:YES];
        return YES;
    } @catch (NSException *exception) {
        return NO;
    }
}

- (NSArray<LCNPAppModel *> *)floatingDockRunningApps {
    @try {
        NSMutableArray<LCNPAppModel *> *apps = [NSMutableArray array];
        NSMutableSet<NSString *> *seen = [NSMutableSet set];
        for (LCNPGuestState *state in [self orderedSwitcherStates]) {
            LCNPAppModel *app = [self appForSwitcherState:state];
            if (app == nil) continue;
            NSString *key = app.folderName.length > 0 ? app.folderName
                : (app.bundleId ?: app.displayName ?: @"");
            if (key.length == 0 || [seen containsObject:key]) continue;
            [seen addObject:key];
            [apps addObject:app];
        }
        return apps;
    } @catch (NSException *exception) {
        return @[];
    }
}

- (void)activateFloatingDockApp:(LCNPAppModel *)app {
    if (app == nil) return;
    @try {
        [self dismissAppSwitcherImmediately];
        // 点当前已打开软件：留在该软件，只收竖列（竖列在悬浮球
        // 侧已收起），绝不走启动/最小化回桌面。判定看真实视图
        // 是否在前台，不看 minimizedByPlugin 等标记——标记残留时
        // isStateForegroundVisible 为假，旧逻辑会误走 launch，
        // 把当前客体最小化、桌面盖上来，看着像点它就回桌面。
        // 身份除强标识外再认标题/bundleId 宽松匹配：竖列模型是
        // 按标题兜底配出来的，容器 UUID 对不上时强标识会判不
        // 匹配，同样会误把当前客体当别人最小化掉。
        for (LCNPGuestState *state in [self orderedSwitcherStates]) {
            UIView *loadedView = state.guestViewController.isViewLoaded
                ? state.guestViewController.view : nil;
            BOOL reallyVisible =
                [self isGuestViewVisible:state.guestView] ||
                (loadedView != state.guestView &&
                 [self isGuestViewVisible:loadedView]);
            if (!reallyVisible) continue;
            [self updateIdentifiersForState:state];
            // 宽松匹配只在无强标识冲突时成立：当前可见的是同名/
            // 同 bundle 的另一容器时不许认成目标。
            BOOL sameApp = [self state:state matchesApp:app] ||
                [self state:state looselyMatchesApp:app];
            if (sameApp) {
                [self activateStateDirectly:state];
                return;
            }
        }
        // 点其他软件才切换，直接进不播打开动画；
        // 首页回桌面走 handleDockHomeTap。
        [[LCNPDesktopManager sharedManager]
            launchAppDirectlyFromSwitcherOrDock:app];
    } @catch (NSException *exception) {
    }
}

/// 外部关闭（竖列红叉/长按、上滑关卡）后同步切换卡：
/// switcherStates 是打开时的快照，不重建的话已关应用的卡
/// 还留在切换器里（红叉关了、卡没划掉）。按当前运行客体
/// 重新取序重建，选中卡还在就保持选中它，关的是最后一张
/// 就收切换器回桌面。竖列/红点一并同步，不等轮询。
- (void)refreshSwitcherAfterExternalClose {
    [[LCNPFloatingBallManager sharedManager]
        refreshFloatingBallVisibility];
    if (!self.switcherPresented) return;
    // 上滑关卡走原地飞走+邻卡滑入，关闭回调期间不整屏重建，
    // 否则飞走动画被打断、剩余卡闪一下重排。
    if (self.switcherInPlaceClosingState != nil) return;
    LCNPGuestState *selectedState = nil;
    if (self.switcherSelectedIndex >= 0 &&
        self.switcherSelectedIndex < (NSInteger)self.switcherStates.count) {
        selectedState = self.switcherStates[self.switcherSelectedIndex];
    }
    NSArray<LCNPGuestState *> *states = [self orderedSwitcherStates];
    // 已与当前卡完全一致（原地关卡后迟到的刷新回调）直接返回，
    // 不再重建整屏造成跳动。
    if (states.count == self.switcherStates.count &&
        states.count > 0) {
        BOOL identical = YES;
        for (NSUInteger i = 0; i < states.count; i++) {
            if (states[i] != self.switcherStates[i]) {
                identical = NO;
                break;
            }
        }
        if (identical) return;
    }
    if (states.count == 0) {
        [self dismissAppSwitcher];
        [[LCNPDesktopManager sharedManager] showDesktopFromFloatingBall];
        return;
    }
    self.switcherStates = states;
    NSUInteger keptIndex = selectedState != nil
        ? [states indexOfObject:selectedState] : NSNotFound;
    self.switcherSelectedIndex = keptIndex != NSNotFound
        ? (NSInteger)keptIndex
        : MAX(0, MIN(self.switcherSelectedIndex,
                     (NSInteger)states.count - 1));
    [self buildAppSwitcherAnimated:YES];
}

- (BOOL)closeFloatingDockApp:(LCNPAppModel *)app
                  completion:(void (^ _Nullable)(void))completion {
    if (app == nil) return NO;
    @try {
        NSArray<LCNPGuestState *> *states = [self orderedSwitcherStates];
        // 先强标识精确认，再宽松认：竖列模型按标题兜底配出时
        // bundleId/dataUUID 可能与客体对不上，matchesApp 会判不
        // 匹配，旧路 closeGuestForApp 找不到客体直接返回 NO，
        // 红叉/长按看着就没反应。宽松口径只在无强标识冲突时
        // 成立，且候选必须唯一：同名/同 bundle 多容器分不清时
        // 返回 NO 让用户去切换器按卡片关，绝不关错容器。
        NSMutableArray<LCNPGuestState *> *strong = [NSMutableArray array];
        for (LCNPGuestState *state in states) {
            if ([self state:state matchesApp:app]) {
                [strong addObject:state];
            }
        }
        LCNPGuestState *target = strong.count == 1
            ? strong.firstObject : nil;
        if (target == nil && strong.count == 0) {
            NSMutableArray<LCNPGuestState *> *loose =
                [NSMutableArray array];
            for (LCNPGuestState *state in states) {
                [self updateIdentifiersForState:state];
                if ([self state:state looselyMatchesApp:app]) {
                    [loose addObject:state];
                }
            }
            if (loose.count == 1) target = loose.firstObject;
        }
        if (target == nil) {
            // 没认准客体不关，但切换卡可能已是过期快照，
            // 同步一次把已不在运行的卡划掉。
            [self refreshSwitcherAfterExternalClose];
            return NO;
        }
        // 关完先同步切换卡划掉对应卡，再回调竖列刷新列表；
        // 隐藏兜底也回调如实显示仍在运行。
        __weak typeof(self) weakSelf = self;
        BOOL closed = [self closeGuestState:target
                                  iconFrame:CGRectZero
                       notifyHiddenFallback:YES
                                 completion:^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            [strongSelf refreshSwitcherAfterExternalClose];
            if (completion != nil) completion();
        }];
        if (!closed) {
            // closeWindow 不可用没关掉：卡如实保留，只同步
            // 一次过期快照，不假装已划掉。
            [self refreshSwitcherAfterExternalClose];
        }
        return closed;
    } @catch (NSException *exception) {
        return NO;
    }
}

- (BOOL)closeAllGuestsAndReturnDesktop {
    @try {
        for (UIViewController *viewController in
             [self discoverGuestViewControllers]) {
            [self installStateForViewController:viewController];
        }
        [self cleanupDeadStates];
        NSArray<LCNPGuestState *> *states = [self.states copy];
        [self dismissAppSwitcher];
        if (states.count == 0) return NO;
        // 桌面先同步盖住 LC 主窗口，客体在底下逐个真关闭，
        // 全程不露 LC 原生列表。
        [[LCNPDesktopManager sharedManager] prepareDesktopForGuestReturn];
        BOOL anyClosed = NO;
        BOOL anyVisible = NO;
        for (LCNPGuestState *state in states) {
            if ([self isStateForegroundVisible:state]) anyVisible = YES;
            state.transitioning = NO;
            state.dismissGeneration += 1;
            state.closeRequested = YES;
            BOOL closed = [self
                callPluginGuestDismissalSelector:@"closeWindow"
                              onViewController:state.guestViewController];
            if (closed) anyClosed = YES;
            if (!closed) {
                // closeWindow 不可用时藏掉兜底，不假装已真关闭进程。
                state.closeRequested = NO;
                state.guestView.hidden = YES;
                state.hiddenFallback = YES;
                state.minimizedByPlugin = NO;
            } else {
                [self.states removeObject:state];
                [self verifyGuestClosed:state retried:NO];
            }
            [self restoreGuestViewAppearance:state];
        }
        self.lastVisibleState = nil;
        self.previousState = nil;
        [[LCNPDesktopManager sharedManager] showDesktopFromFloatingBall];
        // 返回值如实：至少一个真发出 closeWindow、或确有可见
        // 客体被收起才算关了；全是死状态/只隐藏兜底返回 NO。
        return anyClosed || anyVisible;
    } @catch (NSException *exception) {
        return NO;
    }
}

// 同步摘掉切换器状态、把窗口交回调用方做退出动画。代次号
// 自增：之前排队的点卡放大 completion 见代次变了就放弃激活，
// 外部中途 dismiss 不会被旧动画把应用又拉起来。
- (UIWindow *)detachSwitcherWindow {
    UIWindow *window = self.switcherWindow;
    self.switcherPresented = NO;
    self.switcherDismissing = NO;
    self.switcherHasEntered = NO;
    self.switcherDismissGeneration += 1;
    self.switcherWindow = nil;
    self.switcherRootViewController = nil;
    self.switcherScrollView = nil;
    self.switcherBackdropView = nil;
    self.switcherPanningCard = nil;
    self.switcherStates = nil;
    return window;
}

- (void)dismissAppSwitcher {
    if (self.switcherExitingWindow != nil) {
        self.switcherExitingWindow.hidden = YES;
        self.switcherExitingWindow = nil;
    }
    if (!self.switcherPresented && self.switcherWindow == nil) return;
    UIWindow *window = [self detachSwitcherWindow];
    if (window != nil && !UIAccessibilityIsReduceMotionEnabled()) {
        [UIView animateWithDuration:0.22 animations:^{
            window.alpha = 0.0;
        } completion:^(BOOL finished) {
            window.hidden = YES;
        }];
    } else {
        window.hidden = YES;
    }
}

/// 点卡/竖列直接进应用：切换卡当场撤掉，不淡出、不放大，
/// 目标应用立刻露出来，不再等一段退出动画。
- (void)dismissAppSwitcherImmediately {
    if (self.switcherExitingWindow != nil) {
        [self.switcherExitingWindow.layer removeAllAnimations];
        self.switcherExitingWindow.hidden = YES;
        self.switcherExitingWindow = nil;
    }
    if (!self.switcherPresented && self.switcherWindow == nil) return;
    UIWindow *window = [self detachSwitcherWindow];
    [window.layer removeAllAnimations];
    window.hidden = YES;
}

// 滑动跟手连续插值：按卡距屏幕中心（以步距为单位）的距离
// 平滑算 scale/alpha/下沉/zPosition，不再只有选中/非选中
// 两档。scroll 回调里只做这点算术，不查状态、不截快照。
// 中心 1.0/1.0，邻卡（距 1）按 fx 参数（scaleDrop 0.035→
// 0.965、alphaDrop 0.10→0.90、下沉 yDrop 6），更远再叠
// far 档；近中心段用 smoothstep，
// 拖动过半时两卡此消彼长、层级在中点连续交接。
- (void)layoutSwitcherCards {
    UIScrollView *scroll = self.switcherScrollView;
    if (scroll == nil || self.switcherCardStride <= 0 ||
        self.switcherDismissing) {
        return;
    }
    CGFloat centerIndex = scroll.contentOffset.x / self.switcherCardStride;
    // 切换卡滑动：邻卡缩放/变淡/下沉逐帧连续插值。
    LCNPSwitcherEffectParams fx = LCNPSwitcherEffectParamsCurrent();
    CGFloat farAlpha = 1.0 - fx.alphaDrop - fx.farAlphaDrop;
    for (UIView *card in scroll.subviews) {
        if (![card.layer.name isEqualToString:@"LCNPSwitcherCard"]) continue;
        if (card == self.switcherPanningCard) continue;
        CGFloat signedDistance = (CGFloat)card.tag - centerIndex;
        CGFloat distance = fabs(signedDistance);
        if (self.switcherCardStyle == 1) {
            // 平铺展开原排布：卡不重叠平铺，邻卡只轻微
            // 缩小变淡、不下沉（大哥定：平铺不用改）。
            CGFloat nearFlat = MIN(distance, 1.0);
            CGFloat smoothFlat = nearFlat * nearFlat * (3.0 - 2.0 * nearFlat);
            CGFloat farFlat = MAX(0.0, MIN(distance - 1.0, 1.0));
            CGFloat scaleFlat = 1.0 - 0.06 * smoothFlat - 0.03 * farFlat;
            card.alpha = 1.0 - 0.22 * smoothFlat - 0.10 * farFlat;
            card.transform = CGAffineTransformMakeScale(scaleFlat, scaleFlat);
            card.layer.zPosition = 100.0 - MIN(distance, 3.0) * 10.0;
            continue;
        }
        if (distance > 2.5 && card.alpha <= farAlpha + 0.01) continue;
        CGFloat near = MIN(distance, 1.0);
        CGFloat smooth = near * near * (3.0 - 2.0 * near);
        CGFloat far = MAX(0.0, MIN(distance - 1.0, 1.0));
        CGFloat scale = 1.0 - fx.scaleDrop * smooth - fx.farScaleDrop * far;
        card.alpha = 1.0 - fx.alphaDrop * smooth - fx.farAlphaDrop * far;
        CGAffineTransform transform = CGAffineTransformMakeScale(scale, scale);
        card.transform = CGAffineTransformConcat(transform,
            CGAffineTransformMakeTranslation(
                0.0, fx.yDrop * smooth + fx.farYDrop * far));
        card.layer.zPosition = 100.0 - MIN(distance, 3.0) * 10.0;
    }
}

- (BOOL)ensureSwitcherWindow {
    UIWindowScene *scene = [LCNPEnv foregroundWindowScene];
    if (scene == nil) return NO;
    if (self.switcherWindow != nil) {
        if (self.switcherWindow.windowScene != scene) {
            self.switcherWindow.windowScene = scene;
        }
        self.switcherWindow.frame = scene.coordinateSpace.bounds;
        self.switcherWindow.alpha = 1.0;
        if ([self.switcherRootViewController isKindOfClass:
                [LCNPSwitcherRootViewController class]]) {
            [(LCNPSwitcherRootViewController *)self.switcherRootViewController
                setHideHomeIndicator:YES];
        }
        return YES;
    }
    UIWindow *window = [[UIWindow alloc] initWithWindowScene:scene];
    LCNPApplyAppearanceModeToWindow(window);
    window.frame = scene.coordinateSpace.bounds;
    // 盖住客体与桌面，但在悬浮球（StatusBar+2）之下，球手势仍可达。
    window.windowLevel = UIWindowLevelStatusBar + 1.0;
    window.backgroundColor = [UIColor clearColor];
    LCNPSwitcherRootViewController *root =
        [[LCNPSwitcherRootViewController alloc] init];
    root.view.backgroundColor = [UIColor clearColor];
    root.hideHomeIndicator = YES;
    __weak typeof(self) weakSelf = self;
    root.onSizeChange = ^(CGSize size) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf == nil || !strongSelf.switcherPresented ||
            strongSelf.switcherDismissing) {
            return;
        }
        strongSelf.switcherWindow.frame =
            strongSelf.switcherWindow.windowScene.coordinateSpace.bounds;
        [strongSelf buildAppSwitcherAnimated:NO];
    };
    window.rootViewController = root;
    self.switcherWindow = window;
    self.switcherRootViewController = root;
    window.hidden = NO;
    return YES;
}

- (UIImage *)iconForSwitcherState:(LCNPGuestState *)state
                              app:(LCNPAppModel *)app {
    // 与桌面同源：同一模型、同一缓存、同一加载路径。
    UIImage *icon = [app cachedIconImage] ?: [app iconImage];
    if (icon != nil) return icon;
    LCNPAppModel *placeholder = [[LCNPAppModel alloc] init];
    return [placeholder placeholderIconImage];
}

- (UIImage *)switcherWallpaperImage {
    static UIImage *cachedImage = nil;
    static NSData *cachedData = nil;
    @try {
        NSData *data = [LCNPSettings customWallpaperData];
        if (data.length == 0 || data.length > 16 * 1024 * 1024) {
            cachedImage = nil;
            cachedData = nil;
            return nil;
        }
        // 按数据本体精确比对，不只 length+hash：哈希碰撞或
        // hash 只取部分内容时换壁纸不能仍显旧图。
        if (cachedImage != nil && [cachedData isEqualToData:data]) {
            return cachedImage;
        }
        UIImage *image = [LCNPSettings wallpaperImageFromData:data
                                                  maxLongEdge:1024.0];
        // 切换卡背景强模糊，只用第一帧，不陪桌面一起动省电。
        if (image.images.count > 1) image = image.images.firstObject;
        if (image == nil || image.size.width <= 0 ||
            image.size.height <= 0) {
            return nil;
        }
        cachedImage = image;
        cachedData = [data copy];
        return image;
    } @catch (NSException *exception) {
        return nil;
    }
}

- (UIView *)switcherPreviewForState:(LCNPGuestState *)state
                                app:(LCNPAppModel *)app
                              frame:(CGRect)frame {
    UIView *preview = [[UIView alloc] initWithFrame:frame];
    preview.layer.cornerRadius =
        MIN(40.0, MAX(30.0, CGRectGetWidth(frame) * 0.13));
    preview.layer.cornerCurve = kCACornerCurveContinuous;
    preview.clipsToBounds = NO;
    preview.userInteractionEnabled = NO;
    preview.layer.borderWidth = 0.5;
    preview.layer.borderColor =
        [UIColor colorWithWhite:1.0 alpha:0.35].CGColor;
    UIView *clip = [[UIView alloc] initWithFrame:preview.bounds];
    clip.layer.cornerRadius = preview.layer.cornerRadius;
    clip.layer.cornerCurve = kCACornerCurveContinuous;
    clip.clipsToBounds = YES;
    clip.userInteractionEnabled = NO;
    clip.backgroundColor = [UIColor colorWithWhite:0.08 alpha:1.0];
    [preview addSubview:clip];
    // 真实预览：优先活快照视图（前台现截/最小化前留存），
    // 其次真快照图。绝不放图标海报。
    UIView *live = nil;
    if ([self isStateForegroundVisible:state] &&
        state.guestView != nil) {
        live = [state.guestView snapshotViewAfterScreenUpdates:NO];
        if (live != nil) state.snapshotView = live;
    }
    if (live == nil) live = state.snapshotView;
    if (live != nil && !CGRectIsEmpty(live.bounds)) {
        [live removeFromSuperview];
        if (self.switcherCardStyle == 1) {
            // 平铺展开原样：整屏等比缩放（fit）居中，不改。
            CGFloat scale = MIN(CGRectGetWidth(frame) / CGRectGetWidth(live.bounds),
                                CGRectGetHeight(frame) / CGRectGetHeight(live.bounds));
            live.transform = CGAffineTransformMakeScale(scale, scale);
            live.center = CGPointMake(CGRectGetWidth(frame) / 2.0,
                                      CGRectGetHeight(frame) / 2.0);
        } else {
            // 原生堆叠铺满裁切（aspectFill）：横竖同一 scale
            // 保持原始比例，绝不拉伸变形；比例不一致时顶部
            // 对齐、横向居中，溢出由 clip 圆角裁掉，无黑边。
            CGFloat scale = MAX(CGRectGetWidth(frame) / CGRectGetWidth(live.bounds),
                                CGRectGetHeight(frame) / CGRectGetHeight(live.bounds));
            live.transform = CGAffineTransformMakeScale(scale, scale);
            live.center = CGPointMake(CGRectGetWidth(frame) / 2.0,
                                      CGRectGetHeight(live.bounds) * scale / 2.0);
        }
        live.userInteractionEnabled = NO;
        [clip addSubview:live];
        return preview;
    }
    UIImage *snapshot = state.snapshotImage;
    if (snapshot != nil && ![self snapshotImageLooksBlank:snapshot] &&
        snapshot.size.width > 0 && snapshot.size.height > 0) {
        UIImageView *imageView = [[UIImageView alloc] initWithImage:snapshot];
        if (self.switcherCardStyle == 1) {
            // 平铺展开原样：AspectFit 完整显示，不改。
            imageView.frame = clip.bounds;
            imageView.contentMode = UIViewContentModeScaleAspectFit;
        } else {
            // 原生堆叠同活快照口径：均匀 scale 铺满、顶部
            // 对齐横向居中裁切，AspectFill 不拉伸变形。
            CGFloat scale = MAX(CGRectGetWidth(frame) / snapshot.size.width,
                                CGRectGetHeight(frame) / snapshot.size.height);
            CGFloat fillWidth = snapshot.size.width * scale;
            CGFloat fillHeight = snapshot.size.height * scale;
            imageView.frame = CGRectMake((CGRectGetWidth(frame) - fillWidth) / 2.0,
                                         0.0, fillWidth, fillHeight);
            imageView.contentMode = UIViewContentModeScaleAspectFill;
            imageView.clipsToBounds = YES;
        }
        [clip addSubview:imageView];
    }
    return preview;
}

- (void)buildAppSwitcherAnimated:(BOOL)animated {
    // 点卡放大退出中不重建，免得延迟刷新把放大动画打回原形。
    if (self.switcherDismissing) return;
    UIView *rootView = self.switcherRootViewController.view;
    if (rootView == nil || self.switcherWindow == nil) return;
    for (UIView *subview in [rootView.subviews copy]) {
        [subview removeFromSuperview];
    }
    for (UIGestureRecognizer *gesture in [rootView.gestureRecognizers copy]) {
        if ([gesture.name isEqualToString:@"LCNPSwitcherBackdropTap"]) {
            [rootView removeGestureRecognizer:gesture];
        }
    }
    self.switcherScrollView = nil;
    CGRect bounds = self.switcherWindow.bounds;
    rootView.frame = bounds;
    CGFloat width = CGRectGetWidth(bounds);
    CGFloat height = CGRectGetHeight(bounds);
    BOOL landscape = width > height;
    NSUInteger count = self.switcherStates.count;
    if (count > 0) {
        self.switcherSelectedIndex = MAX(0, MIN(self.switcherSelectedIndex,
                                                (NSInteger)count - 1));
    }

    // 背景：插件桌面壁纸本身强模糊（自定义壁纸优先，没有就用桌面
    // 同款渐变），色彩透出来；照原生上滑停留时壁纸虚化的样子。
    // 壁纸+模糊+压暗装进一个容器，入场/退出只渐变它这一层
    // alpha，卡片走自己的升起/缩回，不再整窗一起淡。
    UIView *backdropContainer = [[UIView alloc] initWithFrame:bounds];
    backdropContainer.userInteractionEnabled = NO;
    backdropContainer.autoresizingMask =
        UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [rootView addSubview:backdropContainer];
    self.switcherBackdropView = backdropContainer;
    UIImage *wallpaper = [self switcherWallpaperImage];
    if (wallpaper != nil) {
        UIImageView *wallpaperView =
            [[UIImageView alloc] initWithImage:wallpaper];
        wallpaperView.frame = CGRectInset(bounds, -24.0, -24.0);
        wallpaperView.contentMode = UIViewContentModeScaleAspectFill;
        wallpaperView.clipsToBounds = YES;
        wallpaperView.userInteractionEnabled = NO;
        [backdropContainer addSubview:wallpaperView];
    } else {
        UIView *gradientView = [[UIView alloc] initWithFrame:bounds];
        gradientView.userInteractionEnabled = NO;
        CAGradientLayer *gradient = [CAGradientLayer layer];
        gradient.frame = bounds;
        // 无相册图时跟桌面同款：已选主题用主题色，未选默认渐变。
        NSArray<UIColor *> *themeColors =
            [LCNPSettings selectedWallpaperThemeColors];
        if (themeColors.count > 0) {
            NSMutableArray *cgColors = [NSMutableArray array];
            for (UIColor *color in themeColors) {
                [cgColors addObject:(id)color.CGColor];
            }
            gradient.colors = cgColors;
        } else {
            gradient.colors = @[
                (id)[UIColor colorWithRed:0.08 green:0.10 blue:0.34
                                    alpha:1.0].CGColor,
                (id)[UIColor colorWithRed:0.24 green:0.16 blue:0.52
                                    alpha:1.0].CGColor,
                (id)[UIColor colorWithRed:0.04 green:0.42 blue:0.54
                                    alpha:1.0].CGColor,
            ];
        }
        gradient.locations = @[@0.0, @0.55, @1.0];
        gradient.startPoint = CGPointMake(0.0, 0.0);
        gradient.endPoint = CGPointMake(1.0, 1.0);
        [gradientView.layer addSublayer:gradient];
        [backdropContainer addSubview:gradientView];
    }
    // 切换卡背景：壁纸强模糊后压暗成深蓝灰，卡片更突出。
    // 口径注明：切换器背景/卡片圆角是原生切换器观感的有意
    // 例外，不套全局玻璃/圆角风格（参数不改）；设置文案
    // 「全局玻璃」范围以桌面与插件界面为准。
    UIVisualEffectView *backdrop = [[UIVisualEffectView alloc]
        initWithEffect:[UIBlurEffect
            effectWithStyle:UIBlurEffectStyleSystemThinMaterialDark]];
    backdrop.frame = bounds;
    backdrop.autoresizingMask =
        UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    backdrop.userInteractionEnabled = NO;
    [backdropContainer addSubview:backdrop];
    UIView *brighten = [[UIView alloc] initWithFrame:bounds];
    brighten.userInteractionEnabled = NO;
    brighten.backgroundColor =
        [UIColor colorWithRed:0.03 green:0.05 blue:0.10 alpha:0.38];
    [backdropContainer addSubview:brighten];
    UITapGestureRecognizer *backdropTap = [[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(handleSwitcherBackdropTap)];
    backdropTap.delegate = self;
    backdropTap.name = @"LCNPSwitcherBackdropTap";
    [rootView addGestureRecognizer:backdropTap];

    // 原生比例：卡约屏宽 72%、屏高 72%，整卡屏幕居中（旧版近全高
    // 太大）；图标+名称在卡上方，底部不放图标排。
    // 切换卡样式：0 原生堆叠（参数一字不改）/ 1 平铺展开。
    // 两套共用数据与点卡展开、上滑关闭逻辑。
    self.switcherCardStyle = [self currentSwitcherCardStyle];
    CGFloat cardWidth = landscape
        ? MIN(width * 0.52, height * 1.05)
        : width * 0.76;
    // 预览本体正好屏宽/屏高 72%（等比铺满裁切、无黑边不变形），
    // 上方 36pt 是图标+名称行，整组居中。
    CGFloat cardHeight = landscape ? height * 0.82
                                   : 36.0 + height * 0.76;
    CGFloat stride = cardWidth * 0.82;
    if (self.switcherCardStyle == 1) {
        // 平铺原小卡：卡缩小留间隙平铺排布，步距=卡宽+间隙
        // 不重叠（大哥定：平铺不用改，恢复原尺寸）。
        cardWidth = landscape ? MIN(width * 0.40, height * 0.95)
                              : width * 0.62;
        cardHeight = landscape ? height * 0.78
                               : 36.0 + height * 0.62;
        stride = cardWidth + 16.0;
    }
    CGFloat cardTop = (height - cardHeight) / 2.0;
    // 步距小于卡宽形成左右重叠堆叠，邻卡只露边和上方标题。
    self.switcherCardStride = stride;

    UIScrollView *scroll = [[UIScrollView alloc] initWithFrame:bounds];
    scroll.delegate = self;
    scroll.showsHorizontalScrollIndicator = NO;
    scroll.showsVerticalScrollIndicator = NO;
    // 竖直方向只归卡片上滑关闭：滚动视图不竖弹、不抢竖滑，
    // 免得第一次上滑被滚动视图吞掉只回弹、第二次才关。
    scroll.alwaysBounceVertical = NO;
    // 不锁方向、不延迟触摸：横滑点下即跟手，方向锁与触摸
    // 延迟都会让起手顿一下。竖滑归卡片 pan 按方向分工。
    scroll.directionalLockEnabled = NO;
    scroll.delaysContentTouches = NO;
    scroll.canCancelContentTouches = YES;
    // 减速档照原生堆叠；停点在 willEndDragging 里
    // 封顶滑行张数再吸附居中。
    scroll.decelerationRate =
        LCNPSwitcherEffectParamsCurrent().decelerationRate;
    scroll.backgroundColor = [UIColor clearColor];
    scroll.contentSize = CGSizeMake(
        width + stride * MAX((NSInteger)0, (NSInteger)count - 1), height);
    [rootView addSubview:scroll];
    self.switcherScrollView = scroll;

    for (NSUInteger index = 0; index < count; index++) {
        CGFloat centerX = width / 2.0 + index * stride;
        UIView *card = [self addSwitcherCardAtIndex:index
                                             center:CGPointMake(
                                                 centerX,
                                                 cardTop + cardHeight / 2.0)
                                               size:CGSizeMake(cardWidth,
                                                               cardHeight)
                                             scroll:scroll];
        // 当前卡最前，越远的邻卡越靠后，左右都形成堆叠。
        card.layer.zPosition =
            100.0 - fabs((CGFloat)index -
                         (CGFloat)self.switcherSelectedIndex) * 10.0;
    }
    [scroll setContentOffset:CGPointMake(
        self.switcherSelectedIndex * stride, 0.0) animated:NO];

    [self refreshSwitcherSelectionAnimated:NO];
    rootView.alpha = 1.0;
    if (animated && !UIAccessibilityIsReduceMotionEnabled()) {
        // 首次入场：卡从下方 64pt、0.92 缩放弹簧升起居中，
        // 背景模糊层 alpha 0→1 单独渐变（0.30s），两者错开
        // 节奏。关卡后重建只做轻微回弹（0.985/下沉 10、
        // 背景不重淡），免得每关一张整屏闪一次。
        BOOL firstEntry = !self.switcherHasEntered;
        backdropContainer.alpha = firstEntry ? 0.0 : 1.0;
        scroll.transform = CGAffineTransformConcat(
            CGAffineTransformMakeScale(firstEntry ? 0.92 : 0.985,
                                       firstEntry ? 0.92 : 0.985),
            CGAffineTransformMakeTranslation(0.0, firstEntry ? 64.0 : 10.0));
        if (firstEntry) {
            [UIView animateWithDuration:0.30 delay:0
                                options:UIViewAnimationOptionCurveEaseOut |
                                        UIViewAnimationOptionAllowUserInteraction
                             animations:^{
                backdropContainer.alpha = 1.0;
            } completion:nil];
        }
        [UIView animateWithDuration:firstEntry ? 0.45 : 0.28 delay:0
             usingSpringWithDamping:firstEntry ? 0.86 : 0.90
              initialSpringVelocity:firstEntry ? 0.35 : 0.2
                            options:UIViewAnimationOptionBeginFromCurrentState |
                                    UIViewAnimationOptionAllowUserInteraction
                         animations:^{
            scroll.transform = CGAffineTransformIdentity;
        } completion:nil];
    } else {
        backdropContainer.alpha = 1.0;
        scroll.transform = CGAffineTransformIdentity;
    }
    self.switcherHasEntered = YES;
}

- (UIView *)addSwitcherCardAtIndex:(NSUInteger)index
                            center:(CGPoint)center
                              size:(CGSize)size
                            scroll:(UIScrollView *)scroll {
    LCNPGuestState *state = self.switcherStates[index];
    LCNPAppModel *app = [self appForSwitcherState:state];
    UIView *card = [[UIView alloc]
        initWithFrame:CGRectMake(center.x - size.width / 2.0,
                                 center.y - size.height / 2.0,
                                 size.width, size.height)];
    card.tag = (NSInteger)index;
    card.layer.name = @"LCNPSwitcherCard";
    card.backgroundColor = [UIColor clearColor];
    NSString *name = app.effectiveDisplayName.length > 0
        ? app.effectiveDisplayName
        : (state.title.length > 0 ? state.title : @"应用");
    card.isAccessibilityElement = YES;
    card.accessibilityTraits = UIAccessibilityTraitButton;
    card.accessibilityLabel = name;
    card.accessibilityHint = @"点按进入，上滑关闭";

    // 顶部图标 + 名称（原生切换器式）。
    UIImageView *icon = [[UIImageView alloc]
        initWithImage:[self iconForSwitcherState:state app:app]];
    icon.frame = CGRectMake(2.0, 0.0, 26.0, 26.0);
    icon.layer.cornerRadius = 6.0;
    icon.layer.cornerCurve = kCACornerCurveContinuous;
    icon.clipsToBounds = YES;
    icon.contentMode = UIViewContentModeScaleAspectFill;
    icon.userInteractionEnabled = NO;
    [card addSubview:icon];

    UILabel *nameLabel = [[UILabel alloc] initWithFrame:CGRectMake(
        36.0, 0.0, MAX(40.0, size.width - 44.0), 26.0)];
    nameLabel.text = name;
    nameLabel.font = [UIFont systemFontOfSize:15.0
                                   weight:UIFontWeightSemibold];
    nameLabel.textColor = [UIColor whiteColor];
    nameLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    nameLabel.layer.shadowColor = [UIColor blackColor].CGColor;
    nameLabel.layer.shadowOpacity = 0.35;
    nameLabel.layer.shadowRadius = 6.0;
    nameLabel.layer.shadowOffset = CGSizeZero;
    nameLabel.userInteractionEnabled = NO;
    [card addSubview:nameLabel];

    UIView *preview = [self switcherPreviewForState:state app:app
        frame:CGRectMake(0.0, 36.0, size.width,
                         MAX(120.0, size.height - 36.0))];
    preview.layer.shadowColor = [UIColor blackColor].CGColor;
    preview.layer.shadowOpacity = 0.32;
    preview.layer.shadowRadius = 18.0;
    preview.layer.shadowOffset = CGSizeMake(0.0, 14.0);
    // 显式 shadowPath：横滑逐帧变换时不再离屏重算大半径阴影。
    preview.layer.shadowPath = [UIBezierPath
        bezierPathWithRoundedRect:preview.bounds
                     cornerRadius:preview.layer.cornerRadius].CGPath;
    [card addSubview:preview];

    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(handleSwitcherCardTap:)];
    tap.delegate = self;
    tap.name = @"LCNPSwitcherCardTap";
    [card addGestureRecognizer:tap];
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc]
        initWithTarget:self action:@selector(handleSwitcherCardPan:)];
    pan.delegate = self;
    pan.name = @"LCNPSwitcherCardPan";
    [card addGestureRecognizer:pan];
    [scroll addSubview:card];
    return card;
}

- (void)refreshSwitcherSelectionAnimated:(BOOL)animated {
    // animated 参数保留调用口径兼容：吸附滚动本身逐帧驱动
    // 插值，这里恒立即摆正，不再叠一层动画（见下）。
    (void)animated;
    if (!self.switcherPresented || self.switcherStates.count == 0) return;
    NSInteger selected = MAX(0, MIN(self.switcherSelectedIndex,
                                    (NSInteger)self.switcherStates.count - 1));
    self.switcherSelectedIndex = selected;
    // 不再单独套 0.22s 两档动画：吸附的减速滚动本身逐帧驱动
    // 连续插值，再叠一层 UIView 动画只会跟手滞后。这里只按
    // 当前 offset 立即摆正（重建/上滑取消回弹时用）。
    [self layoutSwitcherCards];
}

- (void)handleSwitcherBackdropTap {
    if (self.switcherDismissing) return;
    // 点空白回桌面：有前台客体就收起保活回桌面，已在桌面直接露桌面。
    UIWindow *window = self.switcherWindow;
    UIScrollView *scroll = self.switcherScrollView;
    UIView *backdrop = self.switcherBackdropView;
    if (window == nil || scroll == nil ||
        UIAccessibilityIsReduceMotionEnabled()) {
        [self dismissAppSwitcher];
        if (![self returnVisibleGuestToDesktop]) {
            [[LCNPDesktopManager sharedManager] showDesktopFromFloatingBall];
        }
        return;
    }
    // 卡片缩回桌面：先 detach 状态并同步启动回桌面（其内部
    // dismiss 因状态已摘直接返回），桌面收回动画在底下跑，
    // 切换卡在上面缩到 0.90、下沉 56 并淡出、背景模糊同步
    // 淡掉，全程不闪客体全屏、也不多等一段死时间。
    [self detachSwitcherWindow];
    scroll.userInteractionEnabled = NO;
    if (![self returnVisibleGuestToDesktop]) {
        [[LCNPDesktopManager sharedManager] showDesktopFromFloatingBall];
    }
    // exiting 标记要在回桌面之后才挂：回桌面内部会调
    // dismissAppSwitcher，先挂会被它当旧退出窗口直接藏掉。
    self.switcherExitingWindow = window;
    __weak typeof(self) weakSelf = self;
    [UIView animateWithDuration:0.30 delay:0
         usingSpringWithDamping:0.90 initialSpringVelocity:0.2
                        options:UIViewAnimationOptionBeginFromCurrentState
                     animations:^{
        scroll.transform = CGAffineTransformConcat(
            CGAffineTransformMakeScale(0.90, 0.90),
            CGAffineTransformMakeTranslation(0.0, 56.0));
        scroll.alpha = 0.0;
        backdrop.alpha = 0.0;
    } completion:^(BOOL finished) {
        window.hidden = YES;
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf != nil &&
            strongSelf.switcherExitingWindow == window) {
            strongSelf.switcherExitingWindow = nil;
        }
    }];
}

- (void)activateSwitcherStateAtIndex:(NSInteger)index {
    if (self.switcherDismissing) return;
    if (index < 0 || index >= (NSInteger)self.switcherStates.count) return;
    LCNPGuestState *state = self.switcherStates[index];
    if (state == nil) return;
    LCNPAppModel *app = [self appForSwitcherState:state];
    BOOL alreadyVisible = [self isStateForegroundVisible:state];

    // 找到被点的卡片，取其当前屏幕坐标作为展开起点。
    UIView *tappedCard = nil;
    UIScrollView *scroll = self.switcherScrollView;
    if (scroll != nil) {
        for (UIView *sub in scroll.subviews) {
            if ([sub.layer.name isEqualToString:@"LCNPSwitcherCard"] &&
                sub.tag == index) {
                tappedCard = sub;
                break;
            }
        }
    }

    // 无卡片或减少动态时退化为直接进（保留旧路径兜底）。
    if (tappedCard == nil || UIAccessibilityIsReduceMotionEnabled()) {
        [self dismissAppSwitcherImmediately];
        if (alreadyVisible || app == nil) {
            [self activateStateDirectly:state];
        } else {
            [[LCNPDesktopManager sharedManager]
                launchAppDirectlyFromSwitcherOrDock:app];
        }
        return;
    }

    // 计算卡片在屏幕上的精确 frame（含当前 transform）。
    CGRect cardBounds = tappedCard.bounds;
    CGRect cardScreenFrame = [tappedCard convertRect:cardBounds toView:nil];
    if (CGRectIsEmpty(cardScreenFrame) ||
        cardScreenFrame.size.width < 8.0 ||
        cardScreenFrame.size.height < 8.0) {
        [self dismissAppSwitcherImmediately];
        if (alreadyVisible || app == nil) {
            [self activateStateDirectly:state];
        } else {
            [[LCNPDesktopManager sharedManager]
                launchAppDirectlyFromSwitcherOrDock:app];
        }
        return;
    }

    // 预览区域（去掉顶部图标+名称 36pt）更接近原生卡面展开感。
    CGFloat headerH = 36.0;
    CGRect previewLocal = CGRectMake(0.0, headerH,
        cardBounds.size.width,
        MAX(80.0, cardBounds.size.height - headerH));
    CGRect fromFrame = [tappedCard convertRect:previewLocal toView:nil];
    if (CGRectIsEmpty(fromFrame) || fromFrame.size.width < 8.0) {
        fromFrame = cardScreenFrame;
    }

    CGFloat startCorner =
        MIN(40.0, MAX(28.0, fromFrame.size.width * 0.13));

    // 最新活快照，保证内容连续不闪白，不同步渲染成图。
    [self captureSnapshotForState:state renderImage:NO];
    if (state.snapshotView == nil && state.snapshotImage == nil) {
        [self captureSnapshotForState:state renderImage:YES];
    }

    // 锁定切换器，防止重复点击/上滑打断。
    self.switcherDismissing = YES;
    self.switcherDismissGeneration += 1;
    NSUInteger generation = self.switcherDismissGeneration;

    // 其他卡片与背景淡出，只留被点卡片视觉连续。
    UIView *backdrop = self.switcherBackdropView;
    UIScrollView *scrollView = self.switcherScrollView;
    [UIView animateWithDuration:0.22 delay:0.0
                        options:UIViewAnimationOptionCurveEaseOut |
                                UIViewAnimationOptionBeginFromCurrentState
                     animations:^{
        if (backdrop != nil) backdrop.alpha = 0.0;
        if (scrollView != nil) {
            for (UIView *sub in scrollView.subviews) {
                if (sub == tappedCard) continue;
                if ([sub.layer.name isEqualToString:@"LCNPSwitcherCard"]) {
                    sub.alpha = 0.0;
                }
            }
        }
        // 被点卡片本身也淡出：过渡克隆会接替它的位置。
        tappedCard.alpha = 0.0;
    } completion:nil];

    UIWindowScene *scene = [LCNPEnv foregroundWindowScene];
    CGRect toFrame = scene != nil
        ? scene.coordinateSpace.bounds
        : [UIScreen mainScreen].bounds;

    __weak typeof(self) weakSelf = self;
    void (^finishOpen)(void) = ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf == nil) return;
        // 代次变了说明中途被外部 dismiss，不再激活。
        if (strongSelf.switcherDismissGeneration != generation) {
            return;
        }
        // 干净拆除切换器窗口。
        UIWindow *old = [strongSelf detachSwitcherWindow];
        if (old != nil) {
            old.hidden = YES;
        }
        strongSelf.switcherDismissing = NO;

        if (alreadyVisible || app == nil) {
            [strongSelf activateStateDirectly:state];
        } else {
            // 直接恢复保活客体，不走带图标弹出的桌面启动动画。
            BOOL restored = [strongSelf restoreHiddenGuestForApp:app
                                                       iconFrame:CGRectZero
                                                        directly:YES];
            if (!restored) {
                [[LCNPDesktopManager sharedManager]
                    launchAppDirectlyFromSwitcherOrDock:app];
            }
        }
    };

    // 核心：从卡片预览原位置原地展开到全屏。
    // animateTransitionClone 内部已做弹簧 + 圆角连续变化 + 快照内容。
    [self animateTransitionCloneForState:state
                               fromFrame:fromFrame
                                 toFrame:toFrame
                            cornerRadius:startCorner
                              completion:finishOpen];
}

- (void)handleSwitcherCardTap:(UITapGestureRecognizer *)gesture {
    [self activateSwitcherStateAtIndex:gesture.view.tag];
}

- (BOOL)closeSwitcherState:(LCNPGuestState *)state {
    if (state == nil) return NO;
    __weak typeof(self) weakSelf = self;
    void (^refresh)(void) = ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf == nil) return;
        [strongSelf refreshSwitcherAfterExternalClose];
    };
    // 直接关卡片对应的原客体对象，不再换成应用模型重新查找，
    // 同名/同 bundle 多容器不会关到另一个。刷新回调隐藏兜底
    // 也发，卡片如实显示仍在运行；closeWindow 不可用返回 NO
    // 时下面补一次延迟刷新。
    if ([self closeGuestState:state
                    iconFrame:CGRectZero
         notifyHiddenFallback:YES
                   completion:refresh]) {
        return YES;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(0.35 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), refresh);
    return NO;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
       shouldReceiveTouch:(UITouch *)touch {
    if ([gestureRecognizer.name isEqualToString:@"LCNPSwitcherBackdropTap"]) {
        CGPoint point = [touch locationInView:self.switcherScrollView];
        for (UIView *card in self.switcherScrollView.subviews) {
            if (![card.layer.name isEqualToString:@"LCNPSwitcherCard"]) {
                continue;
            }
            // frame 含 transform 包围盒，邻卡重叠区会误判点卡
            // 吞掉空白点按；按未变换的 center+bounds 判。
            CGRect cardRect = CGRectMake(
                card.center.x - CGRectGetWidth(card.bounds) / 2.0,
                card.center.y - CGRectGetHeight(card.bounds) / 2.0,
                CGRectGetWidth(card.bounds),
                CGRectGetHeight(card.bounds));
            if (CGRectContainsPoint(cardRect, point)) return NO;
        }
        return YES;
    }
    if ([gestureRecognizer.name isEqualToString:@"LCNPSwitcherCardTap"]) {
        return ![touch.view isKindOfClass:[UIButton class]];
    }
    return YES;
}

- (NSInteger)nearestSwitcherIndexForOffset:(CGFloat)offsetX {
    if (self.switcherCardStride <= 0 || self.switcherStates.count == 0) {
        return 0;
    }
    NSInteger index = (NSInteger)llround(offsetX / self.switcherCardStride);
    return MAX(0, MIN(index, (NSInteger)self.switcherStates.count - 1));
}

- (void)scrollViewDidScroll:(UIScrollView *)scrollView {
    if (scrollView != self.switcherScrollView ||
        !self.switcherPresented || self.switcherDismissing) {
        return;
    }
    // 拖动和松手减速吸附全程逐帧连续插值（只算变换），
    // 选中下标跟最近中心走，不等停稳才跳变。
    // 竖滑关卡期间锁住横向 offset：卡只直上直下，邻卡不被
    // 手指横向分量拖着乱滑（原地关卡的邻卡滑入动画除外，
    // 那时 panningCard 已摘到根视图、不在此列）。
    if (self.switcherPanningCard != nil &&
        self.switcherPanningCard.superview == scrollView &&
        fabs(scrollView.contentOffset.x -
             self.switcherPanStartOffsetX) > 0.5) {
        scrollView.contentOffset = CGPointMake(
            self.switcherPanStartOffsetX, 0.0);
        return;
    }
    NSInteger index = [self nearestSwitcherIndexForOffset:
        scrollView.contentOffset.x];
    if (index != self.switcherSelectedIndex) {
        self.switcherSelectedIndex = index;
        if (scrollView.isDragging) {
            static UISelectionFeedbackGenerator *feedback = nil;
            if (feedback == nil) {
                feedback = [[UISelectionFeedbackGenerator alloc] init];
            }
            [feedback selectionChanged];
            [feedback prepare];
        }
    }
    [self layoutSwitcherCards];
}

- (void)scrollViewWillEndDragging:(UIScrollView *)scrollView
                     withVelocity:(CGPoint)velocity
              targetContentOffset:(inout CGPoint *)targetContentOffset {
    if (scrollView != self.switcherScrollView) return;
    // 横滑吸附到卡片居中（步距吸附，不是整页 paging）。
    // targetContentOffset 是系统按松手速度投影的停点：轻甩
    // 至少滑过一张（照原生手感），慢拖停在哪吸附哪，快速
    // 连甩可滑过数张后顺势停在投影点最近的卡。
    NSInteger index = [self nearestSwitcherIndexForOffset:
        targetContentOffset->x];
    // 封顶单次滑行张数：轻甩最多两张、快甩最多三张，
    // 不投影飞远再慢爬吸附。
    LCNPSwitcherEffectParams fx = LCNPSwitcherEffectParamsCurrent();
    if (self.switcherCardStride > 0) {
        NSInteger start = [self nearestSwitcherIndexForOffset:
            scrollView.contentOffset.x];
        NSInteger maxTravel = fabs(velocity.x) > 2.2 ? fx.maxTravelFast
            : (fabs(velocity.x) > fx.flickThreshold
                   ? fx.maxTravelLight : 1);
        index = MAX(start - maxTravel, MIN(start + maxTravel, index));
        index = MAX(0, MIN(index,
            (NSInteger)self.switcherStates.count - 1));
    }
    if (fabs(velocity.x) > fx.flickThreshold &&
        self.switcherCardStride > 0) {
        NSInteger current = [self nearestSwitcherIndexForOffset:
            scrollView.contentOffset.x];
        NSInteger direction = velocity.x > 0 ? 1 : -1;
        NSInteger atLeast = current + direction;
        if ((direction > 0 && index < atLeast) ||
            (direction < 0 && index > atLeast)) {
            index = atLeast;
        }
        index = MAX(0, MIN(index,
            (NSInteger)self.switcherStates.count - 1));
    }
    targetContentOffset->x = index * self.switcherCardStride;
    self.switcherSelectedIndex = index;
    [self layoutSwitcherCards];
}

- (void)scrollViewDidEndDecelerating:(UIScrollView *)scrollView {
    if (scrollView != self.switcherScrollView ||
        !self.switcherPresented) {
        return;
    }
    self.switcherSelectedIndex = [self nearestSwitcherIndexForOffset:
        scrollView.contentOffset.x];
    [self layoutSwitcherCards];
}

- (void)scrollViewDidEndScrollingAnimation:(UIScrollView *)scrollView {
    [self scrollViewDidEndDecelerating:scrollView];
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
    shouldRecognizeSimultaneouslyWithGestureRecognizer:
        (UIGestureRecognizer *)otherGestureRecognizer {
    // 卡片竖滑与滚动横滑同时识别、按方向分工：竖滑时横向
    // offset 在 DidScroll 里锁住，横滑时卡片 pan 在
    // ShouldBegin 里按方向判失败。互等对方失败会让起手
    // 迟滞一下才跟手，不丝滑。
    BOOL cardPan = [gestureRecognizer.name
        isEqualToString:@"LCNPSwitcherCardPan"];
    BOOL otherCardPan = [otherGestureRecognizer.name
        isEqualToString:@"LCNPSwitcherCardPan"];
    BOOL scrollPan = otherGestureRecognizer.view ==
        self.switcherScrollView;
    BOOL otherScrollPan = gestureRecognizer.view ==
        self.switcherScrollView;
    return (cardPan && scrollPan) || (otherCardPan && otherScrollPan);
}

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gestureRecognizer {
    if ([gestureRecognizer isKindOfClass:[UIPanGestureRecognizer class]]) {
        CGPoint velocity = [(UIPanGestureRecognizer *)gestureRecognizer
            velocityInView:gestureRecognizer.view];
        // 只接竖直滑动（上滑关卡、下拖跟手回弹），横滑留给
        // 切换器滚动。慢起手速度小也不能判失败吞掉整次滑动，
        // 只按方向判，不设速度门槛。
        return fabs(velocity.y) >= fabs(velocity.x) * 1.35;
    }
    return YES;
}

- (void)handleSwitcherCardPan:(UIPanGestureRecognizer *)gesture {
    // 照视频 14-18 秒原生手感：上滑卡 1:1 跟手直上、不提前
    // 变淡缩小；松手够距/够快就顺势飞出屏外，邻卡同时滑入
    // 居中，不整屏重建；不够就弹簧回位。下拖橡皮筋跟手。
    if (self.switcherDismissing) return;
    UIView *card = gesture.view;
    UIScrollView *scroll = self.switcherScrollView;
    CGPoint translation = [gesture translationInView:card.superview];
    if (gesture.state == UIGestureRecognizerStateBegan ||
        (gesture.state == UIGestureRecognizerStateChanged &&
         self.switcherPanningCard != card)) {
        self.switcherPanningCard = card;
        self.switcherPanBaseScale = card.transform.a > 0
            ? card.transform.a : 1.0;
        self.switcherPanBaseAlpha = card.alpha;
        self.switcherPanBaseTranslationY = card.transform.ty;
        self.switcherPanBaseTranslationX = card.transform.tx;
        self.switcherPanStartOffsetX = scroll.contentOffset.x;
        if (gesture.state == UIGestureRecognizerStateBegan) return;
    }
    if (gesture.state == UIGestureRecognizerStateChanged) {
        if (fabs(translation.x) > fabs(translation.y) * 1.2 &&
            fabs(translation.y) < 24.0) {
            // 横滑为主：卡片不跟竖向变换，交给滚动视图左右滑。
            return;
        }
        // 原生手感：上滑 1:1 跟手；下拖橡皮筋；随上滑距离轻微缩小。
        CGFloat y = translation.y < 0
            ? translation.y
            : MIN(80.0, translation.y * 0.32);
        // 上滑越多略缩小，但不提前发虚。
        CGFloat progress = MAX(0.0, MIN(1.0, -y / 280.0));
        CGFloat scale = self.switcherPanBaseScale *
            (1.0 - 0.06 * progress);
        card.transform = CGAffineTransformConcat(
            CGAffineTransformMakeScale(scale, scale),
            CGAffineTransformMakeTranslation(
                self.switcherPanBaseTranslationX,
                self.switcherPanBaseTranslationY + y));
        // 拖过约 120pt 后才开始变淡，近距离保持实色。
        CGFloat fade = MAX(0.0, MIN(1.0, (-y - 120.0) / 220.0));
        card.alpha = self.switcherPanBaseAlpha * (1.0 - 0.55 * fade);
        return;
    }
    if (gesture.state != UIGestureRecognizerStateEnded &&
        gesture.state != UIGestureRecognizerStateCancelled &&
        gesture.state != UIGestureRecognizerStateFailed) {
        return;
    }
    CGPoint velocity = [gesture velocityInView:card.superview];
    // 投影位移：结合当前位移与松手速度，更接近原生「够距或够快就关」。
    CGFloat projected = translation.y + velocity.y * 0.18;
    BOOL shouldClose = gesture.state == UIGestureRecognizerStateEnded &&
        (translation.y < -90.0 || projected < -180.0 || velocity.y < -1200.0);
    if (!shouldClose) {
        if (self.switcherPanningCard == card) {
            self.switcherPanningCard = nil;
        }
        // 未达关闭阈值：弹簧回弹到原位，手感更接近原生。
        [UIView animateWithDuration:0.42 delay:0
             usingSpringWithDamping:0.78 initialSpringVelocity:0.35
                            options:UIViewAnimationOptionBeginFromCurrentState |
                                    UIViewAnimationOptionAllowUserInteraction
                         animations:^{
            card.alpha = self.switcherPanBaseAlpha;
            [self layoutSwitcherCards];
        } completion:nil];
        return;
    }
    // 关卡：先把卡摘到根视图（坐标不变），飞走时不被横向
    // 滚动带偏；邻卡靠 contentOffset 动画同时滑入居中。
    NSInteger index = card.tag;
    NSInteger count = (NSInteger)self.switcherStates.count;
    LCNPGuestState *state =
        (index >= 0 && index < count) ? self.switcherStates[index] : nil;
    UIView *rootView = self.switcherRootViewController.view;
    if (state == nil || scroll == nil || rootView == nil) {
        // 边缘路径也要复位：卡片 transform/alpha 与 panning
        // 标记不清，卡会停在上滑半途的变形状态。
        if (self.switcherPanningCard == card) {
            self.switcherPanningCard = nil;
        }
        card.alpha = self.switcherPanBaseAlpha;
        [self layoutSwitcherCards];
        [self closeSwitcherState:state];
        return;
    }
    UIImpactFeedbackGenerator *feedback = [[UIImpactFeedbackGenerator alloc]
        initWithStyle:UIImpactFeedbackStyleLight];
    [feedback impactOccurred];
    CGFloat stride = self.switcherCardStride;
    CGFloat targetOffsetX = scroll.contentOffset.x;
    if (count > 1 && stride > 0) {
        targetOffsetX = (index < count - 1 ? index + 1 : index - 1) * stride;
    }
    CGPoint centerInRoot = [scroll convertPoint:card.center toView:rootView];
    [card removeFromSuperview];
    card.center = centerInRoot;
    card.userInteractionEnabled = NO;
    [rootView addSubview:card];
    if (self.switcherPanningCard == card) self.switcherPanningCard = nil;
    scroll.userInteractionEnabled = NO;
    self.switcherInPlaceClosingState = state;
    BOOL closeStarted = [self closeSwitcherState:state];
    CGFloat flyScale = (self.switcherPanBaseScale > 0
        ? self.switcherPanBaseScale : 1.0) * 0.97;
    CGFloat flyY = self.switcherPanBaseTranslationY -
        (card.center.y + CGRectGetHeight(card.bounds) / 2.0 + 48.0);
    CGFloat distance = fabs(flyY - (self.switcherPanBaseTranslationY +
                                    MIN(0.0, translation.y)));
    CGFloat flyX = self.switcherPanBaseTranslationX;
    CGFloat duration = MAX(0.18, MIN(0.34,
        distance / MAX(900.0, fabs(velocity.y))));
    __weak typeof(self) weakSelf = self;
    [UIView animateKeyframesWithDuration:duration delay:0
        options:UIViewKeyframeAnimationOptionBeginFromCurrentState
        animations:^{
        [UIView addKeyframeWithRelativeStartTime:0.0 relativeDuration:1.0
            animations:^{
            card.transform = CGAffineTransformConcat(
                CGAffineTransformMakeScale(flyScale, flyScale),
                CGAffineTransformMakeTranslation(flyX, flyY));
            scroll.contentOffset = CGPointMake(targetOffsetX, 0.0);
        }];
        [UIView addKeyframeWithRelativeStartTime:0.65 relativeDuration:0.35
            animations:^{
            card.alpha = 0.0;
        }];
    } completion:^(BOOL finished) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        [card removeFromSuperview];
        if (strongSelf == nil) return;
        strongSelf.switcherInPlaceClosingState = nil;
        scroll.userInteractionEnabled = YES;
        if (!strongSelf.switcherPresented ||
            strongSelf.switcherScrollView != scroll) {
            return;
        }
        if (!closeStarted) {
            // 没关掉如实把卡刷回来，不假装已划掉。
            [strongSelf refreshSwitcherAfterExternalClose];
            return;
        }
        // 原地收尾：状态表删掉该应用，后面的卡整体左移一格、
        // offset 同步左移一格，屏幕位置不变，不跳不闪。
        NSMutableArray<LCNPGuestState *> *states =
            [strongSelf.switcherStates mutableCopy];
        [states removeObject:state];
        strongSelf.switcherStates = states;
        if (states.count == 0) {
            [strongSelf dismissAppSwitcher];
            [[LCNPDesktopManager sharedManager]
                showDesktopFromFloatingBall];
            return;
        }
        NSMutableArray<UIView *> *cards = [NSMutableArray array];
        for (UIView *subview in scroll.subviews) {
            if ([subview.layer.name isEqualToString:@"LCNPSwitcherCard"]) {
                [cards addObject:subview];
            }
        }
        [cards sortUsingComparator:^NSComparisonResult(UIView *a, UIView *b) {
            return a.center.x < b.center.x
                ? NSOrderedAscending : NSOrderedDescending;
        }];
        for (NSUInteger i = 0; i < cards.count; i++) {
            UIView *remaining = cards[i];
            if ((NSInteger)i >= index && index < count - 1 && stride > 0) {
                // 卡带连续插值 transform，只挪 center 不碰 frame。
                CGPoint center = remaining.center;
                center.x -= stride;
                remaining.center = center;
            }
            remaining.tag = (NSInteger)i;
        }
        if (index < count - 1 && stride > 0) {
            scroll.contentOffset = CGPointMake(
                MAX(0.0, scroll.contentOffset.x - stride), 0.0);
        }
        CGSize contentSize = scroll.contentSize;
        contentSize.width = MAX(CGRectGetWidth(scroll.bounds),
                                contentSize.width - stride);
        scroll.contentSize = contentSize;
        strongSelf.switcherSelectedIndex =
            MAX(0, MIN(index, (NSInteger)states.count - 1));
        [strongSelf layoutSwitcherCards];
        [[LCNPFloatingBallManager sharedManager]
            refreshFloatingBallVisibility];
    }];
}

#pragma mark 匹配、关闭与恢复

// 强标识冲突：双方都有 bundleId/dataUUID/folderName 且不一致。
// 冲突时任何宽松匹配（标题/bundleId 交叉）都不许翻案，
// 防同名、同 bundleId 多容器关错/恢复错应用。
- (BOOL)state:(LCNPGuestState *)state
    hasStrongConflictWithApp:(LCNPAppModel *)app {
    if (state == nil || app == nil) return YES;
    [self updateIdentifiersForState:state];
    if ([app.folderName isEqualToString:@"builtinSideStore"]) {
        return NO; // 内置 SideStore 合成模型不走强标识口径
    }
    if (state.dataUUID.length > 0 && app.dataUUID.length > 0) {
        // 容器 UUID 是最硬的身份：一致即同一容器，不再被
        // folderName/bundleId 的历史残值误伤；不一致即冲突。
        return ![state.dataUUID isEqualToString:app.dataUUID];
    }
    if (state.bundleId.length > 0 && app.bundleId.length > 0 &&
        ![state.bundleId isEqualToString:app.bundleId]) {
        return YES;
    }
    if (state.folderName.length > 0 && app.folderName.length > 0 &&
        ![state.folderName isEqualToString:app.folderName]) {
        return YES;
    }
    return NO;
}

// 宽松匹配（标题/bundleId 交叉）：只在无强标识冲突时成立。
- (BOOL)state:(LCNPGuestState *)state
    looselyMatchesApp:(LCNPAppModel *)app {
    if ([self state:state hasStrongConflictWithApp:app]) return NO;
    return (state.title.length > 0 &&
            ([state.title isEqualToString:app.displayName] ||
             [state.title isEqualToString:app.folderName])) ||
        (state.bundleId.length > 0 &&
         ([state.bundleId isEqualToString:app.bundleId] ||
          [state.bundleId isEqualToString:app.folderName]));
}

// 同一 bundleId/folderName 是否有多个运行客体（多容器/多副本）。
// 有歧义时仅靠 bundleId/folderName 不能认准是哪一个容器。
- (BOOL)hasAmbiguousGuestForState:(LCNPGuestState *)state {
    // state 本人不在列表里时先算上自己，免得另一个同 bundle
    // 客体被误判成唯一。
    BOOL listed = [self.states containsObject:state];
    NSInteger sameBundle = !listed && state.bundleId.length > 0 ? 1 : 0;
    NSInteger sameFolder = !listed && state.folderName.length > 0 ? 1 : 0;
    for (LCNPGuestState *other in self.states ?: @[]) {
        [self updateIdentifiersForState:other];
        if (state.bundleId.length > 0 &&
            [other.bundleId isEqualToString:state.bundleId]) {
            sameBundle += 1;
        }
        if (state.folderName.length > 0 &&
            [other.folderName isEqualToString:state.folderName]) {
            sameFolder += 1;
        }
    }
    return sameBundle > 1 || sameFolder > 1;
}

- (BOOL)state:(LCNPGuestState *)state matchesApp:(LCNPAppModel *)app {
    if (state == nil || app == nil) {
        return NO;
    }
    [self updateIdentifiersForState:state];
    // 内置 SideStore 客体的 bundleId 是 SideStore 本体/框架标识，
    // 与合成模型的 folderName 对不上强标识；按 builtinSideStore +
    // 标题/bundleId 含 sidestore 认作同一客体，否则已开 SS 会被
    // minimizeVisibleGuestsExceptApp 当别人最小化、标记清不掉，
    // 轮询把桌面顶回来（黑屏→原生列表→桌面，进不了 SS 页）。
    if ([app.folderName isEqualToString:@"builtinSideStore"] &&
        ([state.title isEqualToString:@"SideStore"] ||
         [state.bundleId.lowercaseString containsString:@"sidestore"] ||
         [state.bundleId isEqualToString:@"builtinSideStore"])) {
        return YES;
    }
    if ([self state:state hasStrongConflictWithApp:app]) {
        return NO;
    }
    BOOL hasBundlePair = state.bundleId.length > 0 && app.bundleId.length > 0;
    BOOL hasUUIDPair = state.dataUUID.length > 0 && app.dataUUID.length > 0;
    BOOL hasFolderPair = state.folderName.length > 0 &&
        app.folderName.length > 0;
    if (hasUUIDPair) {
        return YES; // 容器 UUID 一致即认准（冲突已排除）
    }
    if (hasBundlePair || hasFolderPair) {
        // bundleId/folderName 一致但容器没对上（一方缺 dataUUID）：
        // 只有一个运行客体时照认（单容器/缺 UUID 的老应用不弄得
        // 关不掉）；多容器多副本并存时认不准，判不匹配，宁可走
        // 切换器按原客体对象操作，也不关错容器。
        return ![self hasAmbiguousGuestForState:state];
    }
    // 强标识都缺失时才用标题兜底，且同名运行客体只能有一个。
    if (state.title.length > 0 &&
        ([state.title isEqualToString:app.displayName] ||
         [state.title isEqualToString:app.folderName])) {
        NSInteger sameTitle = [self.states containsObject:state] ? 0 : 1;
        for (LCNPGuestState *other in self.states ?: @[]) {
            if ([other.title isEqualToString:state.title]) {
                sameTitle += 1;
            }
        }
        return sameTitle <= 1;
    }
    return NO;
}

- (LCNPGuestState *)stateForApp:(LCNPAppModel *)app {
    // 点图标/长按路径会直接调到这里（不在轮询的 @try 里），异常必须在此吞掉，
    // 否则一次发现/安装异常就带崩宿主，看起来像「点应用闪退」。
    @try {
        [self cleanupDeadStates];
        for (LCNPGuestState *state in self.states) {
            if ([self state:state matchesApp:app]) {
                return state;
            }
        }
        // 状态可能还没轮询到，现发现一遍再找。
        for (UIViewController *viewController in [self discoverGuestViewControllers]) {
            [self installStateForViewController:viewController];
        }
        for (LCNPGuestState *state in self.states) {
            if ([self state:state matchesApp:app]) {
                return state;
            }
        }
    } @catch (NSException *exception) {
        return nil;
    }
    return nil;
}

- (BOOL)isGuestRunningForApp:(LCNPAppModel *)app {
    @try {
        LCNPGuestState *state = [self stateForApp:app];
        // 不只看 guestView 非 nil：视图已摘除/进程已退的死
        // 状态不算运行中（与切换器同一判定）。
        return state != nil && [self isStateOpenedForSwitcher:state];
    } @catch (NSException *exception) {
        return NO;
    }
}

- (void)syncDesktopAfterGuestRemoval {
    BOOL anyVisible = NO;
    BOOL anyTransitioning = NO;
    for (LCNPGuestState *state in self.states) {
        if (state.transitioning) {
            anyTransitioning = YES;
            continue;
        }
        if ([self isStateForegroundVisible:state]) {
            anyVisible = YES;
            break;
        }
    }
    if (anyTransitioning) {
        // 还有客体在收起/最小化中：插件桌面已同步盖在 LC 主窗口之上，
        // 这时不能按“客体仍可见”把桌面藏掉，否则只剩原生列表。
        return;
    }
    if (anyVisible) {
        [[LCNPDesktopManager sharedManager] guestReturnedToForeground];
    } else {
        [[LCNPDesktopManager sharedManager] showDesktopAfterGuestDismissed];
    }
}

- (BOOL)closeGuestForApp:(LCNPAppModel *)app
               iconFrame:(CGRect)iconFrame
              completion:(void (^ _Nullable)(void))completion {
    return [self closeGuestState:[self stateForApp:app]
                       iconFrame:iconFrame
                      completion:completion];
}

/// 客体进程是否还在跑：YES/NO 有确证，nil 判定不了。
- (NSNumber *)guestStillRunning:(LCNPGuestState *)state {
    @try {
        UIViewController *viewController = state.guestViewController;
        if (viewController == nil) return @NO;
        id appSceneViewController =
            LCNPCallObjectInstanceMethod(viewController, @"appSceneVC");
        if (appSceneViewController == nil) {
            appSceneViewController =
                LCNPValueForKeySafe(viewController, @"appSceneVC");
        }
        if (appSceneViewController != nil &&
            [appSceneViewController respondsToSelector:
                NSSelectorFromString(@"isAppRunning")]) {
            id running = LCNPValueForKeySafe(appSceneViewController,
                                             @"isAppRunning");
            if ([running isKindOfClass:[NSNumber class]]) {
                return running;
            }
        }
    } @catch (NSException *exception) {
    }
    return nil;
}

- (void)showGuestCloseFailureFeedback {
    @try {
        UIViewController *presenter =
            self.switcherPresented ? self.switcherRootViewController
                                   : [LCNPEnv currentKeyWindow]
                                         .rootViewController;
        if (presenter == nil || presenter.presentedViewController != nil) {
            return;
        }
        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:@"关闭失败"
                             message:@"应用还在运行，请再上滑一次关闭。"
                      preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"好"
                                                  style:UIAlertActionStyleDefault
                                                handler:nil]];
        [presenter presentViewController:alert animated:YES completion:nil];
    } @catch (NSException *exception) {
    }
}

/// closeWindow 发出后的核实：LC 异步终止，视图摘除要等
/// appDidExit；没开「跳过终止屏」时第一次只终止进程、留
/// 终止屏视图，第二次 closeWindow 才走清理摘视图——这正是
/// 「上滑第一次不生效、第二次才彻底关」的来源。核实时视图
/// 还在就自动补发一次，不让用户滑第二次；补发后进程确证
/// 还在跑才判失败：清关闭标记、恢复登记与卡片并提示，
/// 不装死假装已关。
- (void)verifyGuestClosed:(LCNPGuestState *)state retried:(BOOL)retried {
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(0.8 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf == nil || !state.closeRequested) return;
        UIView *guestView = state.guestView;
        if (guestView == nil || guestView.superview == nil) {
            return; // 已彻底摘除，真关完成
        }
        if (!retried) {
            [strongSelf callPluginGuestDismissalSelector:@"closeWindow"
                                      onViewController:
                                          state.guestViewController];
            [strongSelf verifyGuestClosed:state retried:YES];
            return;
        }
        NSNumber *running = [strongSelf guestStillRunning:state];
        if (running != nil && running.boolValue) {
            // 确证没关掉：恢复登记，卡片/竖列如实显示仍在运行。
            state.closeRequested = NO;
            state.hiddenFallback = NO;
            if (![strongSelf.states containsObject:state]) {
                [strongSelf.states addObject:state];
            }
            [strongSelf refreshSwitcherAfterExternalClose];
            [strongSelf showGuestCloseFailureFeedback];
            return;
        }
        // 进程已不在、只剩终止屏残留视图：藏掉别盖桌面，
        // 卡片保持消失（closeRequested 不清，防刷新捞回）。
        guestView.hidden = YES;
        [strongSelf syncDesktopAfterGuestRemoval];
    });
}

/// 按原客体对象真关闭（身份已在调用方认准，不再按模型强标识查找）。
/// completion 只在真关闭时回调：桌面删除靠它删文件，隐藏兜底
/// （客体还在运行）绝不能回调，否则会占着目录删文件。
- (BOOL)closeGuestState:(LCNPGuestState *)state
              iconFrame:(CGRect)iconFrame
             completion:(void (^ _Nullable)(void))completion {
    return [self closeGuestState:state
                       iconFrame:iconFrame
            notifyHiddenFallback:NO
                      completion:completion];
}

/// notifyHiddenFallback=YES 只供切换器/竖列刷新界面用（隐藏兜底
/// 也刷新、如实显示仍在运行），删除路径绝不能用。
- (BOOL)closeGuestState:(LCNPGuestState *)state
              iconFrame:(CGRect)iconFrame
   notifyHiddenFallback:(BOOL)notifyHiddenFallback
             completion:(void (^ _Nullable)(void))completion {
    if (state == nil || state.guestViewController == nil) {
        return NO;
    }
    if (![state.guestViewController
            respondsToSelector:NSSelectorFromString(@"closeWindow")]) {
        // closeWindow 不可用就直接报没关掉，不隐藏冒充真关闭：
        // 删除路径据此中止，竖列/切换器据此刷新。
        return NO;
    }
    UIView *guestView = state.guestView;
    BOOL wasVisible = [self isStateForegroundVisible:state];
    if (wasVisible) {
        [self captureSnapshotForState:state renderImage:NO];
        if (state.snapshotView == nil && state.snapshotImage == nil) {
            [self captureSnapshotForState:state renderImage:YES];
        }
    }
    state.transitioning = YES;
    state.originalTransform = guestView.transform;
    state.originalCornerRadius = guestView.layer.cornerRadius;
    state.originalClipsToBounds = guestView.clipsToBounds;
    state.originalAlpha = guestView.alpha;

    void (^finishClose)(void) = ^{
        // 关闭前先暂停视频：隐藏兜底时客体进程还在，不暂停会
        // 继续出声；真关闭时发暂停信号也无害。
        [self pauseVideoForState:state];
        // 先标记再发关闭：异步终止期间的发现/刷新不得把卡捞回。
        state.closeRequested = YES;
        BOOL closed = [self
            callPluginGuestDismissalSelector:@"closeWindow"
                          onViewController:state.guestViewController];
        if (!closed) {
            state.closeRequested = NO;
            guestView.hidden = YES;
            state.hiddenFallback = YES;
            state.minimizedByPlugin = NO;
        } else {
            [self.states removeObject:state];
            [self verifyGuestClosed:state retried:NO];
        }
        [self restoreGuestViewAppearance:state];
        state.transitioning = NO;
        [self syncDesktopAfterGuestRemoval];
        if (completion != nil && (closed || notifyHiddenFallback)) {
            completion();
        }
    };

    if (!wasVisible || self.switcherPresented) {
        // 切换器里上滑关闭：卡片已飞走，直接真关闭并刷新切换器。
        finishClose();
        return YES;
    }
    // 前台真关闭：先同步露插件桌面，快照收回图标，客体在底下关闭，
    // 全程不露 LC 原生列表。
    [[LCNPDesktopManager sharedManager] prepareDesktopForGuestReturn];
    CGRect fromFrame = [guestView convertRect:guestView.bounds toView:nil];
    if (CGRectIsEmpty(fromFrame)) fromFrame = [UIScreen mainScreen].bounds;
    CGRect targetFrame = CGRectIsEmpty(iconFrame)
        ? [self targetFrameForState:state] : iconFrame;
    [self animateTransitionCloneForState:state
                               fromFrame:fromFrame
                                 toFrame:targetFrame
                            cornerRadius:28.0
                              completion:finishClose];
    return YES;
}

- (void)activateStateDirectly:(LCNPGuestState *)state {
    if (state == nil || state.guestView == nil) return;
    [self markStateForeground:state];
    state.hiddenFallback = NO;
    UIView *guestView = state.guestView;
    [guestView.layer removeAllAnimations];
    guestView.hidden = NO;
    guestView.alpha = 1.0;
    guestView.transform = CGAffineTransformIdentity;
    // guestView 的父视图是 LC 窗口宿主视图，不是 window 本身；
    // 对 window 调 bringSubviewToFront 无效，客体会被别的客体/
    // 原生列表盖住，看着像恢复失败。按官方恢复路径提父视图层级。
    [guestView.superview bringSubviewToFront:guestView];
    [self noteVisibleState:state];
    // 不预置已恢复：桌面还没藏好/信号发不出时保持 NO，轮询补发。
    state.videoWasVisible = NO;
    [[LCNPDesktopManager sharedManager] guestReturnedToForeground];
    [self applyOrientationForState:state];
    [self resumeVideoForState:state];
}

- (void)minimizeVisibleGuestsExceptApp:(LCNPAppModel *)app {
    @try {
        for (UIViewController *viewController in
             [self discoverGuestViewControllers]) {
            [self installStateForViewController:viewController];
        }
        [self cleanupDeadStates];
        for (LCNPGuestState *state in [self.states copy]) {
            if (![self isStateForegroundVisible:state]) continue;
            if (app != nil) {
                // 目标客体绝不最小化：强标识对不上时再认标题/
                // bundleId 宽松匹配（竖列模型标题兜底配出时
                // 容器 UUID 可能对不上），否则点当前软件会被
                // 当别人收回桌面。
                [self updateIdentifiersForState:state];
                // 宽松匹配不许推翻强标识冲突：另一容器该最小化
                // 就最小化，不能因同名被当目标留着。
                BOOL isTarget = [self state:state matchesApp:app] ||
                    [self state:state looselyMatchesApp:app];
                if (isTarget) continue;
            }
            [self pauseVideoForState:state];
            state.transitioning = YES;
            state.originalTransform = state.guestView.transform;
            state.originalCornerRadius = state.guestView.layer.cornerRadius;
            state.originalClipsToBounds = state.guestView.clipsToBounds;
            state.originalAlpha = state.guestView.alpha;
            [self dismissStateToDesktop:state animated:NO completion:nil];
        }
    } @catch (NSException *exception) {
    }
}

- (BOOL)activateRunningGuestForApp:(LCNPAppModel *)app {
    return [self activateRunningGuestForApp:app
                                  iconFrame:CGRectZero
                                   directly:YES];
}

- (BOOL)activateRunningGuestForApp:(LCNPAppModel *)app
                         iconFrame:(CGRect)iconFrame
                          directly:(BOOL)directly {
    LCNPGuestState *state = [self stateForApp:app];
    if (state == nil || ![self isStateForegroundVisible:state]) {
        return NO;
    }
    // “有些时候打开没过渡”的根源：回桌面没走 minimize 的客体
    // （经典回首页、launch URL 带回、桌面盖住等）几何上仍可见，
    // 旧逻辑一律 activateStateDirectly 瞬间藏桌面硬切；保活恢复
    // 和冷启动却都有展开动画，所以时有时无。桌面正盖着时必须
    // 和保活恢复同款：快照克隆从图标展开，完事才藏桌面交接。
    if (directly ||
        ![[LCNPDesktopManager sharedManager] isDesktopVisible]) {
        [self activateStateDirectly:state];
        return YES;
    }
    UIView *guestView = state.guestView;
    if (guestView == nil) {
        [self activateStateDirectly:state];
        return YES;
    }
    [self captureSnapshotForState:state renderImage:NO];
    if (state.snapshotView == nil && state.snapshotImage == nil) {
        [self captureSnapshotForState:state renderImage:YES];
    }
    state.minimizedByPlugin = NO;
    state.hiddenFallback = NO;
    state.dismissGeneration += 1;
    NSUInteger generation = state.dismissGeneration;
    state.transitioning = YES;
    // 桌面留在客体之上（Normal+1）、过渡克隆再上一层（Normal+2），
    // 展开全程不露 LC 原生列表；轮询此时 mode=UnderGuest 不藏桌面，
    // 克隆在独立过渡窗里也不会被 clearLaunchVisuals 摘掉。
    [[LCNPDesktopManager sharedManager]
        showDesktopUnderGuestWindow:guestView.window];
    [guestView.layer removeAllAnimations];
    guestView.hidden = NO;
    guestView.alpha = 1.0;
    guestView.transform = CGAffineTransformIdentity;
    [guestView.superview bringSubviewToFront:guestView];
    [guestView setNeedsLayout];
    [guestView layoutIfNeeded];
    CGRect fromFrame = CGRectIsEmpty(iconFrame)
        ? [self targetFrameForState:state] : iconFrame;
    CGRect toFrame = [guestView convertRect:guestView.bounds toView:nil];
    if (CGRectIsEmpty(toFrame)) toFrame = [UIScreen mainScreen].bounds;
    __weak typeof(self) weakSelf = self;
    [self animateTransitionCloneForState:state
                               fromFrame:fromFrame
                                 toFrame:toFrame
                            cornerRadius:CGRectGetWidth(fromFrame) * 0.225
                              completion:^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf == nil) return;
        state.transitioning = NO;
        if (state.dismissGeneration != generation) return;
        [strongSelf noteVisibleState:state];
        state.videoWasVisible = NO;
        [[LCNPDesktopManager sharedManager] guestReturnedToForeground];
        [strongSelf applyOrientationForState:state];
        [strongSelf resumeVideoForState:state];
    }];
    return YES;
}

- (BOOL)restoreHiddenGuestForApp:(LCNPAppModel *)app iconFrame:(CGRect)iconFrame {
    return [self restoreHiddenGuestForApp:app
                                iconFrame:iconFrame
                                 directly:NO];
}

- (BOOL)restoreHiddenGuestForApp:(LCNPAppModel *)app
                       iconFrame:(CGRect)iconFrame
                        directly:(BOOL)directly {
    LCNPGuestState *state = [self stateForApp:app];
    // 单击回应用页是 minimize 保活：再点图标必须恢复原客体，
    // 不能走 launch URL 重启/新建窗口。保活判定不能只看标记/
    // hidden：最小化动画被打断时官方 completion 直接 return，
    // guestView 留在 alpha=0、scale=0.1 未 hidden；标记也可能
    // 已被清。只要客体还挂在宿主、进程还在、当前不在前台，
    // 就按保活恢复。进程已死/视图已摘除则返回 NO，桌面走
    // 正常启动重新拉起，不恢复一具白屏空壳等几秒退回。
    if (state == nil || state.guestView == nil ||
        state.guestView.superview == nil ||
        state.guestView.window == nil ||
        [self isStateForegroundVisible:state]) {
        return NO;
    }
    // 不拿 isAppRunning 当恢复门槛：pid 回填/进程组判定偶发
    // 为假时，客体明明还挂在宿主却被拒恢复，随后 launch URL
    // 把它带回底下、桌面又盖住。先按真实视图恢复，恢复完
    // 再验真实可见性，失败才走正常启动。
    UIView *guestView = state.guestView;
    state.minimizedByPlugin = NO;
    state.hiddenFallback = NO;
    state.dismissGeneration += 1;
    NSUInteger generation = state.dismissGeneration;
    state.transitioning = YES;
    if (!directly) {
        // 桌面同步盖在 LC 主窗口之上，快照克隆从图标展开到全屏；
        // 真实客体在底下恢复全屏，动画完才藏桌面露客体，不闪原生列表。
        // 直接进不盖桌面、不播快照，客体恢复完当场藏桌面露全屏。
        [[LCNPDesktopManager sharedManager]
            showDesktopUnderGuestWindow:guestView.window];
    }
    // 按官方 animateViewAppearance 恢复：先摘残留动画，再
    // hidden=NO、alpha=1、transform 归位、提父视图层级。
    // originalAlpha/originalTransform 可能是在最小化途中采的
    // alpha=0/scale=0.1，照它恢复就是整屏白雾/看不见客体。
    [guestView.layer removeAllAnimations];
    guestView.hidden = NO;
    guestView.alpha = 1.0;
    guestView.transform = CGAffineTransformIdentity;
    [guestView.superview bringSubviewToFront:guestView];
    [guestView setNeedsLayout];
    [guestView layoutIfNeeded];
    __weak typeof(self) weakSelf = self;
    void (^finishRestore)(void) = ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf == nil) return;
        state.transitioning = NO;
        if (state.dismissGeneration != generation) return;
        if ([strongSelf isGuestViewVisible:guestView]) {
            [strongSelf noteVisibleState:state];
            state.videoWasVisible = NO;
            [[LCNPDesktopManager sharedManager] guestReturnedToForeground];
            [strongSelf applyOrientationForState:state];
            [strongSelf resumeVideoForState:state];
            return;
        }
        // 恢复后客体仍不可见/进程已死：不藏桌面露白屏，标记
        // 藏起并走正常启动重新拉起（此时死客体判定会让
        // restore 返回 NO，不会循环恢复空壳）。直接进的兜底
        // 启动也保持直接进，不回头播打开动画。
        guestView.hidden = YES;
        state.hiddenFallback = YES;
        state.minimizedByPlugin = NO;
        [[LCNPDesktopManager sharedManager] showDesktopAfterGuestDismissed];
        if (directly) {
            [[LCNPDesktopManager sharedManager]
                launchAppDirectlyFromSwitcherOrDock:app];
        } else {
            [[LCNPDesktopManager sharedManager]
                launchAppFromFloatingDock:app];
        }
    };
    if (directly) {
        // 切换卡/竖列点进：不做快照克隆展开，客体已恢复全屏，
        // 当场验可见性并藏桌面，直接进应用。
        finishRestore();
        return YES;
    }
    CGRect fromFrame = CGRectIsEmpty(iconFrame)
        ? [self targetFrameForState:state] : iconFrame;
    CGRect toFrame = [guestView convertRect:guestView.bounds toView:nil];
    if (CGRectIsEmpty(toFrame)) toFrame = [UIScreen mainScreen].bounds;
    [self animateTransitionCloneForState:state
                               fromFrame:fromFrame
                                 toFrame:toFrame
                            cornerRadius:CGRectGetWidth(fromFrame) * 0.225
                              completion:finishRestore];
    return YES;
}

#pragma mark 经典客体回首页（悬浮球触发）

// 回首页失败/超时仍停在客体：统一收尾。清待露桌面标记（免得
// 下次宿主回前台误锁桌面）、撤覆盖层、复位标志；应用在前台时
// 解除视频盖着标记并恢复自动暂停的视频，手动播放不再被拦。
// 应用不在前台（回首页多半已成功、进程被接管）时不动视频标记，
// 切回前台的 DidBecomeActive 会恢复，绝不在后台出声。
- (void)failClassicReturn {
    self.classicOverlayWindow.hidden = YES;
    self.classicOverlayWindow = nil;
    self.classicReturning = NO;
    self.classicReturnIssued = NO;
    @try {
        NSUserDefaults *defaults = [LCNPEnv pluginDefaults];
        [defaults removeObjectForKey:[LCNPDefaultsPrefix
            stringByAppendingString:@"pendingHomeDesktop"]];
        [defaults synchronize];
    } @catch (NSException *exception) {
    }
    if ([UIApplication sharedApplication].applicationState ==
        UIApplicationStateActive) {
        [LCNPGuestVideoAutoPause cancelPauseAfterFailedClassicReturn];
    }
}

// 回首页已成功发出、只是宿主接管慢的超时收尾：只撤覆盖层
// 复位标志，绝不清 pendingHomeDesktop——宿主还没消费它，
// 清了之后回宿主会露 LC 原生列表而非插件桌面。视频只在
// 应用仍前台（覆盖层已撤、客体露出来）时恢复，不在后台出声。
- (void)finishClassicReturnAfterIssuedTimeout {
    self.classicOverlayWindow.hidden = YES;
    self.classicOverlayWindow = nil;
    self.classicReturning = NO;
    self.classicReturnIssued = NO;
    if ([UIApplication sharedApplication].applicationState ==
        UIApplicationStateActive) {
        [LCNPGuestVideoAutoPause cancelPauseAfterFailedClassicReturn];
    }
}

- (BOOL)classicReturnHomeFromFloatingBall {
    if (self.classicReturning) {
        return YES;
    }
    [LCNPGuestVideoAutoPause pauseNow];
    self.classicReturning = YES;
    self.classicReturnIssued = NO;
    // selected=ui 回宿主后 LC 原生列表必然在底下；先在共享 defaults
    // 记“待露插件桌面”，宿主桌面安装/回前台时消费并锁定显示，
    // 单击回首页最终只露插件桌面，不露原生列表。
    @try {
        NSUserDefaults *defaults = [LCNPEnv pluginDefaults];
        [defaults setBool:YES forKey:[LCNPDefaultsPrefix
            stringByAppendingString:@"pendingHomeDesktop"]];
        [defaults synchronize];
    } @catch (NSException *exception) {
    }
    self.classicReturnToken += 1;
    NSUInteger returnToken = self.classicReturnToken;
    // 超时兜底：3 秒后复位标志并撤覆盖层，不能让
    // classicReturning 永久卡死导致悬浮球回桌面失效。用 token
    // 防旧计时误伤新一次。已发出成功与未发出分开收尾：
    // 未发出才清 pending，已发出保留等宿主消费。
    __weak typeof(self) weakSelfForTimeout = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        __strong typeof(weakSelfForTimeout) timeoutSelf = weakSelfForTimeout;
        if (timeoutSelf == nil ||
            timeoutSelf.classicReturnToken != returnToken ||
            !timeoutSelf.classicReturning) {
            return;
        }
        if (timeoutSelf.classicReturnIssued) {
            [timeoutSelf finishClassicReturnAfterIssuedTimeout];
        } else {
            [timeoutSelf failClassicReturn];
        }
    });
    @try {
        UIWindowScene *scene = [LCNPEnv foregroundWindowScene];
        UIWindow *keyWindow = [LCNPEnv currentKeyWindow];
        if (scene == nil) {
            scene = keyWindow.windowScene;
        }
        UIView *snapshot = nil;
        if (keyWindow != nil) {
            snapshot = [keyWindow snapshotViewAfterScreenUpdates:NO];
        }
        if (scene == nil || snapshot == nil) {
            BOOL success = [LCNPEnv returnToHostHome];
            if (success) {
                self.classicReturnIssued = YES;
            } else {
                [self failClassicReturn];
            }
            return success;
        }

        CGRect screenBounds = scene.coordinateSpace.bounds;
        UIWindow *overlay = [[UIWindow alloc] initWithWindowScene:scene];
        LCNPApplyAppearanceModeToWindow(overlay);
        overlay.frame = screenBounds;
        overlay.windowLevel = UIWindowLevelStatusBar;
        overlay.backgroundColor = [UIColor clearColor];
        LCNPSceneRootViewController *overlayController =
            [[LCNPSceneRootViewController alloc] init];
        overlayController.view.backgroundColor = [UIColor clearColor];
        overlay.rootViewController = overlayController;
        self.classicOverlayWindow = overlay;

        UIVisualEffectView *backdrop = LCNPStyleGlass(LCNPCreateLiquidGlassBackdropView());
        backdrop.frame = screenBounds;
        backdrop.autoresizingMask =
            UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [overlayController.view addSubview:backdrop];

        snapshot.frame = screenBounds;
        snapshot.clipsToBounds = YES;
        [overlayController.view addSubview:snapshot];
        overlay.hidden = NO;

        __weak typeof(self) weakSelf = self;
        [UIView animateWithDuration:0.42
                              delay:0.0
             usingSpringWithDamping:0.88
              initialSpringVelocity:0.1
                            options:UIViewAnimationOptionBeginFromCurrentState
                         animations:^{
            CGAffineTransform scale = CGAffineTransformMakeScale(0.2, 0.2);
            CGAffineTransform move = CGAffineTransformMakeTranslation(
                0.0, CGRectGetHeight(screenBounds) * 0.38);
            snapshot.transform = CGAffineTransformConcat(scale, move);
            snapshot.alpha = 0.0;
            snapshot.layer.cornerRadius = 13.2;
        } completion:^(BOOL finished) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (strongSelf == nil) {
                return;
            }
            BOOL success = [LCNPEnv returnToHostHome];
            if (!success) {
                [strongSelf failClassicReturn];
                return;
            }
            strongSelf.classicReturnIssued = YES;
            // 成功后进程通常被宿主接管；若仍停留，兜底撤掉
            // 覆盖层，但不清 pending（宿主还没消费），视频
            // 只在仍前台时恢复，不在后台出声。
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                         (int64_t)(2.5 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                if (strongSelf.classicOverlayWindow == overlay) {
                    [strongSelf
                        finishClassicReturnAfterIssuedTimeout];
                }
            });
        }];
    } @catch (NSException *exception) {
        self.classicOverlayWindow.hidden = YES;
        self.classicOverlayWindow = nil;
        BOOL success = [LCNPEnv returnToHostHome];
        if (success) {
            self.classicReturnIssued = YES;
        } else {
            [self failClassicReturn];
        }
        // 返回值与实际发出结果一致，失败不报 YES。
        return success;
    }
    // 动画路径：已受理并将发出，成功与否在 completion 里
    // 按 issued/fail 收尾，此处返回 YES 表示已启动回首页。
    return YES;
}

@end
