// LCNPLog.m
// 崩溃日志实现：
// - 未捕获异常：写 crash-<时间>.log（版本/异常名/原因/调用栈/
//   面包屑），再链式调用原处理器，不吞异常。
// - 信号（SIGSEGV/SIGABRT/SIGBUS/SIGILL/SIGFPE）：预开
//   crash-pending.log 的文件描述符，处理器只做 async-signal-safe
//   的 write（固定头 + 信号号 + 面包屑 C 缓冲），写完恢复默认
//   处理并重新 raise。下次启动把 pending 转正为 crash-<时间>.log。
// - 面包屑：内存 C 环形缓冲（信号路径可直接 write）+ 同步追加
//   breadcrumbs.log，上限清理旧文件（最多 20 个日志文件）。

#import "LCNPLog.h"
#import "LCNPCommon.h"
#import <fcntl.h>
#import <signal.h>
#import <string.h>
#import <unistd.h>

static NSUncaughtExceptionHandler *LCNPPreviousExceptionHandler = NULL;
static int LCNPLogSignalFD = -1;
static char LCNPLogSignalHeader[256] = {0};
static NSUInteger LCNPLogSignalHeaderLength = 0;
// 面包屑 C 缓冲：每行「HH:mm:ss 文本\n」，满了整体前移丢旧行。
static char LCNPBreadcrumbBuffer[8192] = {0};
static NSUInteger LCNPBreadcrumbLength = 0;
static BOOL LCNPLogInstalled = NO;
// 原信号处置（宿主/系统崩溃处理）：写完日志恢复原处置再 raise，
// 不吞宿主自己的崩溃处理。信号路径只读静态数组，async-signal-safe。
static struct sigaction LCNPLogPreviousActions[32];

static NSString *LCNPLogTimestamp(NSDate *date, NSString *format) {
    NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
    formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    formatter.dateFormat = format;
    return [formatter stringFromDate:date];
}

@implementation LCNPLog

