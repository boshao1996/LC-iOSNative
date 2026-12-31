// LCNPPet.m
// 宠物商店实现（自有代码，格式照两个免费源的公开包结构）：
// - Codex Pets：GET codex-pets.net/api/pets 目录，下载 zip 内
//   pet.json + spritesheet.webp（8 列精灵图，待机为第 0 行 6 帧）。
// - Clawd 官方：raw.githubusercontent.com 的 catalog-v1.json 目录，
//   主题 zip 内 theme.json 的 states.idle 指向待机动画资源
//   （实测目录 idle 分布：apng、动态 webp、svg CSS 动画）。
//   优先选 ImageIO 可解的待机动画；只有 svg 时用 WKWebView
//   渲染逐帧截图存 PNG 帧序列。主题包可达上百 MB，只用 Range 抽
//   theme.json 与 idle 资源两件，不整包下载；Range 不支持时
//   才整包下载抽取。
// 网络兜底：GitHub/raw 地址复用设置里现成的 GitHub 加速代理
// 候选（LCNPGitHubProxyCandidateURLs，含测速排序与自动轮换）；
// codex-pets.net 不是 GitHub 域名、那套前缀代理实测不通
// （gh-proxy 回 404），改走通用 HTTPS 前缀代理兜底（与三合一
// 同款三条），直连优先、失败依次换线路。
// 形象存 Documents/LC-iOSNative/pets/<源>-<id>/，选择存插件
// defaults。下载校验：大小上限、zip 结构、清单 id、图片可解码，
// 任一不过不落盘、不改当前形象。

#import "LCNPPet.h"
#import "LCNPCommon.h"
#import "LCNPLog.h"
#import <ImageIO/ImageIO.h>
#import <WebKit/WebKit.h>
#import <PhotosUI/PhotosUI.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <zlib.h>
#import <string.h>

NSString *const LCNPPetSelectionDidChangeNotification =
    @"LCNPPetSelectionDidChange";

static NSString *const LCNPPetCodexBase = @"https://codex-pets.net";
static NSString *const LCNPPetClawdCatalog =
    @"https://raw.githubusercontent.com/rullerzhou-afk/clawd-themes/main/catalog-v1.json";

static NSError *LCNPPetError(NSString *message) {
    return [NSError errorWithDomain:@"LCNPPet" code:1
        userInfo:@{NSLocalizedDescriptionKey: message}];
}

static BOOL LCNPPetValidId(NSString *petId) {
    if (![petId isKindOfClass:[NSString class]] ||
        petId.length == 0 || petId.length > 64) return NO;
    NSCharacterSet *allowed = [NSCharacterSet
        characterSetWithCharactersInString:
            @"abcdefghijklmnopqrstuvwxyz0123456789-_"];
    return [petId rangeOfCharacterFromSet:[allowed invertedSet]].location ==
        NSNotFound;
}

#pragma mark - 存储与选择

/// 宠物文件必须存应用组容器：客体进程（单任务 global 副本、
/// 多任务客体容器重定向）里 Documents 是客体自己的，读不到
/// 宿主 Documents 里的形象，进应用就回落圆球、回桌面才恢复
/// （真机实证）。应用组宿主/客体共享；取不到才退 Documents。
static NSString *LCNPPetDocumentsRootDirectory(void) {
    NSString *documents = [NSSearchPathForDirectoriesInDomains(
        NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
    if (documents.length == 0) return nil;
    return [[documents stringByAppendingPathComponent:@"LC-iOSNative"]
        stringByAppendingPathComponent:@"pets"];
}

static NSString *LCNPPetRootDirectory(void) {
    static NSString *cachedRoot = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSString *root = nil;
        @try {
            Class utils = NSClassFromString(@"LCSharedUtils");
            SEL selector = NSSelectorFromString(@"appGroupID");
            NSString *groupID = nil;
            if (utils != nil && [utils respondsToSelector:selector]) {
                groupID = [utils performSelector:selector];
            }
            if ([groupID isKindOfClass:[NSString class]] &&
                groupID.length > 0) {
                NSURL *base = [[NSFileManager defaultManager]
                    containerURLForSecurityApplicationGroupIdentifier:
                        groupID];
                if (base.path.length > 0) {
                    root = [[base.path
                        stringByAppendingPathComponent:@"LC-iOSNative"]
                        stringByAppendingPathComponent:@"pets"];
                }
            }
        } @catch (NSException *exception) {
            root = nil;
        }
        if (root.length == 0) root = LCNPPetDocumentsRootDirectory();
        cachedRoot = [root copy];
        // 旧版形象在宿主 Documents：仅宿主进程、后台异步迁到
        // 应用组，绝不在启动/首帧路径同步拷贝阻塞。客体不迁
        // （其 Documents 为空），迁移完成前读取回落旧位置。
        // 只迁缺失项，不覆盖新数据。
        NSString *legacy = LCNPPetDocumentsRootDirectory();
        NSString *rootCopy = [cachedRoot copy];
        if (rootCopy.length > 0 && legacy.length > 0 &&
            ![rootCopy isEqualToString:legacy] &&
            [LCNPEnv isHostProcess]) {
          dispatch_async(dispatch_get_global_queue(
              QOS_CLASS_UTILITY, 0), ^{
            NSString *cachedRoot = rootCopy;
            NSFileManager *fm = [NSFileManager defaultManager];
            NSArray<NSString *> *items =
                [fm contentsOfDirectoryAtPath:legacy error:NULL];
            if (items.count > 0) {
                [fm createDirectoryAtPath:cachedRoot
                    withIntermediateDirectories:YES
                                     attributes:nil error:NULL];
                for (NSString *item in items) {
                    if ([item hasPrefix:@"."]) continue;
                    NSString *dst = [cachedRoot
                        stringByAppendingPathComponent:item];
                    if (![fm fileExistsAtPath:dst]) {
                        [fm copyItemAtPath:
                            [legacy stringByAppendingPathComponent:item]
                                    toPath:dst error:NULL];
                    }
                }
                [LCNPLog breadcrumb:
                    @"宠物形象已迁移到应用组容器（客体可读）"];
            }
          });
        }
    });
    return cachedRoot;
}

static NSString *LCNPPetDirectoryForKey(NSString *key) {
    NSString *root = LCNPPetRootDirectory();
    if (root.length == 0 || key.length == 0) return nil;
    NSString *dir = [root stringByAppendingPathComponent:key];
    // 应用组还没有（迁移未发生）时回落旧 Documents 位置，
    // 宿主桌面不因迁移时机丢形象。
    if (![[NSFileManager defaultManager] fileExistsAtPath:dir]) {
        NSString *legacy = LCNPPetDocumentsRootDirectory();
        NSString *legacyDir = legacy.length > 0
            ? [legacy stringByAppendingPathComponent:key] : nil;
        if (legacyDir.length > 0 &&
            [[NSFileManager defaultManager]
                fileExistsAtPath:legacyDir]) {
            return legacyDir;
        }
    }
    return dir;
}

static NSString *LCNPPetSelectedKey(void) {
    id value = [[LCNPEnv pluginDefaults] objectForKey:
        [LCNPDefaultsPrefix stringByAppendingString:@"pet.selected"]];
    return [value isKindOfClass:[NSString class]] &&
        [(NSString *)value length] > 0 ? value : nil;
}

static void LCNPPetSetSelected(NSString *key, NSString *name) {
    NSUserDefaults *defaults = [LCNPEnv pluginDefaults];
    NSString *keyName =
        [LCNPDefaultsPrefix stringByAppendingString:@"pet.selected"];
    NSString *nameName =
        [LCNPDefaultsPrefix stringByAppendingString:@"pet.selectedName"];
    if (key.length > 0) {
        [defaults setObject:key forKey:keyName];
        [defaults setObject:name ?: @"" forKey:nameName];
    } else {
        [defaults removeObjectForKey:keyName];
        [defaults removeObjectForKey:nameName];
    }
    [defaults synchronize];
    [[NSNotificationCenter defaultCenter]
        postNotificationName:LCNPPetSelectionDidChangeNotification
                      object:nil];
}

static NSDictionary *LCNPPetMetaForKey(NSString *key) {
    NSString *dir = LCNPPetDirectoryForKey(key);
    if (dir.length == 0) return nil;
    NSData *data = [NSData dataWithContentsOfFile:
        [dir stringByAppendingPathComponent:@"meta.json"]];
    id json = data.length > 0
        ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL]
        : nil;
    return [json isKindOfClass:[NSDictionary class]] ? json : nil;
}

static BOOL LCNPPetIsInstalled(NSString *key) {
    NSDictionary *meta = LCNPPetMetaForKey(key);
    NSString *asset = meta[@"asset"];
    if (![asset isKindOfClass:[NSString class]] || asset.length == 0) {
        return NO;
    }
    NSString *path = [LCNPPetDirectoryForKey(key)
        stringByAppendingPathComponent:asset.lastPathComponent];
    return [[NSFileManager defaultManager] fileExistsAtPath:path];
}

#pragma mark - 网络（复用 GitHub 加速 + Codex 通用代理兜底）

/// 候选地址：GitHub/raw 走现成加速代理候选（开关关/非 GitHub
/// 返回空则直连）；codex-pets.net 直连优先、通用前缀代理兜底。
static NSArray<NSString *> *LCNPPetCandidateURLs(NSString *original) {
    if (original.length == 0) return @[];
    NSArray<NSString *> *github =
        LCNPGitHubProxyCandidateURLs(original);
    if (github.count > 0) return github;
    NSURL *url = [NSURL URLWithString:original];
    if (![url.host.lowercaseString isEqualToString:@"codex-pets.net"]) {
        return @[original];
    }
    NSString *encoded = [original
        stringByAddingPercentEncodingWithAllowedCharacters:
            [NSCharacterSet URLQueryAllowedCharacterSet]];
    // URLQueryAllowed 不编码 & = ?，代理的 url 参数会被截断，补编码。
    encoded = [[encoded stringByReplacingOccurrencesOfString:@"&"
                                                   withString:@"%26"]
        stringByReplacingOccurrencesOfString:@"=" withString:@"%3D"];
    encoded = [encoded stringByReplacingOccurrencesOfString:@"?"
                                                   withString:@"%3F"];
    return @[original,
             [@"https://cors.eu.org/" stringByAppendingString:original],
             [@"https://api.codetabs.com/v1/proxy?quest="
                 stringByAppendingString:encoded],
             [@"https://api.allorigins.win/raw?url="
                 stringByAppendingString:encoded]];
}

/// 下载进度回调：stage 阶段文案，received 已收字节，
/// total 总字节（-1 未知）。主线程调用。
typedef void (^LCNPPetProgressBlock)(NSString *stage,
                                     int64_t received, int64_t total);

static NSError *LCNPPetCancelledError(void) {
    return [NSError errorWithDomain:@"LCNPPet" code:2
        userInfo:@{NSLocalizedDescriptionKey: @"已取消。"}];
}
static BOOL LCNPPetIsCancelled(NSError *error) {
    return [error.domain isEqualToString:@"LCNPPet"] && error.code == 2;
}

/// 一次可取消、带真实进度的拉取（候选地址依次重试）。
/// 用 delegate 数据任务收 didReceiveData 算已收字节，
/// 总量取响应 expectedContentLength（未知为 -1）。
@interface LCNPPetFetchOperation : NSObject <NSURLSessionDataDelegate>
@property (nonatomic, strong) NSArray<NSString *> *candidates;
@property (nonatomic, assign) NSTimeInterval timeout;
@property (nonatomic, assign) int64_t rangeStart; // -1 = 整包
@property (nonatomic, assign) NSUInteger rangeLength;
@property (nonatomic, copy) NSString *stage;
@property (nonatomic, copy) LCNPPetProgressBlock progress;
@property (nonatomic, copy) BOOL (^validate)(NSData *data);
@property (nonatomic, copy) void (^completion)(NSData *_Nullable data,
                                               BOOL whole,
                                               NSError *_Nullable error);
@property (nonatomic, assign) NSUInteger index;
@property (nonatomic, strong) NSURLSession *session;
@property (nonatomic, strong) NSURLSessionDataTask *task;
@property (nonatomic, strong) NSMutableData *buffer;
@property (nonatomic, assign) NSInteger status;
@property (nonatomic, assign) int64_t expected;
@property (nonatomic, assign) BOOL cancelled;
@property (nonatomic, assign) BOOL finished;
- (void)start;
- (void)cancel;
@end

/// 宠物加载结果面包屑：同结果只记一次，切换/回落原因变化才记。
static void LCNPPetLogLoadResult(NSString *key, NSString *result) {
    static NSString *lastSignature = nil;
    NSString *signature = [NSString stringWithFormat:@"%@|%@",
        key ?: @"(none)", result ?: @""];
    @synchronized ([LCNPPet class]) {
        if ([lastSignature isEqualToString:signature]) return;
        lastSignature = [signature copy];
    }
    [LCNPLog breadcrumb:[NSString stringWithFormat:
        @"宠物加载 选中=%@ %@", key ?: @"(未选)", result]];
}

