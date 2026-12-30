// LCNPLog.h
// 崩溃日志：未捕获异常 + 关键信号落盘，设置页可看/复制/分享/清空。
// 面包屑记录关键路径，崩溃时一并写入。不记录凭据与完整 URL。

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface LCNPLog : NSObject

/// 宿主进程启动时装异常/信号处理器（只装一次）。
+ (void)installCrashHandlers;

/// 面包屑：短文本，勿带凭据/token/完整 URL 查询串。
+ (void)breadcrumb:(NSString *)message;

/// 日志目录 Documents/LC-iOSNative/logs/（不存在返回 nil）。
+ (nullable NSString *)logDirectoryPath;

/// 有未看的新崩溃日志时弹窗一次（查看直达日志页/知道了不再弹）。
+ (void)presentUnseenCrashAlertIfNeeded;

@end

/// 日志列表页（设置「关于更新 → 日志」进入）。
@interface LCNPLogListViewController : UITableViewController
@end

NS_ASSUME_NONNULL_END