+ (NSString *)logDirectoryPath {
    NSString *documents = [NSSearchPathForDirectoriesInDomains(
        NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
    if (documents.length == 0) return nil;
    return [[documents stringByAppendingPathComponent:@"LC-iOSNative"]
        stringByAppendingPathComponent:@"logs"];
}

+ (NSString *)ensureLogDirectory {
    NSString *dir = [self logDirectoryPath];
    if (dir.length == 0) return nil;
    [[NSFileManager defaultManager] createDirectoryAtPath:dir
        withIntermediateDirectories:YES attributes:nil error:NULL];
    return dir;
}

/// 清理：日志文件最多留 20 个（按修改时间删旧），单个超 512KB 删。
+ (void)pruneLogFiles {
    NSString *dir = [self logDirectoryPath];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString *> *names = [fm contentsOfDirectoryAtPath:dir
                                                         error:NULL];
    NSMutableArray<NSString *> *logs = [NSMutableArray array];
    for (NSString *name in names) {
        if ([name hasSuffix:@".log"]) [logs addObject:name];
    }
    [logs sortUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        NSDate *da = [fm attributesOfItemAtPath:
            [dir stringByAppendingPathComponent:a] error:NULL]
            [NSFileModificationDate];
        NSDate *db = [fm attributesOfItemAtPath:
            [dir stringByAppendingPathComponent:b] error:NULL]
            [NSFileModificationDate];
        return [db compare:da ?: [NSDate distantPast]];
    }];
    for (NSUInteger i = 0; i < logs.count; i++) {
        NSString *path = [dir stringByAppendingPathComponent:logs[i]];
        NSNumber *size = [fm attributesOfItemAtPath:path error:NULL]
            [NSFileSize];
        if (i >= 20 || size.unsignedLongLongValue > 512 * 1024) {
            [fm removeItemAtPath:path error:NULL];
        }
    }
}

+ (void)breadcrumb:(NSString *)message {
    if (message.length == 0) return;
    NSString *line = [NSString stringWithFormat:@"%@ %@\n",
        LCNPLogTimestamp([NSDate date], @"HH:mm:ss"), message];
    const char *utf8 = line.UTF8String;
    NSUInteger length = strlen(utf8);
    @synchronized (self) {
        if (length >= sizeof(LCNPBreadcrumbBuffer)) {
            length = sizeof(LCNPBreadcrumbBuffer) - 1;
        }
        if (LCNPBreadcrumbLength + length >=
                sizeof(LCNPBreadcrumbBuffer)) {
            NSUInteger drop = LCNPBreadcrumbLength + length -
                sizeof(LCNPBreadcrumbBuffer) + 1024;
            if (drop >= LCNPBreadcrumbLength) {
                LCNPBreadcrumbLength = 0;
            } else {
                memmove(LCNPBreadcrumbBuffer,
                        LCNPBreadcrumbBuffer + drop,
                        LCNPBreadcrumbLength - drop);
                LCNPBreadcrumbLength -= drop;
            }
        }
        memcpy(LCNPBreadcrumbBuffer + LCNPBreadcrumbLength, utf8, length);
        LCNPBreadcrumbLength += length;
    }
    NSString *dir = [self ensureLogDirectory];
    if (dir.length == 0) return;
    NSString *path = [dir stringByAppendingPathComponent:
        @"breadcrumbs.log"];
    NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:path];
    if (handle == nil) {
        [[NSFileManager defaultManager] createFileAtPath:path
            contents:nil attributes:nil];
        handle = [NSFileHandle fileHandleForWritingAtPath:path];
    }
    @try {
        [handle seekToEndOfFile];
        [handle writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
        [handle closeFile];
    } @catch (NSException *exception) {
    }
}

+ (NSString *)breadcrumbText {
    @synchronized (self) {
        return [[NSString alloc] initWithBytes:LCNPBreadcrumbBuffer
            length:LCNPBreadcrumbLength
          encoding:NSUTF8StringEncoding] ?: @"";
    }
}

static void LCNPLogSignalHandler(int sig) {
    if (LCNPLogSignalFD >= 0) {
        if (LCNPLogSignalHeaderLength > 0) {
            (void)write(LCNPLogSignalFD, LCNPLogSignalHeader,
                        LCNPLogSignalHeaderLength);
        }
        const char prefix[] = "signal: ";
        (void)write(LCNPLogSignalFD, prefix, sizeof(prefix) - 1);
        char digits[16];
        int value = sig;
        int count = 0;
        if (value == 0) digits[count++] = '0';
        char reversed[16];
        int rcount = 0;
        while (value > 0) {
            reversed[rcount++] = (char)('0' + value % 10);
            value /= 10;
        }
        while (rcount > 0) digits[count++] = reversed[--rcount];
        digits[count++] = '\n';
        (void)write(LCNPLogSignalFD, digits, (size_t)count);
        const char crumbs[] = "breadcrumbs:\n";
        (void)write(LCNPLogSignalFD, crumbs, sizeof(crumbs) - 1);
        if (LCNPBreadcrumbLength > 0) {
            (void)write(LCNPLogSignalFD, LCNPBreadcrumbBuffer,
                        LCNPBreadcrumbLength);
        }
        (void)fsync(LCNPLogSignalFD);
    }
    if (sig > 0 && sig < 32) {
        sigaction(sig, &LCNPLogPreviousActions[sig], NULL);
    } else {
        signal(sig, SIG_DFL);
    }
    raise(sig);
}

static void LCNPLogExceptionHandler(NSException *exception) {
    @try {
        NSString *dir = [LCNPLog ensureLogDirectory];
        if (dir.length > 0) {
            NSString *name = [NSString stringWithFormat:@"crash-%@.log",
                LCNPLogTimestamp([NSDate date], @"yyyyMMdd-HHmmss")];
            NSString *body = [NSString stringWithFormat:
                @"LC-iOSNative v%@ 崩溃日志\n时间: %@\n异常: %@\n原因: %@\n"
                @"调用栈:\n%@\nbreadcrumbs:\n%@",
                LCNPVersion,
                LCNPLogTimestamp([NSDate date], @"yyyy-MM-dd HH:mm:ss"),
                exception.name ?: @"", exception.reason ?: @"",
                [exception.callStackSymbols
                    componentsJoinedByString:@"\n"] ?: @"",
                [LCNPLog breadcrumbText]];
            [body writeToFile:[dir stringByAppendingPathComponent:name]
                atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        }
    } @catch (NSException *ignored) {
    }
    if (LCNPPreviousExceptionHandler != NULL) {
        LCNPPreviousExceptionHandler(exception);
    }
}

+ (void)installCrashHandlers {
    if (LCNPLogInstalled) return;
    LCNPLogInstalled = YES;
    NSString *dir = [self ensureLogDirectory];
    if (dir.length == 0) return;
    NSFileManager *fm = [NSFileManager defaultManager];
    // 上次信号崩溃留下的 pending 转正。
    NSString *pending = [dir stringByAppendingPathComponent:
        @"crash-pending.log"];
    NSNumber *pendingSize = [fm attributesOfItemAtPath:pending
                                                 error:NULL][NSFileSize];
    if (pendingSize.unsignedLongLongValue > 0) {
        NSString *name = [NSString stringWithFormat:@"crash-%@.log",
            LCNPLogTimestamp([NSDate date], @"yyyyMMdd-HHmmss")];
        [fm moveItemAtPath:pending
                    toPath:[dir stringByAppendingPathComponent:name]
                     error:NULL];
    }
    [self pruneLogFiles];
    // 预开信号日志 fd 与固定头（信号路径只 write，不拼字符串）。
    NSString *header = [NSString stringWithFormat:
        @"LC-iOSNative v%@ 崩溃日志\n启动时间: %@\n",
        LCNPVersion,
        LCNPLogTimestamp([NSDate date], @"yyyy-MM-dd HH:mm:ss")];
    const char *headerUTF8 = header.UTF8String;
    LCNPLogSignalHeaderLength =
        MIN(strlen(headerUTF8), sizeof(LCNPLogSignalHeader) - 1);
    memcpy(LCNPLogSignalHeader, headerUTF8, LCNPLogSignalHeaderLength);
    LCNPLogSignalFD = open(pending.fileSystemRepresentation,
                           O_WRONLY | O_CREAT | O_TRUNC, 0644);
    LCNPPreviousExceptionHandler = NSGetUncaughtExceptionHandler();
    NSSetUncaughtExceptionHandler(LCNPLogExceptionHandler);
    int signals[] = {SIGSEGV, SIGABRT, SIGBUS, SIGILL, SIGFPE};
    for (NSUInteger i = 0; i < sizeof(signals) / sizeof(signals[0]); i++) {
        struct sigaction action;
        memset(&action, 0, sizeof(action));
        action.sa_handler = LCNPLogSignalHandler;
        sigemptyset(&action.sa_mask);
        if (signals[i] > 0 && signals[i] < 32) {
            sigaction(signals[i], &action,
                      &LCNPLogPreviousActions[signals[i]]);
        } else {
            sigaction(signals[i], &action, NULL);
        }
    }
    [self breadcrumb:@"插件启动，崩溃日志已装"];
}

+ (NSString *)newestCrashFileName {
    NSString *dir = [self logDirectoryPath];
    NSArray<NSString *> *names = [[NSFileManager defaultManager]
        contentsOfDirectoryAtPath:dir error:NULL];
    NSString *newest = nil;
    for (NSString *name in names) {
        if ([name hasPrefix:@"crash-"] && [name hasSuffix:@".log"] &&
            ![name isEqualToString:@"crash-pending.log"] &&
            (newest == nil || [name compare:newest] == NSOrderedDescending)) {
            newest = name;
        }
    }
    return newest;
}

+ (void)presentUnseenCrashAlertIfNeeded {
    NSString *newest = [self newestCrashFileName];
    if (newest.length == 0) return;
    NSUserDefaults *defaults = [LCNPEnv pluginDefaults];
    NSString *seenKey = [LCNPDefaultsPrefix
        stringByAppendingString:@"log.lastSeenCrash"];
    if ([[defaults stringForKey:seenKey] isEqualToString:newest]) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(2.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        UIWindow *window = nil;
        for (UIWindowScene *scene in
             UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            for (UIWindow *candidate in ((UIWindowScene *)scene).windows) {
                if (candidate.isKeyWindow &&
                    candidate.rootViewController != nil) {
                    window = candidate;
                    break;
                }
            }
            if (window != nil) break;
        }
        UIViewController *presenter = window.rootViewController;
        while (presenter.presentedViewController != nil) {
            presenter = presenter.presentedViewController;
        }
        if (presenter == nil) return;
        void (^markSeen)(void) = ^{
            [defaults setObject:newest forKey:seenKey];
            [defaults synchronize];
        };
        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:@"上次闪退已记录日志"
                message:@"点「查看日志」可复制或分享日志发给小弟检查。"
                preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"查看日志"
            style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
                markSeen();
                LCNPLogListViewController *list =
                    [[LCNPLogListViewController alloc] init];
                if ([presenter isKindOfClass:
                        [UINavigationController class]]) {
                    [(UINavigationController *)presenter
                        pushViewController:list animated:YES];
                } else {
                    UINavigationController *nav =
                        [[UINavigationController alloc]
                            initWithRootViewController:list];
                    list.navigationItem.leftBarButtonItem =
                        [[UIBarButtonItem alloc]
                            initWithBarButtonSystemItem:
                                UIBarButtonSystemItemClose
                            target:list action:@selector(lcnp_closeLogList)];
                    [presenter presentViewController:nav animated:YES
                                          completion:nil];
                }
            }]];
        [alert addAction:[UIAlertAction actionWithTitle:@"知道了"
            style:UIAlertActionStyleCancel handler:^(UIAlertAction *a) {
                markSeen();
            }]];
        [presenter presentViewController:alert animated:YES completion:nil];
    });
}