@implementation LCNPPetFetchOperation

- (void)start {
    if (self.candidates.count == 0) {
        [self finishWithData:nil whole:NO
                       error:LCNPPetError(@"地址无效。")];
        return;
    }
    [self attemptAtIndex:0];
}

- (void)attemptAtIndex:(NSUInteger)index {
    self.index = index;
    self.buffer = [NSMutableData data];
    self.status = 0;
    self.expected = -1;
    if (self.progress) self.progress(self.stage, 0, -1);
    NSMutableURLRequest *request = [NSMutableURLRequest
        requestWithURL:[NSURL URLWithString:self.candidates[index]]];
    request.timeoutInterval = self.timeout;
    if (self.rangeStart >= 0) {
        [request setValue:[NSString stringWithFormat:@"bytes=%lld-%lld",
            self.rangeStart,
            self.rangeStart + (int64_t)self.rangeLength - 1]
            forHTTPHeaderField:@"Range"];
    }
    NSURLSessionConfiguration *config =
        [NSURLSessionConfiguration defaultSessionConfiguration];
    config.timeoutIntervalForRequest = self.timeout;
    self.session = [NSURLSession sessionWithConfiguration:config
        delegate:self delegateQueue:[NSOperationQueue mainQueue]];
    self.task = [self.session dataTaskWithRequest:request];
    [self.task resume];
}

- (void)cancel {
    if (self.finished || self.cancelled) return;
    self.cancelled = YES;
    if (self.task != nil) {
        [self.task cancel]; // didCompleteWithError 收尾
    } else {
        [self finishWithData:nil whole:NO
                       error:LCNPPetCancelledError()];
    }
}

- (void)finishWithData:(NSData *)data whole:(BOOL)whole
                 error:(NSError *)error {
    if (self.finished) return;
    self.finished = YES;
    [self.session invalidateAndCancel];
    self.session = nil;
    self.task = nil;
    void (^completion)(NSData *, BOOL, NSError *) = self.completion;
    self.completion = nil;
    self.progress = nil;
    self.validate = nil;
    if (completion) completion(data, whole, error);
}

- (void)URLSession:(NSURLSession *)session
          dataTask:(NSURLSessionDataTask *)dataTask
didReceiveResponse:(NSURLResponse *)response
 completionHandler:(void (^)(NSURLSessionResponseDisposition))handler {
    self.status = [response isKindOfClass:[NSHTTPURLResponse class]]
        ? [(NSHTTPURLResponse *)response statusCode] : 0;
    self.expected = response.expectedContentLength;
    if (self.progress) {
        self.progress(self.stage, 0, self.expected);
    }
    handler(NSURLSessionResponseAllow);
}

- (void)URLSession:(NSURLSession *)session
          dataTask:(NSURLSessionDataTask *)dataTask
    didReceiveData:(NSData *)data {
    [self.buffer appendData:data];
    if (self.progress) {
        self.progress(self.stage, (int64_t)self.buffer.length,
                      self.expected);
    }
}

- (void)URLSession:(NSURLSession *)session
              task:(NSURLSessionTask *)task
didCompleteWithError:(NSError *)error {
    if (self.cancelled ||
        (error != nil && error.code == NSURLErrorCancelled)) {
        [self finishWithData:nil whole:NO
                       error:LCNPPetCancelledError()];
        return;
    }
    BOOL whole = NO;
    BOOL ok = NO;
    if (error == nil && self.buffer.length > 0) {
        if (self.rangeStart >= 0) {
            ok = self.status == 206 || self.status == 200;
            whole = self.status == 200;
        } else {
            ok = self.status == 200 &&
                (self.validate == nil || self.validate(self.buffer));
        }
    }
    if (ok) {
        [self finishWithData:[self.buffer copy] whole:whole error:nil];
    } else if (self.index + 1 < self.candidates.count) {
        [self.session invalidateAndCancel];
        self.session = nil;
        self.task = nil;
        [self attemptAtIndex:self.index + 1];
    } else {
        NSString *detail = error.localizedDescription ?:
            [NSString stringWithFormat:@"HTTP %ld", (long)self.status];
        NSString *message = self.rangeStart >= 0
            ? [NSString stringWithFormat:
                @"下载失败（%@），请换网络后重试。", detail]
            : [NSString stringWithFormat:
                @"直连与加速代理均失败（%@），"
                 "请换网络或代理节点后重试，或先用另一个源。", detail];
        [self finishWithData:nil whole:NO error:LCNPPetError(message)];
    }
}

@end

/// 安装取消令牌：串起多段拉取与 SVG 渲染，点取消停当前段、
/// 后续段不再启动。
@interface LCNPPetCancelToken : NSObject
@property (nonatomic, assign) BOOL cancelled;
@property (nonatomic, strong) LCNPPetFetchOperation *operation;
@property (nonatomic, copy) void (^onCancel)(void);
- (void)cancel;
@end

@implementation LCNPPetCancelToken
- (void)cancel {
    if (self.cancelled) return;
    self.cancelled = YES;
    [self.operation cancel];
    if (self.onCancel) self.onCancel();
}
@end

/// 依次试候选地址拉数据；HTTP 200 且校验块通过才算成功。
/// validate 为 nil 时只看状态码。completion 在主线程。
static LCNPPetFetchOperation *LCNPPetFetchDataProgress(
        NSString *original, NSTimeInterval timeout, NSString *stage,
        LCNPPetProgressBlock progress,
        BOOL (^validate)(NSData *data),
        void (^completion)(NSData *_Nullable data,
                           NSError *_Nullable error)) {
    LCNPPetFetchOperation *operation = [[LCNPPetFetchOperation alloc] init];
    operation.candidates = LCNPPetCandidateURLs(original);
    operation.timeout = timeout;
    operation.rangeStart = -1;
    operation.stage = stage ?: @"下载中";
    operation.progress = progress;
    operation.validate = validate;
    operation.completion = ^(NSData *data, BOOL whole, NSError *error) {
        completion(data, error);
    };
    [operation start];
    return operation;
}

static void LCNPPetFetchData(NSString *original,
                             NSTimeInterval timeout,
                             BOOL (^validate)(NSData *data),
                             void (^completion)(NSData *_Nullable data,
                                                NSError *_Nullable error)) {
    LCNPPetFetchDataProgress(original, timeout, nil, nil,
                             validate, completion);
}

#pragma mark - zip 抽取（中央目录 + raw inflate）

static uint16_t LCNPPetRead16(const uint8_t *p) {
    return (uint16_t)(p[0] | (p[1] << 8));
}
static uint32_t LCNPPetRead32(const uint8_t *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) |
        ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static NSData *LCNPPetInflate(NSData *data, NSUInteger expected) {
    if (data.length == 0 || expected == 0 || expected > 512 * 1024 * 1024) {
        return nil;
    }
    NSMutableData *out = [NSMutableData dataWithLength:expected];
    z_stream stream;
    memset(&stream, 0, sizeof(stream));
    stream.next_in = (Bytef *)data.bytes;
    stream.avail_in = (uInt)data.length;
    stream.next_out = out.mutableBytes;
    stream.avail_out = (uInt)expected;
    if (inflateInit2(&stream, -MAX_WBITS) != Z_OK) return nil;
    int result = inflate(&stream, Z_FINISH);
    NSUInteger produced = stream.total_out;
    inflateEnd(&stream);
    if ((result != Z_OK && result != Z_STREAM_END) ||
        produced != expected) {
        return nil;
    }
    return out;
}

/// 解析中央目录：返回 [{name, method, comp, uncomp, offset}]。
static NSArray<NSDictionary *> *LCNPPetZipEntries(NSData *zip) {
    const uint8_t *bytes = zip.bytes;
    NSUInteger length = zip.length;
    if (length < 22) return nil;
    NSUInteger eocd = NSNotFound;
    NSUInteger scan = MIN(length, 22 + 65536);
    for (NSUInteger i = length - 22 + 1; i-- > length - scan;) {
        if (LCNPPetRead32(bytes + i) == 0x06054b50) { eocd = i; break; }
    }
    if (eocd == NSNotFound) return nil;
    NSUInteger count = LCNPPetRead16(bytes + eocd + 10);
    NSUInteger cdOffset = LCNPPetRead32(bytes + eocd + 16);
    if (count == 0 || count > 4096 || cdOffset >= length) return nil;
    NSMutableArray *entries = [NSMutableArray array];
    NSUInteger pos = cdOffset;
    for (NSUInteger i = 0; i < count; i++) {
        if (pos + 46 > length ||
            LCNPPetRead32(bytes + pos) != 0x02014b50) return nil;
        uint16_t method = LCNPPetRead16(bytes + pos + 10);
        uint32_t comp = LCNPPetRead32(bytes + pos + 20);
        uint32_t uncomp = LCNPPetRead32(bytes + pos + 24);
        uint16_t nameLen = LCNPPetRead16(bytes + pos + 28);
        uint16_t extraLen = LCNPPetRead16(bytes + pos + 30);
        uint16_t commentLen = LCNPPetRead16(bytes + pos + 32);
        uint32_t offset = LCNPPetRead32(bytes + pos + 42);
        if (pos + 46 + nameLen > length) return nil;
        NSString *name = [[NSString alloc]
            initWithBytes:bytes + pos + 46 length:nameLen
                 encoding:NSUTF8StringEncoding];
        if (name.length > 0 && ![name hasSuffix:@"/"]) {
            [entries addObject:@{
                @"name": name, @"method": @(method),
                @"comp": @(comp), @"uncomp": @(uncomp),
                @"offset": @(offset)}];
        }
        pos += 46 + nameLen + extraLen + commentLen;
    }
    return entries;
}


/// 只拿到包尾部数据时解析中央目录（偏移按全包算，不补零洞）。
static NSArray<NSDictionary *> *LCNPPetZipEntriesFromTail(NSData *tail,
                                                          NSUInteger total) {
    const uint8_t *bytes = tail.bytes;
    NSUInteger length = tail.length;
    if (length < 22 || total < length) return nil;
    NSUInteger tailStart = total - length;
    NSUInteger eocd = NSNotFound;
    for (NSUInteger i = length - 21; i-- > 0;) {
        if (LCNPPetRead32(bytes + i) == 0x06054b50) { eocd = i; break; }
    }
    if (eocd == NSNotFound) return nil;
    NSUInteger count = LCNPPetRead16(bytes + eocd + 10);
    NSUInteger cdOffset = LCNPPetRead32(bytes + eocd + 16);
    if (count == 0 || count > 4096 || cdOffset < tailStart ||
        cdOffset >= total) return nil;
    NSMutableArray *entries = [NSMutableArray array];
    NSUInteger pos = cdOffset - tailStart;
    for (NSUInteger i = 0; i < count; i++) {
        if (pos + 46 > length ||
            LCNPPetRead32(bytes + pos) != 0x02014b50) return nil;
        uint16_t method = LCNPPetRead16(bytes + pos + 10);
        uint32_t comp = LCNPPetRead32(bytes + pos + 20);
        uint32_t uncomp = LCNPPetRead32(bytes + pos + 24);
        uint16_t nameLen = LCNPPetRead16(bytes + pos + 28);
        uint16_t extraLen = LCNPPetRead16(bytes + pos + 30);
        uint16_t commentLen = LCNPPetRead16(bytes + pos + 32);
        uint32_t offset = LCNPPetRead32(bytes + pos + 42);
        if (pos + 46 + nameLen > length) return nil;
        NSString *name = [[NSString alloc]
            initWithBytes:bytes + pos + 46 length:nameLen
                 encoding:NSUTF8StringEncoding];
        if (name.length > 0 && ![name hasSuffix:@"/"]) {
            [entries addObject:@{
                @"name": name, @"method": @(method),
                @"comp": @(comp), @"uncomp": @(uncomp),
                @"offset": @(offset)}];
        }
        pos += 46 + nameLen + extraLen + commentLen;
    }
    return entries;
}

/// 从整包数据里抽一个条目（按完整名或文件名匹配）。
static NSData *LCNPPetZipExtract(NSData *zip, NSDictionary *entry) {
    const uint8_t *bytes = zip.bytes;
    NSUInteger offset = [entry[@"offset"] unsignedIntegerValue];
    NSUInteger comp = [entry[@"comp"] unsignedIntegerValue];
    NSUInteger uncomp = [entry[@"uncomp"] unsignedIntegerValue];
    if (offset + 30 > zip.length ||
        LCNPPetRead32(bytes + offset) != 0x04034b50) return nil;
    NSUInteger nameLen = LCNPPetRead16(bytes + offset + 26);
    NSUInteger extraLen = LCNPPetRead16(bytes + offset + 28);
    NSUInteger start = offset + 30 + nameLen + extraLen;
    if (start + comp > zip.length) return nil;
    NSData *raw = [zip subdataWithRange:NSMakeRange(start, comp)];
    NSUInteger method = [entry[@"method"] unsignedIntegerValue];
    if (method == 0) return raw.length == uncomp ? raw : nil;
    if (method == 8) return LCNPPetInflate(raw, uncomp);
    return nil;
}