@end

#pragma mark - 日志列表/详情页

@interface LCNPLogDetailViewController : UIViewController
@property (nonatomic, copy) NSString *fileName;
@property (nonatomic, copy) NSString *content;
@end

@implementation LCNPLogDetailViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = self.fileName;
    self.view.backgroundColor = [UIColor systemBackgroundColor];
    UITextView *textView = [[UITextView alloc] initWithFrame:self.view.bounds];
    textView.autoresizingMask =
        UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    textView.editable = NO;
    textView.font = [UIFont monospacedSystemFontOfSize:11
        weight:UIFontWeightRegular];
    textView.text = self.content.length > 0 ? self.content : @"（空）";
    [self.view addSubview:textView];
    self.navigationItem.rightBarButtonItems = @[
        [[UIBarButtonItem alloc]
            initWithBarButtonSystemItem:UIBarButtonSystemItemAction
            target:self action:@selector(shareLog)],
        [[UIBarButtonItem alloc] initWithTitle:@"复制"
            style:UIBarButtonItemStylePlain
            target:self action:@selector(copyLog)],
    ];
}

- (void)copyLog {
    [UIPasteboard generalPasteboard].string = self.content ?: @"";
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"已复制" message:nil
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好"
        style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)shareLog {
    UIActivityViewController *share = [[UIActivityViewController alloc]
        initWithActivityItems:@[self.content ?: @""]
        applicationActivities:nil];
    share.popoverPresentationController.barButtonItem =
        self.navigationItem.rightBarButtonItems.firstObject;
    [self presentViewController:share animated:YES completion:nil];
}