static NSDictionary *LCNPPetZipFind(NSArray<NSDictionary *> *entries,
                                    NSString *fileName) {
    for (NSDictionary *entry in entries) {
        if ([entry[@"name"] isEqualToString:fileName] ||
            [[entry[@"name"] lastPathComponent] isEqualToString:fileName]) {
            return entry;
        }
    }
    return nil;
}

#pragma mark - 动画帧解码

/// 通用动画图（apng/动态 webp/gif）拆帧，缩到最长边 192，
/// 帧数封顶 90（超了等距抽帧、时长按抽样倍数放大）。
static BOOL LCNPPetDecodeAnimated(NSData *data,
                                  NSArray<UIImage *> **outFrames,
                                  NSArray<NSNumber *> **outDelays) {
    CGImageSourceRef source = CGImageSourceCreateWithData(
        (__bridge CFDataRef)data, NULL);
    if (source == NULL) return NO;
    NSUInteger count = CGImageSourceGetCount(source);
    if (count == 0) { CFRelease(source); return NO; }
    NSUInteger stride = count > 90 ? (count + 89) / 90 : 1;
    NSDictionary *thumbOptions = @{
        (id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
        (id)kCGImageSourceThumbnailMaxPixelSize: @192,
        (id)kCGImageSourceCreateThumbnailWithTransform: @YES};
    NSMutableArray<UIImage *> *frames = [NSMutableArray array];
    NSMutableArray<NSNumber *> *delays = [NSMutableArray array];
    for (NSUInteger i = 0; i < count; i += stride) {
        CGImageRef image = CGImageSourceCreateThumbnailAtIndex(
            source, i, (__bridge CFDictionaryRef)thumbOptions);
        if (image == NULL) continue;
        [frames addObject:[UIImage imageWithCGImage:image]];
        CGImageRelease(image);
        double delay = 0.1;
        NSDictionary *props = (__bridge_transfer NSDictionary *)
            CGImageSourceCopyPropertiesAtIndex(source, i, NULL);
        for (NSString *dictKey in @[(id)kCGImagePropertyPNGDictionary,
                                    (id)kCGImagePropertyWebPDictionary,
                                    (id)kCGImagePropertyGIFDictionary]) {
            NSDictionary *dict = props[dictKey];
            NSNumber *value = dict[(id)kCGImagePropertyAPNGUnclampedDelayTime]
                ?: dict[(id)kCGImagePropertyAPNGDelayTime]
                ?: dict[@"UnclampedDelayTime"] ?: dict[@"DelayTime"];
            if ([value isKindOfClass:[NSNumber class]] &&
                value.doubleValue > 0.001) {
                delay = value.doubleValue;
                break;
            }
        }
        [delays addObject:@(MIN(MAX(delay, 0.03), 2.0) * stride)];
    }
    CFRelease(source);
    if (frames.count == 0) return NO;
    if (frames.count == 1) [delays setObject:@(1.0) atIndexedSubscript:0];
    *outFrames = frames;
    *outDelays = delays;
    return YES;
}

/// Codex 精灵图：8 列、格高 = 格宽×208/192，待机第 0 行 6 帧。
static BOOL LCNPPetDecodeCodexSheet(NSData *data,
                                    NSArray<UIImage *> **outFrames,
                                    NSArray<NSNumber *> **outDelays) {
    UIImage *sheet = [UIImage imageWithData:data];
    CGImageRef cg = sheet.CGImage;
    if (cg == NULL) return NO;
    NSUInteger width = CGImageGetWidth(cg);
    NSUInteger height = CGImageGetHeight(cg);
    if (width < 8 * 16 || width % 8 != 0) return NO;
    NSUInteger cellW = width / 8;
    NSUInteger cellH = cellW * 208 / 192;
    if (cellH == 0 || height < cellH) return NO;
    static NSArray<NSNumber *> *idleDelays = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        idleDelays = @[@0.28, @0.11, @0.11, @0.14, @0.14, @0.32];
    });
    NSMutableArray<UIImage *> *frames = [NSMutableArray array];
    for (NSUInteger col = 0; col < 6; col++) {
        CGImageRef cell = CGImageCreateWithImageInRect(cg,
            CGRectMake(col * cellW, 0, cellW, cellH));
        if (cell == NULL) return NO;
        [frames addObject:[UIImage imageWithCGImage:cell]];
        CGImageRelease(cell);
    }
    *outFrames = frames;
    *outDelays = idleDelays;
    return YES;
}

static BOOL LCNPPetDecodeAsset(NSString *path, NSString *source,
                               NSArray<UIImage *> **frames,
                               NSArray<NSNumber *> **delays) {
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (data.length == 0) return NO;
    if ([source isEqualToString:@"codex"]) {
        return LCNPPetDecodeCodexSheet(data, frames, delays);
    }
    return LCNPPetDecodeAnimated(data, frames, delays);
}

#pragma mark - 当前形象

@implementation LCNPPet

+ (NSString *)selectedPetName {
    if (LCNPPetSelectedKey().length == 0) return nil;
    id name = [[LCNPEnv pluginDefaults] objectForKey:
        [LCNPDefaultsPrefix stringByAppendingString:@"pet.selectedName"]];
    return [name isKindOfClass:[NSString class]] &&
        [(NSString *)name length] > 0 ? name : @"宠物";
}

+ (BOOL)selectedPetFrames:(NSArray<UIImage *> **)frames
                   delays:(NSArray<NSNumber *> **)delays {
    static NSString *cachedKey = nil;
    static NSArray<UIImage *> *cachedFrames = nil;
    static NSArray<NSNumber *> *cachedDelays = nil;
    NSString *key = LCNPPetSelectedKey();
    if (key.length == 0) {
        LCNPPetLogLoadResult(nil, @"未选宠物，圆球");
        return NO;
    }
    @synchronized (self) {
        if ([cachedKey isEqualToString:key] && cachedFrames.count > 0) {
            if (frames) *frames = cachedFrames;
            if (delays) *delays = cachedDelays;
            return YES;
        }
    }
    NSDictionary *meta = LCNPPetMetaForKey(key);
    NSString *asset = meta[@"asset"];
    NSString *source = meta[@"source"];
    if (![asset isKindOfClass:[NSString class]] ||
        ![source isKindOfClass:[NSString class]]) {
        LCNPPetLogLoadResult(key, @"形象文件缺失或损坏，回落圆球");
        return NO;
    }
    NSString *dir = LCNPPetDirectoryForKey(key);
    NSString *path = [dir stringByAppendingPathComponent:
        asset.lastPathComponent];
    NSArray<UIImage *> *decodedFrames = nil;
    NSArray<NSNumber *> *decodedDelays = nil;
    NSUInteger frameCount = [meta[@"frames"] unsignedIntegerValue];
    if (frameCount > 0) {
        // SVG 渲染落盘的 PNG 帧序列 frame-00.png…
        NSMutableArray<UIImage *> *frames = [NSMutableArray array];
        NSMutableArray<NSNumber *> *delays = [NSMutableArray array];
        double delay = [meta[@"delay"] doubleValue];
        if (delay < 0.03 || delay > 2.0) delay = 0.12;
        for (NSUInteger i = 0; i < frameCount; i++) {
            NSString *framePath = [dir stringByAppendingPathComponent:
                [NSString stringWithFormat:@"frame-%02lu.png",
                    (unsigned long)i]];
            UIImage *image = [UIImage imageWithContentsOfFile:framePath];
            if (image == nil) break;
            [frames addObject:image];
            [delays addObject:@(delay)];
        }
        if (frames.count == 0) {
            LCNPPetLogLoadResult(key, @"帧序列为空，回落圆球");
            return NO;
        }
        decodedFrames = frames;
        decodedDelays = delays;
    } else if (!LCNPPetDecodeAsset(path, source, &decodedFrames,
                                   &decodedDelays)) {
        LCNPPetLogLoadResult(key, @"形象解码失败，回落圆球");
        return NO;
    }
    @synchronized (self) {
        cachedKey = [key copy];
        cachedFrames = decodedFrames;
        cachedDelays = decodedDelays;
    }
    if (frames) *frames = decodedFrames;
    if (delays) *delays = decodedDelays;
    LCNPPetLogLoadResult(key, @"宠物形象加载成功");
    return YES;
}

@end

#pragma mark - 下载安装

/// 落盘：先写临时目录、校验可解码，再整目录换入。
static BOOL LCNPPetInstall(NSString *key, NSString *name,
                           NSString *source, NSString *assetName,
                           NSData *assetData, NSError **error) {
    NSString *root = LCNPPetRootDirectory();
    if (root.length == 0 || assetData.length == 0) {
        if (error) *error = LCNPPetError(@"形象数据为空。");
        return NO;
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:root withIntermediateDirectories:YES
                   attributes:nil error:NULL];
    NSString *staging = [root stringByAppendingPathComponent:
        [NSString stringWithFormat:@".staging-%@", NSUUID.UUID.UUIDString]];
    [fm createDirectoryAtPath:staging withIntermediateDirectories:YES
                   attributes:nil error:NULL];
    NSString *assetPath = [staging
        stringByAppendingPathComponent:assetName.lastPathComponent];
    BOOL ok = [assetData writeToFile:assetPath atomically:YES];
    NSArray<UIImage *> *frames = nil;
    NSArray<NSNumber *> *delays = nil;
    ok = ok && LCNPPetDecodeAsset(assetPath, source, &frames, &delays) &&
        frames.count > 0;
    if (ok) {
        NSDictionary *meta = @{@"name": name ?: @"", @"source": source,
                               @"asset": assetName.lastPathComponent};
        NSData *metaData = [NSJSONSerialization dataWithJSONObject:meta
                                                           options:0
                                                             error:NULL];
        ok = metaData.length > 0 && [metaData writeToFile:
            [staging stringByAppendingPathComponent:@"meta.json"]
                                               atomically:YES];
    }
    NSString *target = LCNPPetDirectoryForKey(key);
    if (ok) {
        [fm removeItemAtPath:target error:NULL];
        ok = [fm moveItemAtPath:staging toPath:target error:NULL];
    }
    if (!ok) {
        [fm removeItemAtPath:staging error:NULL];
        if (error) *error = LCNPPetError(@"形象校验失败，未安装。");
    }
    return ok;
}

/// SVG 待机动画（CSS @keyframes）渲染：WKWebView 离屏加载，
/// 按动画周期逐帧截图。目录实测机器猫/元气 Clawd 的 idle
/// 只有 svg，ImageIO 解不了，走这条路存 PNG 帧序列。
@interface LCNPPetSVGRenderer : NSObject <WKNavigationDelegate>
@property (nonatomic, strong) WKWebView *webView;
@property (nonatomic, strong) NSMutableArray<NSData *> *pngFrames;
@property (nonatomic, assign) NSUInteger targetFrames;
@property (nonatomic, assign) NSTimeInterval interval;
@property (nonatomic, assign) BOOL finished;
@property (nonatomic, copy) void (^done)(NSArray<NSData *> *_Nullable,
                                         NSTimeInterval,
                                         NSError *_Nullable);
@property (nonatomic, copy) void (^frameProgress)(NSUInteger doneFrames,
                                                  NSUInteger targetFrames);
- (void)startWithSVG:(NSString *)svg cycle:(NSTimeInterval)cycle;
- (void)cancel;
@end

static NSMutableArray<LCNPPetSVGRenderer *> *LCNPPetActiveRenderers(void) {
    static NSMutableArray *renderers = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ renderers = [NSMutableArray array]; });
    return renderers;
}

@implementation LCNPPetSVGRenderer

- (void)cancel {
    [self finishWithError:LCNPPetCancelledError()];
}

- (void)finishWithError:(NSError *)error {
    if (self.finished) return;
    self.finished = YES;
    [self.webView removeFromSuperview];
    self.webView.navigationDelegate = nil;
    void (^done)(NSArray<NSData *> *, NSTimeInterval, NSError *) = self.done;
    self.done = nil;
    NSArray<NSData *> *frames = error == nil && self.pngFrames.count > 0
        ? [self.pngFrames copy] : nil;
    [LCNPPetActiveRenderers() removeObject:self];
    if (done) {
        done(frames, self.interval,
             frames ? nil : (error ?: LCNPPetError(
                 @"SVG 形象渲染失败，未安装。")));
    }
}