@end

@interface LCNPLogListViewController ()
@property (nonatomic, strong) NSArray<NSString *> *fileNames;
@end

@implementation LCNPLogListViewController

- (instancetype)init {
    return [super initWithStyle:UITableViewStyleInsetGrouped];
}

- (void)lcnp_closeLogList {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"日志";
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithTitle:@"清空" style:UIBarButtonItemStylePlain
        target:self action:@selector(clearLogs)];
    [self reloadFiles];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self reloadFiles];
}

- (void)reloadFiles {
    NSString *dir = [LCNPLog logDirectoryPath];
    NSArray<NSString *> *names = [[NSFileManager defaultManager]
        contentsOfDirectoryAtPath:dir error:NULL];
    NSMutableArray<NSString *> *logs = [NSMutableArray array];
    for (NSString *name in names) {
        if ([name hasSuffix:@".log"] &&
            ![name isEqualToString:@"crash-pending.log"]) {
            [logs addObject:name];
        }
    }
    [logs sortUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        return [b compare:a];
    }];
    self.fileNames = logs;
    [self.tableView reloadData];
}

- (void)clearLogs {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"清空全部日志？"
            message:@"崩溃日志与面包屑都会删除。"
            preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"清空"
        style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
            NSString *dir = [LCNPLog logDirectoryPath];
            NSFileManager *fm = [NSFileManager defaultManager];
            for (NSString *name in weakSelf.fileNames) {
                [fm removeItemAtPath:
                    [dir stringByAppendingPathComponent:name] error:NULL];
            }
            [weakSelf reloadFiles];
        }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消"
        style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (NSInteger)tableView:(UITableView *)tableView
    numberOfRowsInSection:(NSInteger)section {
    return MAX((NSInteger)self.fileNames.count, 1);
}

- (UITableViewCell *)tableView:(UITableView *)tableView
    cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView
        dequeueReusableCellWithIdentifier:@"LCNPLogCell"];
    if (cell == nil) {
        cell = [[UITableViewCell alloc]
            initWithStyle:UITableViewCellStyleSubtitle
          reuseIdentifier:@"LCNPLogCell"];
    }
    if (indexPath.row >= (NSInteger)self.fileNames.count) {
        cell.textLabel.text = @"暂无日志";
        cell.detailTextLabel.text = @"闪退后日志会出现在这里";
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        cell.accessoryType = UITableViewCellAccessoryNone;
        return cell;
    }
    NSString *name = self.fileNames[indexPath.row];
    NSString *path = [[LCNPLog logDirectoryPath]
        stringByAppendingPathComponent:name];
    NSNumber *size = [[NSFileManager defaultManager]
        attributesOfItemAtPath:path error:NULL][NSFileSize];
    cell.textLabel.text = name;
    cell.detailTextLabel.text = [NSString stringWithFormat:@"%.1f KB",
        size.unsignedLongLongValue / 1024.0];
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return cell;
}

- (void)tableView:(UITableView *)tableView
    didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.row >= (NSInteger)self.fileNames.count) return;
    NSString *name = self.fileNames[indexPath.row];
    NSString *path = [[LCNPLog logDirectoryPath]
        stringByAppendingPathComponent:name];
    LCNPLogDetailViewController *detail =
        [[LCNPLogDetailViewController alloc] init];
    detail.fileName = name;
    detail.content = [NSString stringWithContentsOfFile:path
        encoding:NSUTF8StringEncoding error:NULL] ?: @"（读不到）";
    [self.navigationController pushViewController:detail animated:YES];
}

- (BOOL)tableView:(UITableView *)tableView
    canEditRowAtIndexPath:(NSIndexPath *)indexPath {
    return indexPath.row < (NSInteger)self.fileNames.count;
}

- (void)tableView:(UITableView *)tableView
    commitEditingStyle:(UITableViewCellEditingStyle)editingStyle
     forRowAtIndexPath:(NSIndexPath *)indexPath {
    if (editingStyle != UITableViewCellEditingStyleDelete ||
        indexPath.row >= (NSInteger)self.fileNames.count) return;
    NSString *path = [[LCNPLog logDirectoryPath]
        stringByAppendingPathComponent:self.fileNames[indexPath.row]];
    [[NSFileManager defaultManager] removeItemAtPath:path error:NULL];
    [self reloadFiles];
}

@end