- (void)startWithSVG:(NSString *)svg cycle:(NSTimeInterval)cycle {
    self.pngFrames = [NSMutableArray array];
    self.targetFrames = 24;
    self.interval = cycle / (NSTimeInterval)self.targetFrames;
    WKWebViewConfiguration *config = [[WKWebViewConfiguration alloc] init];
    self.webView = [[WKWebView alloc]
        initWithFrame:CGRectMake(-300, -300, 240, 240)
        configuration:config];
    self.webView.opaque = NO;
    self.webView.backgroundColor = [UIColor clearColor];
    self.webView.scrollView.scrollEnabled = NO;
    self.webView.userInteractionEnabled = NO;
    self.webView.navigationDelegate = self;
    UIWindow *window = nil;
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *candidate in [(UIWindowScene *)scene windows]) {
            if (candidate.isKeyWindow) { window = candidate; break; }
        }
        if (window) break;
    }
    if (window == nil) {
        [self finishWithError:LCNPPetError(@"当前无窗口，SVG 形象渲染失败。")];
        return;
    }
    [window addSubview:self.webView];
    NSString *html = [NSString stringWithFormat:
        @"<html><head><meta name='viewport' content='width=240'>"
         "<style>html,body{margin:0;padding:0;background:transparent}"
         "svg{width:240px;height:240px;display:block}</style></head>"
         "<body>%@</body></html>", svg];
    [self.webView loadHTMLString:html baseURL:nil];
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(20 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [weakSelf finishWithError:
            LCNPPetError(@"SVG 形象渲染超时，未安装。")];
    });
}

- (void)webView:(WKWebView *)webView
    didFinishNavigation:(WKNavigation *)navigation {
    // 等首帧动画跑起来再开始截图。
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(0.3 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [weakSelf captureNext];
    });
}

- (void)webView:(WKWebView *)webView
    didFailNavigation:(WKNavigation *)navigation
            withError:(NSError *)error {
    [self finishWithError:LCNPPetError(@"SVG 形象加载失败，未安装。")];
}

- (void)captureNext {
    if (self.finished) return;
    if (self.pngFrames.count >= self.targetFrames) {
        [self finishWithError:nil];
        return;
    }
    WKSnapshotConfiguration *config = [[WKSnapshotConfiguration alloc] init];
    config.rect = CGRectMake(0, 0, 240, 240);
    config.snapshotWidth = @240;
    __weak typeof(self) weakSelf = self;
    [self.webView takeSnapshotWithConfiguration:config
        completionHandler:^(UIImage *image, NSError *error) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf == nil || strongSelf.finished) return;
        NSData *png = image ? UIImagePNGRepresentation(image) : nil;
        if (png.length == 0) {
            [strongSelf finishWithError:
                LCNPPetError(@"SVG 形象截图失败，未安装。")];
            return;
        }
        [strongSelf.pngFrames addObject:png];
        if (strongSelf.frameProgress) {
            strongSelf.frameProgress(strongSelf.pngFrames.count,
                                     strongSelf.targetFrames);
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
            (int64_t)(strongSelf.interval * NSEC_PER_SEC)),
            dispatch_get_main_queue(), ^{
                [strongSelf captureNext];
            });
    }];
}

@end

/// 从 SVG 的 CSS 里估动画周期：取最大 animation 时长，
/// 夹在 2~4 秒（呼吸/眨眼类待机动画都在这个量级）。
static NSTimeInterval LCNPPetSVGCycle(NSString *svg) {
    NSRegularExpression *regex = [NSRegularExpression
        regularExpressionWithPattern:@"([0-9]+(?:\\.[0-9]+)?)s\\b"
        options:0 error:NULL];
    double best = 0;
    for (NSTextCheckingResult *match in
         [regex matchesInString:svg options:0
                          range:NSMakeRange(0, svg.length)]) {
        double value = [[svg substringWithRange:
            [match rangeAtIndex:1]] doubleValue];
        if (value > best && value <= 10.0) best = value;
    }
    if (best < 2.0) best = 3.2;
    return MIN(best, 4.0);
}

static void LCNPPetRenderSVG(NSData *svgData,
    LCNPPetCancelToken *token, LCNPPetProgressBlock progress,
    void (^done)(NSArray<NSData *> *_Nullable, NSTimeInterval,
                 NSError *_Nullable)) {
    if (token.cancelled) { done(nil, 0, LCNPPetCancelledError()); return; }
    if (progress) progress(@"渲染中", 0, 24);
    NSString *svg = [[NSString alloc] initWithData:svgData
                                          encoding:NSUTF8StringEncoding];
    if (svg.length == 0 ||
        [svg rangeOfString:@"<svg"].location == NSNotFound) {
        done(nil, 0, LCNPPetError(@"SVG 形象文件损坏，未安装。"));
        return;
    }
    // 去掉脚本标签，只渲染图形与 CSS 动画。
    NSRegularExpression *script = [NSRegularExpression
        regularExpressionWithPattern:@"<script[\\s\\S]*?</script>"
        options:NSRegularExpressionCaseInsensitive error:NULL];
    svg = [script stringByReplacingMatchesInString:svg options:0
        range:NSMakeRange(0, svg.length) withTemplate:@""];
    LCNPPetSVGRenderer *renderer = [[LCNPPetSVGRenderer alloc] init];
    renderer.done = done;
    renderer.frameProgress = ^(NSUInteger doneFrames, NSUInteger target) {
        if (progress) progress(@"渲染中", (int64_t)doneFrames,
                               (int64_t)target);
    };
    token.onCancel = ^{ [renderer cancel]; };
    [LCNPPetActiveRenderers() addObject:renderer];
    [renderer startWithSVG:svg cycle:LCNPPetSVGCycle(svg)];
}

/// PNG 帧序列落盘（SVG 渲染产物），meta 记帧数与帧间隔。
static BOOL LCNPPetInstallFrames(NSString *key, NSString *name,
                                 NSString *source,
                                 NSArray<NSData *> *pngFrames,
                                 NSTimeInterval delay,
                                 NSError **error) {
    NSString *root = LCNPPetRootDirectory();
    if (root.length == 0 || pngFrames.count == 0) {
        if (error) *error = LCNPPetError(@"形象数据为空。");
        return NO;
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:root withIntermediateDirectories:YES
                   attributes:nil error:NULL];
    NSString *staging = [root stringByAppendingPathComponent:
        [NSString stringWithFormat:@".staging-%@", NSUUID.UUID.UUIDString]];
    [fm createDirectoryAtPath:staging withIntermediateDirectories:YES
                   attributes:nil error:NULL];
    BOOL ok = YES;
    for (NSUInteger i = 0; i < pngFrames.count && ok; i++) {
        NSString *path = [staging stringByAppendingPathComponent:
            [NSString stringWithFormat:@"frame-%02lu.png",
                (unsigned long)i]];
        ok = [pngFrames[i] writeToFile:path atomically:YES] &&
            [UIImage imageWithContentsOfFile:path] != nil;
    }
    if (ok) {
        NSDictionary *meta = @{@"name": name ?: @"", @"source": source,
            @"asset": @"frame-00.png", @"frames": @(pngFrames.count),
            @"delay": @(delay)};
        NSData *metaData = [NSJSONSerialization dataWithJSONObject:meta
                                                           options:0
                                                             error:NULL];
        ok = metaData.length > 0 && [metaData writeToFile:
            [staging stringByAppendingPathComponent:@"meta.json"]
                                               atomically:YES];
    }
    NSString *target = LCNPPetDirectoryForKey(key);
    if (ok) {
        [fm removeItemAtPath:target error:NULL];
        ok = [fm moveItemAtPath:staging toPath:target error:NULL];
    }
    if (!ok) {
        [fm removeItemAtPath:staging error:NULL];
        if (error) *error = LCNPPetError(@"形象校验失败，未安装。");
    }
    return ok;
}

static void LCNPPetInstallCodex(NSDictionary *entry,
                                LCNPPetCancelToken *token,
                                LCNPPetProgressBlock progress,
                                void (^done)(NSError *_Nullable)) {
    NSString *url = entry[@"url"];
    token.operation = LCNPPetFetchDataProgress(url, 60.0, @"下载中",
        progress, ^BOOL(NSData *data) {
        return data.length > 4 && memcmp(data.bytes, "PK\x03\x04", 4) == 0;
    }, ^(NSData *data, NSError *error) {
        if (data.length == 0) { done(error); return; }
        dispatch_async(dispatch_get_global_queue(
            QOS_CLASS_USER_INITIATED, 0), ^{
            NSError *installError = nil;
            NSArray *entries = LCNPPetZipEntries(data);
            NSDictionary *sheetEntry =
                LCNPPetZipFind(entries, @"spritesheet.webp");
            NSDictionary *jsonEntry = LCNPPetZipFind(entries, @"pet.json");
            NSData *sheet = sheetEntry
                ? LCNPPetZipExtract(data, sheetEntry) : nil;
            NSData *jsonData = jsonEntry
                ? LCNPPetZipExtract(data, jsonEntry) : nil;
            id manifest = jsonData.length > 0
                ? [NSJSONSerialization JSONObjectWithData:jsonData
                                                  options:0 error:NULL]
                : nil;
            BOOL ok = sheet.length > 0 &&
                [manifest isKindOfClass:[NSDictionary class]] &&
                [manifest[@"id"] isEqual:entry[@"id"]];
            if (ok) {
                ok = LCNPPetInstall(entry[@"key"], entry[@"name"],
                                    @"codex", @"spritesheet.webp",
                                    sheet, &installError);
            } else {
                installError = LCNPPetError(@"宠物包校验失败，未安装。");
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                done(ok ? nil : installError);
            });
        });
    });
}

/// Range 拉一段（GitHub 释放地址重定向到 CDN，支持 Range）。
/// 服务器不支持（回 200 整包）时返回整包并标记 whole。
static LCNPPetFetchOperation *LCNPPetFetchRange(
        NSString *url, NSUInteger start, NSUInteger length,
        NSString *stage, LCNPPetProgressBlock progress,
        void (^done)(NSData *_Nullable data, BOOL whole,
                     NSError *_Nullable error)) {
    LCNPPetFetchOperation *operation = [[LCNPPetFetchOperation alloc] init];
    operation.candidates = LCNPPetCandidateURLs(url);
    operation.timeout = 60.0;
    operation.rangeStart = (int64_t)start;
    operation.rangeLength = length;
    operation.stage = stage ?: @"下载中";
    operation.progress = progress;
    operation.completion = done;
    [operation start];
    return operation;
}

/// 按条目信息 Range 抽取单个文件（先拉本地头算数据起点）。
static void LCNPPetExtractRemoteEntry(NSString *url, NSDictionary *entry,
                                      LCNPPetCancelToken *token,
                                      NSString *stage, int64_t base,
                                      int64_t total,
                                      LCNPPetProgressBlock progress,
                                      void (^done)(NSData *_Nullable,
                                                   NSError *_Nullable)) {
    if (token.cancelled) { done(nil, LCNPPetCancelledError()); return; }
    NSUInteger offset = [entry[@"offset"] unsignedIntegerValue];
    NSUInteger comp = [entry[@"comp"] unsignedIntegerValue];
    NSUInteger uncomp = [entry[@"uncomp"] unsignedIntegerValue];
    NSUInteger method = [entry[@"method"] unsignedIntegerValue];
    if (comp == 0 || uncomp == 0 || uncomp > 256 * 1024 * 1024) {
        done(nil, LCNPPetError(@"主题文件大小异常。"));
        return;
    }
    // 本地头 30 + 文件名 + extra（预留 1KB），一次拉齐头+数据。
    NSUInteger fetchLength = 30 + 1024 + comp;
    token.operation = LCNPPetFetchRange(url, offset, fetchLength, stage,
        ^(NSString *st, int64_t received, int64_t expected) {
            if (progress == nil) return;
            int64_t totalOut = total;
            if (expected > 0) {
                totalOut = MAX(totalOut, base + expected);
            }
            progress(st, base + MAX(received, (int64_t)0), totalOut);
        },
        ^(NSData *data, BOOL whole, NSError *error) {
        if (data.length == 0) { done(nil, error); return; }
        dispatch_async(dispatch_get_global_queue(
            QOS_CLASS_USER_INITIATED, 0), ^{
            NSData *result = nil;
            if (whole) {
                result = LCNPPetZipExtract(data, entry);
            } else if (data.length >= 30 &&
                       LCNPPetRead32(data.bytes) == 0x04034b50) {
                NSUInteger nameLen = LCNPPetRead16(
                    (const uint8_t *)data.bytes + 26);
                NSUInteger extraLen = LCNPPetRead16(
                    (const uint8_t *)data.bytes + 28);
                NSUInteger start = 30 + nameLen + extraLen;
                if (start + comp <= data.length) {
                    NSData *raw = [data subdataWithRange:
                        NSMakeRange(start, comp)];
                    result = method == 0
                        ? (raw.length == uncomp ? raw : nil)
                        : (method == 8
                            ? LCNPPetInflate(raw, uncomp) : nil);
                }
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                done(result, result ? nil
                    : LCNPPetError(@"主题文件抽取失败。"));
            });
        });
    });
}

static void LCNPPetInstallClawd(NSDictionary *entry,
                                LCNPPetCancelToken *token,
                                LCNPPetProgressBlock progress,
                                void (^done)(NSError *_Nullable)) {
    NSString *url = entry[@"url"];
    NSUInteger total = [entry[@"bytes"] unsignedIntegerValue];
    if (total < 1024 || total > 512 * 1024 * 1024) {
        done(LCNPPetError(@"主题包大小异常。"));
        return;
    }
    // 先拉尾部 256KB 解析中央目录（条目多时目录可能更大，
    // 不够再整包兜底）。
    NSUInteger tailLength = MIN(total, 256 * 1024);
    token.operation = LCNPPetFetchRange(url, total - tailLength,
        tailLength, @"读取目录",
        ^(NSString *st, int64_t received, int64_t expected) {
            if (progress == nil) return;
            int64_t totalOut = (int64_t)tailLength;
            if (expected > 0) totalOut = MAX(totalOut, expected);
            progress(st, MAX(received, (int64_t)0), totalOut);
        },
        ^(NSData *tail, BOOL whole, NSError *error) {
        if (token.cancelled) { done(LCNPPetCancelledError()); return; }
        if (tail.length == 0) { done(error); return; }
        NSArray *entries = whole ? LCNPPetZipEntries(tail)
            : LCNPPetZipEntriesFromTail(tail, total);
        NSDictionary *themeEntry = LCNPPetZipFind(entries, @"theme.json");
        if (themeEntry == nil) {
            done(LCNPPetError(@"主题包目录解析失败，未安装。"));
            return;
        }
        void (^withTheme)(NSData *, NSError *) =
            ^(NSData *themeData, NSError *themeError) {
            id theme = themeData.length > 0
                ? [NSJSONSerialization JSONObjectWithData:themeData
                                                  options:0 error:NULL]
                : nil;
            NSDictionary *states = [theme isKindOfClass:[NSDictionary class]]
                ? theme[@"states"] : nil;
            id idle = [states isKindOfClass:[NSDictionary class]]
                ? states[@"idle"] : nil;
            // 候选：states.idle 全部 + idleAnimations 文件。
            // 目录实测 idle 有 apng/动态 webp/svg 三种：优先
            // ImageIO 可解的（克码人生 idle 是 svg 但待机动画
            // 有 apng），只有 svg 才走 WebKit 渲染帧序列。
            NSMutableArray<NSString *> *candidates =
                [NSMutableArray array];
            if ([idle isKindOfClass:[NSString class]]) {
                [candidates addObject:idle];
            } else if ([idle isKindOfClass:[NSArray class]]) {
                for (id file in idle) {
                    if ([file isKindOfClass:[NSString class]]) {
                        [candidates addObject:file];
                    }
                }
            }
            id idleAnimations = [theme isKindOfClass:[NSDictionary class]]
                ? theme[@"idleAnimations"] : nil;
            if ([idleAnimations isKindOfClass:[NSArray class]]) {
                for (id item in idleAnimations) {
                    id file = [item isKindOfClass:[NSDictionary class]]
                        ? item[@"file"] : nil;
                    if ([file isKindOfClass:[NSString class]]) {
                        [candidates addObject:file];
                    }
                }
            }
            NSSet<NSString *> *decodable = [NSSet setWithObjects:
                @"apng", @"webp", @"gif", @"png", @"jpg", @"jpeg", nil];
            NSString *idleFile = nil;
            NSString *svgFile = nil;
            for (NSString *file in candidates) {
                NSString *ext = file.pathExtension.lowercaseString;
                if (idleFile == nil && [decodable containsObject:ext]) {
                    idleFile = file;
                }
                if (svgFile == nil && [ext isEqualToString:@"svg"]) {
                    svgFile = file;
                }
            }
            BOOL useSVG = idleFile == nil && svgFile != nil;
            if (useSVG) idleFile = svgFile;
            [LCNPLog breadcrumb:[NSString stringWithFormat:
                @"Clawd 下载 %@ idle=%@ 格式=%@",
                entry[@"name"] ?: entry[@"id"] ?: @"?",
                idleFile ?: @"无",
                idleFile.pathExtension.lowercaseString ?: @"无"]];
            if (idleFile.length == 0) {
                NSString *ext = candidates.firstObject
                    .pathExtension.lowercaseString;
                [LCNPLog breadcrumb:[NSString stringWithFormat:
                    @"Clawd 下载失败 %@ 格式不支持 %@",
                    entry[@"name"] ?: @"?", ext ?: @"无"]];
                done(LCNPPetError([NSString stringWithFormat:
                    @"该形象的待机动画格式（%@）暂不支持。",
                    ext.length > 0 ? ext : @"未知"]));
                return;
            }
            NSDictionary *idleEntry = LCNPPetZipFind(entries,
                                                     idleFile.lastPathComponent);
            if (idleEntry == nil) {
                done(LCNPPetError(@"主题包缺待机动画文件，未安装。"));
                return;
            }
            void (^withAsset)(NSData *, NSError *) =
                ^(NSData *asset, NSError *assetError) {
                if (asset.length == 0) {
                    [LCNPLog breadcrumb:[NSString stringWithFormat:
                        @"Clawd 下载失败 %@ %@",
                        entry[@"name"] ?: @"?",
                        assetError.localizedDescription ?: @"数据为空"]];
                    done(assetError);
                    return;
                }
                if (useSVG) {
                    LCNPPetRenderSVG(asset, token, progress,
                        ^(NSArray<NSData *> *pngFrames,
                          NSTimeInterval delay, NSError *renderError) {
                        if (pngFrames.count == 0) {
                            [LCNPLog breadcrumb:[NSString
                                stringWithFormat:
                                @"Clawd 下载失败 %@ SVG 渲染 %@",
                                entry[@"name"] ?: @"?",
                                renderError.localizedDescription
                                    ?: @"无帧"]];
                            done(renderError);
                            return;
                        }
                        dispatch_async(dispatch_get_global_queue(
                            QOS_CLASS_USER_INITIATED, 0), ^{
                            NSError *installError = nil;
                            BOOL ok = LCNPPetInstallFrames(entry[@"key"],
                                entry[@"name"], @"clawd", pngFrames, delay,
                                &installError);
                            dispatch_async(dispatch_get_main_queue(), ^{
                                [LCNPLog breadcrumb:[NSString
                                    stringWithFormat:
                                    @"Clawd 下载%@ %@ SVG %@ %lu帧",
                                    ok ? @"成功" : @"失败",
                                    entry[@"name"] ?: @"?",
                                    ok ? @"" : (installError
                                        .localizedDescription ?: @""),
                                    ok ? (unsigned long)pngFrames.count
                                       : 0]];
                                done(ok ? nil : installError);
                            });
                        });
                    });
                    return;
                }
                dispatch_async(dispatch_get_global_queue(
                    QOS_CLASS_USER_INITIATED, 0), ^{
                    NSError *installError = nil;
                    BOOL ok = LCNPPetInstall(entry[@"key"], entry[@"name"],
                        @"clawd", idleFile.lastPathComponent, asset,
                        &installError);
                    NSUInteger frameCount = 0;
                    if (ok) {
                        CGImageSourceRef source =
                            CGImageSourceCreateWithData(
                                (__bridge CFDataRef)asset, NULL);
                        if (source) {
                            frameCount = CGImageSourceGetCount(source);
                            CFRelease(source);
                        }
                    }
                    dispatch_async(dispatch_get_main_queue(), ^{
                        [LCNPLog breadcrumb:[NSString stringWithFormat:
                            @"Clawd 下载%@ %@ %@ %lu帧",
                            ok ? @"成功" : @"失败",
                            entry[@"name"] ?: @"?",
                            ok ? idleFile.pathExtension.lowercaseString
                               : (installError.localizedDescription
                                      ?: @"校验失败"),
                            (unsigned long)frameCount]];
                        done(ok ? nil : installError);
                    });
                });
            };
            if (whole) {
                if (progress) progress(@"安装中", (int64_t)tail.length,
                                       (int64_t)tail.length);
                NSData *asset = LCNPPetZipExtract(tail, idleEntry);
                withAsset(asset, asset ? nil
                    : LCNPPetError(@"主题文件抽取失败。"));
            } else {
                int64_t themeFetch = 30 + 1024 +
                    (int64_t)[themeEntry[@"comp"] unsignedIntegerValue];
                int64_t idleFetch = 30 + 1024 +
                    (int64_t)[idleEntry[@"comp"] unsignedIntegerValue];
                int64_t base = (int64_t)tailLength + themeFetch;
                LCNPPetExtractRemoteEntry(url, idleEntry, token,
                    @"下载形象", base, base + idleFetch, progress,
                    withAsset);
            }
        };
        if (whole) {
            NSData *themeData = LCNPPetZipExtract(tail, themeEntry);
            withTheme(themeData, themeData ? nil
                : LCNPPetError(@"主题清单抽取失败。"));
        } else {
            int64_t themeFetch = 30 + 1024 +
                (int64_t)[themeEntry[@"comp"] unsignedIntegerValue];
            LCNPPetExtractRemoteEntry(url, themeEntry, token,
                @"读取清单", (int64_t)tailLength,
                (int64_t)tailLength + themeFetch, progress, withTheme);
        }
    });
}


#pragma mark - 自定义形象

/// 本地自定义形象列表：扫 pets/custom-* 的 meta。
static NSArray<NSDictionary *> *LCNPPetCustomEntries(void) {
    NSString *root = LCNPPetRootDirectory();
    NSArray<NSString *> *dirs = root.length > 0
        ? [[NSFileManager defaultManager]
            contentsOfDirectoryAtPath:root error:NULL] : nil;
    NSMutableArray<NSDictionary *> *entries = [NSMutableArray array];
    for (NSString *dir in dirs) {
        if (![dir hasPrefix:@"custom-"]) continue;
        NSDictionary *meta = LCNPPetMetaForKey(dir);
        NSString *name = meta[@"name"];
        if (![name isKindOfClass:[NSString class]] || name.length == 0) {
            continue;
        }
        [entries addObject:@{@"id": dir, @"name": name, @"key": dir,
                             @"detail": @"自定义", @"custom": @YES,
                             @"preview": @"", @"codex": @NO}];
    }
    [entries sortUsingComparator:^NSComparisonResult(
        NSDictionary *a, NSDictionary *b) {
        return [a[@"name"] compare:b[@"name"]];
    }];
    return entries;
}

/// 自定义数据安装：静态图/GIF/APNG/WebP 走 ImageIO 帧解码
/// （静态图 1 帧静止显示），SVG 走渲染帧序列，zip 抽
/// 第一个图片文件。大小上限 32MB。
static void LCNPPetInstallCustomData(NSData *data, NSString *name,
                                     NSString *extHint,
                                     LCNPPetCancelToken *token,
                                     LCNPPetProgressBlock progress,
                                     void (^done)(NSString *_Nullable key,
                                                  NSError *_Nullable)) {
    if (data.length == 0 || data.length > 32 * 1024 * 1024) {
        done(nil, LCNPPetError(@"图片为空或超过 32 MB，未导入。"));
        return;
    }
    NSString *key = [@"custom-" stringByAppendingString:
        [[NSUUID.UUID.UUIDString lowercaseString]
            stringByReplacingOccurrencesOfString:@"-" withString:@""]];
    NSString *ext = extHint.lowercaseString ?: @"";
    // zip：抽第一个图片条目（svg 优先动画格式在后）。
    if (data.length > 4 && memcmp(data.bytes, "PK\x03\x04", 4) == 0) {
        NSArray *entries = LCNPPetZipEntries(data);
        NSDictionary *picked = nil;
        for (NSString *want in @[@"apng", @"gif", @"webp", @"png",
                                 @"jpg", @"jpeg", @"svg"]) {
            for (NSDictionary *entry in entries) {
                NSString *entryName = entry[@"name"];
                if ([entryName isKindOfClass:[NSString class]] &&
                    [entryName.pathExtension.lowercaseString
                        isEqualToString:want]) { picked = entry; break; }
            }
            if (picked) break;
        }
        NSData *inner = picked ? LCNPPetZipExtract(data, picked) : nil;
        if (inner.length == 0) {
            [LCNPLog breadcrumb:@"自定义导入失败 zip 内无图片"];
            done(nil, LCNPPetError(@"压缩包里没有可用的图片，未导入。"));
            return;
        }
        data = inner;
        ext = [(NSString *)picked[@"name"] pathExtension].lowercaseString;
    }
    BOOL isSVG = [ext isEqualToString:@"svg"] ||
        (data.length > 0 &&
         [[[NSString alloc] initWithData:
            [data subdataWithRange:NSMakeRange(0, MIN(data.length, 512))]
            encoding:NSUTF8StringEncoding]
            rangeOfString:@"<svg"].location != NSNotFound);
    if (isSVG) {
        LCNPPetRenderSVG(data, token, progress,
            ^(NSArray<NSData *> *pngFrames,
                                 NSTimeInterval delay,
                                 NSError *renderError) {
            if (pngFrames.count == 0) {
                [LCNPLog breadcrumb:[NSString stringWithFormat:
                    @"自定义导入失败 SVG %@",
                    renderError.localizedDescription ?: @"无帧"]];
                done(nil, renderError);
                return;
            }
            dispatch_async(dispatch_get_global_queue(
                QOS_CLASS_USER_INITIATED, 0), ^{
                NSError *installError = nil;
                BOOL ok = LCNPPetInstallFrames(key, name, @"custom",
                                               pngFrames, delay,
                                               &installError);
                dispatch_async(dispatch_get_main_queue(), ^{
                    [LCNPLog breadcrumb:[NSString stringWithFormat:
                        @"自定义导入%@ %@ SVG %lu帧",
                        ok ? @"成功" : @"失败", name ?: @"?",
                        ok ? (unsigned long)pngFrames.count : 0]];
                    done(ok ? key : nil, ok ? nil : installError);
                });
            });
        });
        return;
    }
    if (ext.length == 0) ext = @"png";
    NSString *assetName = [@"custom." stringByAppendingString:ext];
    dispatch_async(dispatch_get_global_queue(
        QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *installError = nil;
        BOOL ok = LCNPPetInstall(key, name, @"custom", assetName, data,
                                 &installError);
        NSUInteger frameCount = 0;
        if (ok) {
            CGImageSourceRef source = CGImageSourceCreateWithData(
                (__bridge CFDataRef)data, NULL);
            if (source) {
                frameCount = CGImageSourceGetCount(source);
                CFRelease(source);
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            [LCNPLog breadcrumb:[NSString stringWithFormat:
                @"自定义导入%@ %@ %@ %lu帧",
                ok ? @"成功" : @"失败", name ?: @"?", ext,
                (unsigned long)frameCount]];
            done(ok ? key : nil, ok ? nil
                : LCNPPetError(@"图片格式不支持或损坏，未导入。"));
        });
    });
}

#pragma mark - 商店页

@interface LCNPPetStoreViewController () <UISearchBarDelegate,
    PHPickerViewControllerDelegate, UIDocumentPickerDelegate>
@property (nonatomic, strong) UISegmentedControl *sourceSegment;
@property (nonatomic, strong) UISearchBar *searchBar;
@property (nonatomic, strong) NSArray<NSDictionary *> *codexEntries;
@property (nonatomic, strong) NSArray<NSDictionary *> *clawdEntries;
@property (nonatomic, assign) NSInteger codexPage;
@property (nonatomic, assign) NSInteger codexTotalPages;
// 两源各自的加载状态与代次：共用一个 loading 时 Codex 在途
// 切到 Clawd 会被挡住不加载、状态文案还停在 Codex。
@property (nonatomic, assign) BOOL codexLoading;
@property (nonatomic, assign) BOOL clawdLoading;
@property (nonatomic, copy) NSString *codexStatus;
@property (nonatomic, copy) NSString *clawdStatus;
@property (nonatomic, assign) NSUInteger codexGeneration;
@property (nonatomic, assign) NSUInteger clawdGeneration;
@property (nonatomic, copy) NSString *downloadingKey;
@property (nonatomic, copy) NSString *downloadStage;
@property (nonatomic, assign) int64_t downloadReceived;
@property (nonatomic, assign) int64_t downloadTotal;
@property (nonatomic, strong) LCNPPetCancelToken *downloadToken;
@property (nonatomic, assign) NSTimeInterval lastProgressReload;
@property (nonatomic, strong) NSMutableDictionary<NSString *, UIImage *> *previewCache;
@property (nonatomic, strong) NSMutableSet<NSString *> *previewLoading;
@end

@implementation LCNPPetStoreViewController

- (instancetype)init {
    return [super initWithStyle:UITableViewStyleInsetGrouped];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"宠物商店";
    [LCNPLog breadcrumb:@"打开宠物商店"];
    self.previewCache = [NSMutableDictionary dictionary];
    self.previewLoading = [NSMutableSet set];
    self.codexEntries = @[];
    self.clawdEntries = @[];

    UIView *header = [[UIView alloc] initWithFrame:
        CGRectMake(0, 0, 0, 104)];
    self.sourceSegment = [[UISegmentedControl alloc]
        initWithItems:@[@"Codex Pets", @"Clawd 官方", @"自定义"]];
    self.sourceSegment.selectedSegmentIndex = 0;
    self.sourceSegment.translatesAutoresizingMaskIntoConstraints = NO;
    [self.sourceSegment addTarget:self
                           action:@selector(sourceChanged)
                 forControlEvents:UIControlEventValueChanged];
    [header addSubview:self.sourceSegment];
    self.searchBar = [[UISearchBar alloc] init];
    self.searchBar.placeholder = @"搜索宠物";
    self.searchBar.delegate = self;
    self.searchBar.searchBarStyle = UISearchBarStyleMinimal;
    self.searchBar.translatesAutoresizingMaskIntoConstraints = NO;
    [header addSubview:self.searchBar];
    [NSLayoutConstraint activateConstraints:@[
        [self.sourceSegment.topAnchor constraintEqualToAnchor:
            header.topAnchor constant:8],
        [self.sourceSegment.leadingAnchor constraintEqualToAnchor:
            header.leadingAnchor constant:16],
        [self.sourceSegment.trailingAnchor constraintEqualToAnchor:
            header.trailingAnchor constant:-16],
        [self.searchBar.topAnchor constraintEqualToAnchor:
            self.sourceSegment.bottomAnchor constant:4],
        [self.searchBar.leadingAnchor constraintEqualToAnchor:
            header.leadingAnchor constant:8],
        [self.searchBar.trailingAnchor constraintEqualToAnchor:
            header.trailingAnchor constant:-8],
    ]];
    self.tableView.tableHeaderView = header;
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemRefresh
                             target:self
                             action:@selector(refreshCatalog)];
    [self refreshCatalog];
}

- (BOOL)isCodexTab {
    return self.sourceSegment.selectedSegmentIndex == 0;
}

- (BOOL)isCustomTab {
    return self.sourceSegment.selectedSegmentIndex == 2;
}

- (NSArray<NSDictionary *> *)visibleEntries {
    NSString *query = [self.searchBar.text
        stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceCharacterSet]] ?: @"";
    NSArray<NSDictionary *> *raw = [self isCustomTab]
        ? LCNPPetCustomEntries()
        : [self isCodexTab] ? self.codexEntries : self.clawdEntries;
    if (query.length == 0 || [self isCodexTab]) return raw;
    NSMutableArray *filtered = [NSMutableArray array];
    for (NSDictionary *entry in raw) {
        if ([entry[@"name"] rangeOfString:query
            options:NSCaseInsensitiveSearch].location != NSNotFound ||
            [entry[@"id"] rangeOfString:query
            options:NSCaseInsensitiveSearch].location != NSNotFound) {
            [filtered addObject:entry];
        }
    }
    return filtered;
}

- (BOOL)currentLoading {
    if ([self isCustomTab]) return NO;
    return [self isCodexTab] ? self.codexLoading : self.clawdLoading;
}

- (NSString *)currentStatus {
    if ([self isCustomTab]) return nil;
    return [self isCodexTab] ? self.codexStatus : self.clawdStatus;
}

- (void)sourceChanged {
    [LCNPLog breadcrumb:[self isCustomTab] ? @"宠物商店切到自定义"
        : [self isCodexTab] ? @"宠物商店切到 Codex Pets"
        : @"宠物商店切到 Clawd 官方"];
    [self.tableView reloadData];
    if ([self isCustomTab]) return;
    // 已缓存列表直接显示；没缓存且没在途才拉（失败后切回
    // 该源也会重拉，手动刷新同理，不自动无限重试）。
    if ([self isCodexTab]) {
        if (self.codexEntries.count == 0 && !self.codexLoading) {
            [self loadCodexPage:1];
        }
    } else if (self.clawdEntries.count == 0 && !self.clawdLoading) {
        [self loadClawdCatalog];
    }
}

- (void)searchBarSearchButtonClicked:(UISearchBar *)searchBar {
    [searchBar resignFirstResponder];
    if ([self isCodexTab]) {
        self.codexPage = 0;
        self.codexEntries = @[];
        [self loadCodexPage:1];
    } else {
        [self.tableView reloadData];
    }
}

- (void)searchBar:(UISearchBar *)searchBar
    textDidChange:(NSString *)searchText {
    if (![self isCodexTab]) [self.tableView reloadData];
}

- (void)refreshCatalog {
    if ([self isCustomTab]) { [self.tableView reloadData]; return; }
    [LCNPLog breadcrumb:[self isCodexTab]
        ? @"宠物商店手动刷新 Codex Pets" : @"宠物商店手动刷新 Clawd 官方"];
    if ([self isCodexTab]) {
        self.codexPage = 0;
        self.codexEntries = @[];
        [self loadCodexPage:1];
    } else {
        self.clawdEntries = @[];
        [self loadClawdCatalog];
    }
}

- (void)setLoading:(BOOL)loading
            status:(NSString *)status
          forCodex:(BOOL)codex {
    if (codex) {
        self.codexLoading = loading;
        self.codexStatus = status;
    } else {
        self.clawdLoading = loading;
        self.clawdStatus = status;
    }
    [self.tableView reloadData];
}

- (void)loadCodexPage:(NSInteger)page {
    if (self.codexLoading && page > 1) return;
    NSUInteger generation = ++self.codexGeneration;
    [LCNPLog breadcrumb:[NSString stringWithFormat:
        @"Codex 目录加载 第%ld页", (long)page]];
    [self setLoading:YES status:@"正在加载 Codex Pets…" forCodex:YES];
    NSString *query = [self.searchBar.text
        stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceCharacterSet]] ?: @"";
    NSURLComponents *components = [NSURLComponents
        componentsWithString:[LCNPPetCodexBase
            stringByAppendingString:@"/api/pets"]];
    components.queryItems = @[
        [NSURLQueryItem queryItemWithName:@"page"
            value:[NSString stringWithFormat:@"%ld", (long)MAX(1, page)]],
        [NSURLQueryItem queryItemWithName:@"pageSize" value:@"48"],
        [NSURLQueryItem queryItemWithName:@"sort" value:@"new"],
        [NSURLQueryItem queryItemWithName:@"q" value:query]];
    __weak typeof(self) weakSelf = self;
    LCNPPetFetchData(components.URL.absoluteString, 8.0,
        ^BOOL(NSData *data) {
            id json = [NSJSONSerialization JSONObjectWithData:data
                                                      options:0 error:NULL];
            return [json isKindOfClass:[NSDictionary class]] &&
                [json[@"pets"] isKindOfClass:[NSArray class]];
        },
        ^(NSData *data, NSError *error) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (strongSelf == nil) return;
            if (generation != strongSelf.codexGeneration) {
                [LCNPLog breadcrumb:@"Codex 目录过期回调丢弃"];
                return;
            }
            if (data.length == 0) {
                [LCNPLog breadcrumb:@"Codex 目录加载失败"];
                [strongSelf setLoading:NO
                    status:error.localizedDescription ?: @"加载失败，点右上角刷新重试。"
                    forCodex:YES];
                return;
            }
            [LCNPLog breadcrumb:@"Codex 目录回调到达"];
            NSDictionary *json = [NSJSONSerialization
                JSONObjectWithData:data options:0 error:NULL];
            NSMutableArray *entries = [NSMutableArray
                arrayWithArray:strongSelf.codexEntries];
            NSMutableSet *seen = [NSMutableSet set];
            for (NSDictionary *old in entries) [seen addObject:old[@"id"]];
            for (NSDictionary *pet in json[@"pets"]) {
                if (![pet isKindOfClass:[NSDictionary class]]) continue;
                NSString *petId = pet[@"id"];
                NSString *name = pet[@"displayName"];
                NSString *rel = pet[@"downloadUrl"];
                if (!LCNPPetValidId(petId) || [seen containsObject:petId] ||
                    ![name isKindOfClass:[NSString class]] ||
                    name.length == 0 ||
                    ![rel isKindOfClass:[NSString class]] ||
                    ![rel hasPrefix:[NSString stringWithFormat:
                        @"/api/pets/%@/download", petId]]) {
                    continue;
                }
                [seen addObject:petId];
                NSString *poster = [pet[@"posterUrl"]
                    isKindOfClass:[NSString class]] ? pet[@"posterUrl"] : @"";
                if (![poster hasPrefix:@"https://codex-pets.net/"]) {
                    poster = @"";
                }
                NSString *owner = [pet[@"ownerHandle"]
                    isKindOfClass:[NSString class]] ? pet[@"ownerHandle"] : @"";
                [entries addObject:@{
                    @"id": petId, @"name": name,
                    @"key": [@"codex-" stringByAppendingString:petId],
                    @"url": [LCNPPetCodexBase stringByAppendingString:rel],
                    @"preview": poster,
                    @"detail": owner.length > 0
                        ? [@"作者 @" stringByAppendingString:owner]
                        : @"Codex Pets",
                    @"codex": @YES}];
            }
            strongSelf.codexEntries = entries;
            strongSelf.codexPage =
                [json[@"page"] respondsToSelector:@selector(integerValue)]
                    ? [json[@"page"] integerValue] : page;
            strongSelf.codexTotalPages =
                [json[@"totalPages"]
                    respondsToSelector:@selector(integerValue)]
                    ? [json[@"totalPages"] integerValue]
                    : strongSelf.codexPage;
            [LCNPLog breadcrumb:[NSString stringWithFormat:
                @"Codex 目录加载成功 %ld只", (long)entries.count]];
            [strongSelf setLoading:NO status:
                entries.count == 0 ? @"没有找到宠物，换个关键词试试。" : nil
                forCodex:YES];
        });
}

- (void)loadClawdCatalog {
    NSUInteger generation = ++self.clawdGeneration;
    [LCNPLog breadcrumb:@"Clawd 目录加载"];
    [self setLoading:YES status:@"正在加载 Clawd 官方…" forCodex:NO];
    __weak typeof(self) weakSelf = self;
    LCNPPetFetchData(LCNPPetClawdCatalog, 8.0,
        ^BOOL(NSData *data) {
            id json = [NSJSONSerialization JSONObjectWithData:data
                                                      options:0 error:NULL];
            return [json isKindOfClass:[NSDictionary class]] &&
                [json[@"themes"] isKindOfClass:[NSArray class]];
        },
        ^(NSData *data, NSError *error) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (strongSelf == nil) return;
            if (generation != strongSelf.clawdGeneration) {
                [LCNPLog breadcrumb:@"Clawd 目录过期回调丢弃"];
                return;
            }
            if (data.length == 0) {
                [LCNPLog breadcrumb:@"Clawd 目录加载失败"];
                [strongSelf setLoading:NO
                    status:error.localizedDescription ?: @"加载失败，点右上角刷新重试。"
                    forCodex:NO];
                return;
            }
            NSDictionary *json = [NSJSONSerialization
                JSONObjectWithData:data options:0 error:NULL];
            NSMutableArray *entries = [NSMutableArray array];
            for (NSDictionary *theme in json[@"themes"]) {
                if (![theme isKindOfClass:[NSDictionary class]]) continue;
                NSString *petId = theme[@"id"];
                NSDictionary *names =
                    [theme[@"name"] isKindOfClass:[NSDictionary class]]
                        ? theme[@"name"] : nil;
                NSDictionary *archive =
                    [theme[@"archive"] isKindOfClass:[NSDictionary class]]
                        ? theme[@"archive"] : nil;
                NSDictionary *preview =
                    [theme[@"preview"] isKindOfClass:[NSDictionary class]]
                        ? theme[@"preview"] : nil;
                NSString *name = [names[@"zh"]
                    isKindOfClass:[NSString class]] &&
                    [names[@"zh"] length] > 0 ? names[@"zh"] : names[@"en"];
                NSString *url = archive[@"url"];
                NSNumber *bytes = archive[@"bytes"];
                if (!LCNPPetValidId(petId) ||
                    ![name isKindOfClass:[NSString class]] ||
                    name.length == 0 ||
                    ![url isKindOfClass:[NSString class]] ||
                    ![url hasPrefix:@"https://github.com/"
                        @"rullerzhou-afk/clawd-themes/"] ||
                    ![bytes isKindOfClass:[NSNumber class]]) {
                    continue;
                }
                NSString *previewURL = [preview[@"url"]
                    isKindOfClass:[NSString class]] ? preview[@"url"] : @"";
                if (![previewURL hasPrefix:@"https://github.com/"]) {
                    previewURL = @"";
                }
                [entries addObject:@{
                    @"id": petId, @"name": name,
                    @"key": [@"clawd-" stringByAppendingString:petId],
                    @"url": url, @"bytes": bytes,
                    @"preview": previewURL,
                    @"detail": @"Clawd 官方",
                    @"codex": @NO}];
            }
            strongSelf.clawdEntries = entries;
            [LCNPLog breadcrumb:[NSString stringWithFormat:
                @"Clawd 目录加载成功 %ld只", (long)entries.count]];
            [strongSelf setLoading:NO status:
                entries.count == 0 ? @"目录为空，点右上角刷新重试。" : nil
                forCodex:NO];
        });
}

#pragma mark 表格

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 2;
}

- (NSString *)tableView:(UITableView *)tableView
    titleForHeaderInSection:(NSInteger)section {
    return section == 0 ? @"当前形象"
        : [self isCustomTab] ? @"自定义形象" : @"免费下载";
}

- (NSString *)tableView:(UITableView *)tableView
    titleForFooterInSection:(NSInteger)section {
    if (section != 1) return nil;
    if ([self isCustomTab]) {
        return @"从相册、文件或地址导入图片，静态图静止显示，"
                "GIF/APNG 按帧播放；左滑可删除。";
    }
    if ([self currentStatus].length > 0) return [self currentStatus];
    return @"点宠物下载并换上，左滑可删除已下载形象；手势与原悬浮球一致。";
}

- (NSInteger)tableView:(UITableView *)tableView
    numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return 1;
    NSInteger count = (NSInteger)[self visibleEntries].count;
    if ([self isCustomTab]) return count + 1; // 导入行
    if ([self isCodexTab] && self.codexPage > 0 &&
        self.codexPage < self.codexTotalPages) {
        count += 1; // 加载更多
    }
    return MAX(count, [self currentLoading] || [self currentStatus].length > 0 ? 1 : 0);
}

/// 下载行副标题：阶段 + 百分比 + 已下/总量（总量未知只显
/// 已下大小；渲染阶段显帧数，不假装下载字节）。
- (NSString *)downloadDetailText {
    NSString *stage = self.downloadStage.length > 0
        ? self.downloadStage : @"下载中";
    if ([stage isEqualToString:@"渲染中"]) {
        return self.downloadTotal > 0
            ? [NSString stringWithFormat:@"渲染中 %lld/%lld 帧 · 点按取消",
                self.downloadReceived, self.downloadTotal]
            : @"渲染中… · 点按取消";
    }
    NSByteCountFormatter *formatter = [[NSByteCountFormatter alloc] init];
    formatter.countStyle = NSByteCountFormatterCountStyleFile;
    NSString *received = [formatter stringFromByteCount:
        MAX(self.downloadReceived, (int64_t)0)];
    if (self.downloadTotal > 0) {
        NSInteger percent = (NSInteger)MIN(100.0,
            100.0 * (double)MAX(self.downloadReceived, (int64_t)0) /
                (double)self.downloadTotal);
        return [NSString stringWithFormat:@"%@ %ld%% · %@/%@ · 点按取消",
            stage, (long)percent, received,
            [formatter stringFromByteCount:self.downloadTotal]];
    }
    return [NSString stringWithFormat:@"%@ %@ · 点按取消", stage, received];
}

/// 进度回调（主线程）：节流刷新下载行，不整表 reload。
- (void)handleDownloadProgressStage:(NSString *)stage
                           received:(int64_t)received
                              total:(int64_t)total {
    self.downloadStage = stage;
    self.downloadReceived = received;
    self.downloadTotal = total;
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    BOOL finished = total > 0 && received >= total;
    if (!finished && now - self.lastProgressReload < 0.15) return;
    self.lastProgressReload = now;
    NSArray<NSDictionary *> *entries = [self visibleEntries];
    NSInteger offset = [self isCustomTab] ? 1 : 0;
    for (NSInteger i = 0; i < (NSInteger)entries.count; i++) {
        if ([entries[i][@"key"] isEqualToString:self.downloadingKey]) {
            NSIndexPath *path = [NSIndexPath indexPathForRow:i + offset
                                                   inSection:1];
            if ([self.tableView.indexPathsForVisibleRows
                    containsObject:path]) {
                [self.tableView reloadRowsAtIndexPaths:@[path]
                    withRowAnimation:UITableViewRowAnimationNone];
            }
            return;
        }
    }
    if ([self.downloadingKey isEqualToString:@"custom-url"] &&
        [self isCustomTab]) {
        NSIndexPath *path = [NSIndexPath indexPathForRow:0 inSection:1];
        if ([self.tableView.indexPathsForVisibleRows
                containsObject:path]) {
            [self.tableView reloadRowsAtIndexPaths:@[path]
                withRowAnimation:UITableViewRowAnimationNone];
        }
    }
}

- (void)cancelCurrentDownload {
    if (self.downloadingKey.length == 0) return;
    [LCNPLog breadcrumb:[NSString stringWithFormat:
        @"宠物下载取消 %@ 已下 %lld 字节",
        self.downloadingKey, self.downloadReceived]];
    [self.downloadToken cancel];
}

- (void)loadPreviewForEntry:(NSDictionary *)entry {
    NSString *url = entry[@"preview"];
    NSString *key = entry[@"key"];
    if (url.length == 0 || self.previewCache[key] != nil ||
        [self.previewLoading containsObject:key]) return;
    [self.previewLoading addObject:key];
    __weak typeof(self) weakSelf = self;
    LCNPPetFetchData(url, 20.0, nil, ^(NSData *data, NSError *error) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf == nil) return;
        [strongSelf.previewLoading removeObject:key];
        UIImage *image = data.length > 0
            ? [UIImage imageWithData:data] : nil;
        if (image == nil) return;
        // 预览图缩到 96px，列表滚动不卡。
        CGSize size = CGSizeMake(96, 96);
        UIGraphicsBeginImageContextWithOptions(size, NO, 1.0);
        [image drawInRect:CGRectMake(0, 0, size.width, size.height)];
        UIImage *thumb = UIGraphicsGetImageFromCurrentImageContext();
        UIGraphicsEndImageContext();
        strongSelf.previewCache[key] = thumb ?: image;
        [strongSelf.tableView reloadData];
    });
}

- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView
        dequeueReusableCellWithIdentifier:@"LCNPPetCell"];
    if (cell == nil) {
        cell = [[UITableViewCell alloc]
            initWithStyle:UITableViewCellStyleSubtitle
          reuseIdentifier:@"LCNPPetCell"];
    }
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.accessoryView = nil;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    if (indexPath.section == 0) {
        NSString *selected = [LCNPPet selectedPetName];
        cell.textLabel.text = selected.length > 0 ? selected : @"默认圆球";
        cell.detailTextLabel.text = selected.length > 0
            ? @"点按切回默认圆球" : @"未选宠物，悬浮球是原圆球";
        cell.imageView.image = [UIImage
            systemImageNamed:@"circle.circle.fill"];
        cell.accessoryType = selected.length > 0
            ? UITableViewCellAccessoryNone
            : UITableViewCellAccessoryCheckmark;
        return cell;
    }
    NSArray<NSDictionary *> *entries = [self visibleEntries];
    if ([self isCustomTab] && indexPath.row == 0) {
        BOOL importing = [self.downloadingKey
            isEqualToString:@"custom-url"];
        cell.textLabel.text = @"导入自定义形象";
        cell.detailTextLabel.text = importing
            ? [self downloadDetailText]
            : @"相册 / 文件 / 地址，支持静态图与 GIF/APNG";
        cell.imageView.image = [UIImage systemImageNamed:@"plus.circle.fill"];
        if (importing) {
            UIActivityIndicatorView *spinner = [[UIActivityIndicatorView alloc]
                initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
            [spinner startAnimating];
            cell.accessoryView = spinner;
        } else {
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        }
        return cell;
    }
    NSInteger entryRow = [self isCustomTab] ? indexPath.row - 1
                                            : indexPath.row;
    if (entryRow >= (NSInteger)entries.count) {
        BOOL loadMore = [self isCodexTab] && entries.count > 0 &&
            self.codexPage < self.codexTotalPages;
        cell.textLabel.text = loadMore ? @"加载更多"
            : ([self currentLoading] ? @"加载中…" : @"暂无宠物");
        cell.detailTextLabel.text = nil;
        cell.imageView.image = nil;
        cell.selectionStyle = loadMore
            ? UITableViewCellSelectionStyleDefault
            : UITableViewCellSelectionStyleNone;
        return cell;
    }
    NSDictionary *entry = entries[entryRow];
    NSString *key = entry[@"key"];
    BOOL selected = [LCNPPetSelectedKey() isEqualToString:key];
    BOOL installed = LCNPPetIsInstalled(key);
    BOOL downloading = [self.downloadingKey isEqualToString:key];
    cell.textLabel.text = entry[@"name"];
    cell.detailTextLabel.text = downloading ? [self downloadDetailText]
        : selected ? @"使用中"
        : installed ? @"已下载，点按换上"
        : entry[@"detail"];
    UIImage *preview = self.previewCache[key];
    if (preview == nil && [entry[@"custom"] boolValue]) {
        NSDictionary *meta = LCNPPetMetaForKey(key);
        NSString *asset = meta[@"asset"];
        if ([asset isKindOfClass:[NSString class]]) {
            preview = [UIImage imageWithContentsOfFile:
                [LCNPPetDirectoryForKey(key)
                    stringByAppendingPathComponent:
                        asset.lastPathComponent]];
            if (preview) self.previewCache[key] = preview;
        }
    }
    cell.imageView.image = preview ?:
        [UIImage systemImageNamed:@"pawprint.fill"];
    if (preview == nil && ![entry[@"custom"] boolValue]) {
        [self loadPreviewForEntry:entry];
    }
    if (downloading) {
        UIActivityIndicatorView *spinner = [[UIActivityIndicatorView alloc]
            initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
        [spinner startAnimating];
        cell.accessoryView = spinner;
    } else if (selected) {
        cell.accessoryType = UITableViewCellAccessoryCheckmark;
    }
    return cell;
}

- (void)tableView:(UITableView *)tableView
    didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section == 0) {
        if ([LCNPPet selectedPetName].length > 0) {
            LCNPPetSetSelected(nil, nil);
            [tableView reloadData];
        }
        return;
    }
    if ([self isCustomTab] && indexPath.row == 0) {
        if ([self.downloadingKey isEqualToString:@"custom-url"]) {
            [self cancelCurrentDownload];
            return;
        }
        if (self.downloadingKey.length > 0) return;
        [self showCustomImportMenu];
        return;
    }
    NSArray<NSDictionary *> *entries = [self visibleEntries];
    NSInteger entryRow = [self isCustomTab] ? indexPath.row - 1
                                            : indexPath.row;
    if (entryRow >= (NSInteger)entries.count) {
        if ([self isCodexTab] && !self.codexLoading &&
            self.codexPage < self.codexTotalPages) {
            [self loadCodexPage:self.codexPage + 1];
        }
        return;
    }
    NSDictionary *entry = entries[entryRow];
    NSString *key = entry[@"key"];
    if (self.downloadingKey.length > 0) {
        if ([self.downloadingKey isEqualToString:key]) {
            [self cancelCurrentDownload];
        }
        return;
    }
    if (LCNPPetIsInstalled(key)) {
        LCNPPetSetSelected(key, entry[@"name"]);
        [tableView reloadData];
        return;
    }
    self.downloadingKey = key;
    self.downloadStage = @"下载中";
    self.downloadReceived = 0;
    self.downloadTotal = -1;
    self.downloadToken = [[LCNPPetCancelToken alloc] init];
    [LCNPLog breadcrumb:[NSString stringWithFormat:
        @"宠物下载开始 %@ %@", entry[@"name"] ?: key, key]];
    [tableView reloadData];
    __weak typeof(self) weakSelf = self;
    LCNPPetProgressBlock progress =
        ^(NSString *stage, int64_t received, int64_t total) {
            [weakSelf handleDownloadProgressStage:stage
                                         received:received total:total];
        };
    void (^done)(NSError *) = ^(NSError *error) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf == nil) return;
        int64_t received = strongSelf.downloadReceived;
        strongSelf.downloadingKey = nil;
        strongSelf.downloadToken = nil;
        strongSelf.downloadStage = nil;
        if (error == nil) {
            [LCNPLog breadcrumb:[NSString stringWithFormat:
                @"宠物下载完成 %@ 共 %lld 字节",
                entry[@"name"] ?: key, received]];
            LCNPPetSetSelected(key, entry[@"name"]);
        } else if (LCNPPetIsCancelled(error)) {
            // 取消不弹窗，面包屑已在 cancelCurrentDownload 记。
        } else {
            [LCNPLog breadcrumb:[NSString stringWithFormat:
                @"宠物下载失败 %@ %@ 已下 %lld 字节",
                entry[@"name"] ?: key,
                error.localizedDescription ?: @"未知错误", received]];
            UIAlertController *alert = [UIAlertController
                alertControllerWithTitle:@"下载失败"
                                 message:error.localizedDescription
                          preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"知道了"
                style:UIAlertActionStyleDefault handler:nil]];
            [strongSelf presentViewController:alert animated:YES
                                   completion:nil];
        }
        [strongSelf.tableView reloadData];
    };
    if ([entry[@"codex"] boolValue]) {
        LCNPPetInstallCodex(entry, self.downloadToken, progress, done);
    } else {
        LCNPPetInstallClawd(entry, self.downloadToken, progress, done);
    }
}

- (BOOL)tableView:(UITableView *)tableView
    canEditRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section != 1) return NO;
    NSArray<NSDictionary *> *entries = [self visibleEntries];
    NSInteger entryRow = [self isCustomTab] ? indexPath.row - 1
                                            : indexPath.row;
    if (entryRow < 0 || entryRow >= (NSInteger)entries.count) return NO;
    return LCNPPetIsInstalled(entries[entryRow][@"key"]);
}

- (void)tableView:(UITableView *)tableView
    commitEditingStyle:(UITableViewCellEditingStyle)editingStyle
     forRowAtIndexPath:(NSIndexPath *)indexPath {
    if (editingStyle != UITableViewCellEditingStyleDelete) return;
    NSArray<NSDictionary *> *entries = [self visibleEntries];
    NSInteger entryRow = [self isCustomTab] ? indexPath.row - 1
                                            : indexPath.row;
    if (entryRow < 0 || entryRow >= (NSInteger)entries.count) return;
    NSDictionary *entry = entries[entryRow];
    NSString *key = entry[@"key"];
    [[NSFileManager defaultManager]
        removeItemAtPath:LCNPPetDirectoryForKey(key) error:NULL];
    if ([LCNPPetSelectedKey() isEqualToString:key]) {
        LCNPPetSetSelected(nil, nil);
    }
    [tableView reloadData];
}


#pragma mark 自定义导入

- (void)showCustomImportMenu {
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:@"导入自定义形象" message:nil
        preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    [sheet addAction:[UIAlertAction actionWithTitle:@"从相册导入"
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        PHPickerConfiguration *config = [[PHPickerConfiguration alloc] init];
        config.selectionLimit = 1;
        config.filter = [PHPickerFilter imagesFilter];
        config.preferredAssetRepresentationMode =
            PHPickerConfigurationAssetRepresentationModeCompatible;
        PHPickerViewController *picker =
            [[PHPickerViewController alloc] initWithConfiguration:config];
        picker.delegate = weakSelf;
        [weakSelf presentViewController:picker animated:YES completion:nil];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"从文件导入"
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        NSMutableArray<UTType *> *types = [NSMutableArray arrayWithObjects:
            UTTypeImage, UTTypeGIF, UTTypeZIP, nil];
        UTType *svg = [UTType typeWithIdentifier:@"public.svg-image"];
        if (svg) [types addObject:svg];
        UIDocumentPickerViewController *picker =
            [[UIDocumentPickerViewController alloc]
                initForOpeningContentTypes:types asCopy:YES];
        picker.delegate = weakSelf;
        picker.allowsMultipleSelection = NO;
        [weakSelf presentViewController:picker animated:YES completion:nil];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"从地址导入"
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [weakSelf promptCustomURL];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消"
        style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.tableView;
    sheet.popoverPresentationController.sourceRect =
        [self.tableView rectForRowAtIndexPath:
            [NSIndexPath indexPathForRow:0 inSection:1]];
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)promptCustomURL {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"自定义形象地址"
        message:@"粘贴图片或 zip 的 HTTPS 地址"
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.placeholder = @"https://example.com/pet.gif";
        field.keyboardType = UIKeyboardTypeURL;
        field.autocapitalizationType = UITextAutocapitalizationTypeNone;
    }];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"取消"
        style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"导入"
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        NSString *text = [alert.textFields.firstObject.text
            stringByTrimmingCharactersInSet:
                [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        NSURL *url = [NSURL URLWithString:text ?: @""];
        if (![url.scheme.lowercaseString isEqualToString:@"https"] ||
            url.host.length == 0 || url.user || url.password) {
            [weakSelf showPetError:@"请输入有效的 HTTPS 地址。"];
            return;
        }
        [LCNPLog breadcrumb:@"自定义地址导入开始"];
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf == nil) return;
        strongSelf.downloadingKey = @"custom-url";
        strongSelf.downloadStage = @"下载中";
        strongSelf.downloadReceived = 0;
        strongSelf.downloadTotal = -1;
        strongSelf.downloadToken = [[LCNPPetCancelToken alloc] init];
        [strongSelf.tableView reloadData];
        strongSelf.downloadToken.operation =
            LCNPPetFetchDataProgress(text, 60.0, @"下载中",
            ^(NSString *stage, int64_t received, int64_t total) {
                [weakSelf handleDownloadProgressStage:stage
                                             received:received total:total];
            }, nil, ^(NSData *data, NSError *error) {
            __strong typeof(weakSelf) innerSelf = weakSelf;
            if (innerSelf == nil) return;
            int64_t received = innerSelf.downloadReceived;
            innerSelf.downloadingKey = nil;
            innerSelf.downloadToken = nil;
            innerSelf.downloadStage = nil;
            [innerSelf.tableView reloadData];
            if (LCNPPetIsCancelled(error)) return;
            if (data.length == 0) {
                [LCNPLog breadcrumb:[NSString stringWithFormat:
                    @"自定义地址导入失败 %@ 已下 %lld 字节",
                    error.localizedDescription ?: @"无数据", received]];
                [innerSelf showPetError:
                    error.localizedDescription ?: @"下载失败。"];
                return;
            }
            [LCNPLog breadcrumb:[NSString stringWithFormat:
                @"自定义地址导入下载完成 共 %lu 字节",
                (unsigned long)data.length]];
            NSString *fileName = url.lastPathComponent;
            [innerSelf promptCustomNameWithData:data
                ext:fileName.pathExtension
                defaultName:fileName.stringByDeletingPathExtension];
        });
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)showPetError:(NSString *)message {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"导入失败" message:message
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"知道了"
        style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)promptCustomNameWithData:(NSData *)data
                             ext:(NSString *)ext
                     defaultName:(NSString *)defaultName {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"给形象起个名字" message:nil
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.placeholder = @"自定义形象";
        field.text = defaultName.length > 0 ? defaultName : @"";
    }];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"取消"
        style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"导入并换上"
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        NSString *name = [alert.textFields.firstObject.text
            stringByTrimmingCharactersInSet:
                [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (name.length == 0) name = @"自定义形象";
        __strong typeof(weakSelf) outerSelf = weakSelf;
        if (outerSelf == nil) return;
        outerSelf.downloadingKey = @"custom-url";
        outerSelf.downloadStage = @"导入中";
        outerSelf.downloadReceived = 0;
        outerSelf.downloadTotal = -1;
        outerSelf.downloadToken = [[LCNPPetCancelToken alloc] init];
        [outerSelf.tableView reloadData];
        LCNPPetInstallCustomData(data, name, ext, outerSelf.downloadToken,
            ^(NSString *stage, int64_t received, int64_t total) {
                [weakSelf handleDownloadProgressStage:stage
                                             received:received total:total];
            },
            ^(NSString *key, NSError *error) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (strongSelf == nil) return;
            strongSelf.downloadingKey = nil;
            strongSelf.downloadToken = nil;
            strongSelf.downloadStage = nil;
            if (key.length > 0) {
                LCNPPetSetSelected(key, name);
            } else if (!LCNPPetIsCancelled(error)) {
                [strongSelf showPetError:
                    error.localizedDescription ?: @"导入失败。"];
            }
            [strongSelf.tableView reloadData];
        });
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)picker:(PHPickerViewController *)picker
    didFinishPicking:(NSArray<PHPickerResult *> *)results {
    NSItemProvider *provider = results.firstObject.itemProvider;
    [picker dismissViewControllerAnimated:YES completion:nil];
    if (provider == nil) return;
    __weak typeof(self) weakSelf = self;
    // GIF/APNG 拿原始数据保动画，静态图同理。
    NSString *type = [provider
        hasItemConformingToTypeIdentifier:UTTypeGIF.identifier]
        ? UTTypeGIF.identifier : UTTypeImage.identifier;
    [provider loadDataRepresentationForTypeIdentifier:type
        completionHandler:^(NSData *data, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (data.length == 0) {
                [weakSelf showPetError:@"没有读到所选图片。"];
                return;
            }
            NSString *ext = [type isEqualToString:UTTypeGIF.identifier]
                ? @"gif" : @"";
            [weakSelf promptCustomNameWithData:data ext:ext
                                   defaultName:@""];
        });
    }];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller
    didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *url = urls.firstObject;
    if (url == nil) return;
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(
        QOS_CLASS_USER_INITIATED, 0), ^{
        BOOL scoped = [url startAccessingSecurityScopedResource];
        NSData *data = [NSData dataWithContentsOfURL:url];
        if (scoped) [url stopAccessingSecurityScopedResource];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (data.length == 0) {
                [weakSelf showPetError:@"没有读到所选文件。"];
                return;
            }
            [weakSelf promptCustomNameWithData:data
                ext:url.pathExtension
                defaultName:url.lastPathComponent
                    .stringByDeletingPathExtension];
        });
    });
}

@end
