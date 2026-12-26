// LCNPSourceBox.m
// LC原生插件（LC-iOSNative）v1.2
// 源管理：照 Jonny SourceBox（Jonny-Zhou/Source 仓库 SourceBox 源码）
// 四页结构与功能口径用 UIKit 复刻：源 / 应用 / 更新 / 下载，底部
// Dock、渐隐切页、源卡片、应用横幅/双列卡、状态胶囊、搜索与源筛选、
// 多选批量安装、更新/已忽略、分段下载/断点续传、下载后
// 派发本地 IPA 给 LiveContainer 安装。插件在 LC 宿主内运行，源列表与
// LC 的 LCAltStoreSourceURLs 同步；不照抄 SourceBox 源码，界面尺寸与
// 文案按其公开源码核对。全部防御性，异常给中文提示，不闪退。

#import "LCNPSettings.h"
#import "LCNPDesktop.h"
#import <AVFoundation/AVFoundation.h>
#import <QuartzCore/QuartzCore.h>
#import <ImageIO/ImageIO.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <objc/message.h>
#import <zlib.h>
#import <objc/runtime.h>
#import <string.h>
#import <limits.h>
#import <sys/stat.h>

extern UIVisualEffectView *LCNPCreateLiquidGlassViewOuterBorderOnly(CGFloat cornerRadius);
extern UIVisualEffectView *LCNPStyleGlass(UIVisualEffectView *view);
extern CGFloat LCNPStyleCorner(CGFloat radius);

static NSString *const LCNPSBChangedNotification = @"LCNPSourceBoxChanged";
static NSString *const LCNPSBRecordsKey = @"sourceBox.records.v1";
static NSString *const LCNPSBMetadataKey = @"sourceBox.metadata.v1";
static NSString *const LCNPSBIgnoredKey = @"sourceBox.ignoredApps.v1";
static NSString *const LCNPSBSkippedKey = @"sourceBox.skippedVersions.v1";
// 忽略/跳过与手动绑定的先后：绑定后用户又明确忽略/跳过，
// 忽略必须生效；先忽略后绑定，绑定是用户确证要认，旧忽略
// 不吞。两边都记时间戳比先后，旧记录无时间戳按 0。
static NSString *const LCNPSBIgnoredAtKey = @"sourceBox.ignoredAt.v1";
static NSString *const LCNPSBSkippedAtKey = @"sourceBox.skippedAt.v1";
// 手动绑定：groupKey → {bundleId, folderName, name}。用户长按
// 条目自己确证「这条源条目就是我已装的这个应用」，假包名/
// 改名条目绑一次永不认错，优先级高于一切自动匹配。
static NSString *const LCNPSBBindingsKey = @"sourceBox.manualBindings.v1";
static NSString *const LCNPSBShowFilteredKey = @"sourceBox.showFiltered.v1";
static NSString *const LCNPSBLayoutKey = @"sourceBox.layoutMode.v1";
// 各页布局独立存值：应用/更新/下载/源详情各一把键，切换一页
// 不连带其它页（旧版四处共用 LCNPSBLayoutKey 一把键，应用页
// 切网格下载页跟着变、图标与行高错位，就是它）。
// 新键没存过时回退旧共用键，现选择不跳变，之后各页独立。
static NSString *LCNPSBLayoutKeyForPage(NSInteger page) {
    switch (page) {
        case 1: return @"sourceBox.layoutMode.apps.v1";
        case 2: return @"sourceBox.layoutMode.updates.v1";
        case 3: return @"sourceBox.layoutMode.downloads.v1";
        case 4: return @"sourceBox.layoutMode.sourceDetail.v1";
        default: return LCNPSBLayoutKey;
    }
}
static NSString *const LCNPSBSortKey = @"sourceBox.sortMode.v2";
static NSString *const LCNPSBLegacySortKey = @"sourceBox.sortMode.v1";
static NSString *const LCNPSBUDIDKey = @"sourceBox.deviceUDID.v1";
// 已激活源登记：与源列表分开存，删源不删登记，重新添加同一源自动恢复。
static NSString *const LCNPSBActivationsKey = @"sourceBox.activations.v1";
static NSString *const LCNPSBBIDAliasKey = @"sourceBox.bundleIDAliases.v1";
static NSString *const LCNPSBHostSyncedKey = @"sourceBox.hostSyncedURLs.v1";
// 默认源只首次补齐一次；用户删掉某个默认源后记入已删名单，
// 之后启动、宿主同步都不自动加回，手动重新添加才恢复。
// v2：GuoDuo/DouDuo 两个旧默认源换成 OneDuo 官方源一个，
// 已补齐过的设备靠升版标记再跑一次替换迁移。
static NSString *const LCNPSBDefaultSourcesSeededKey =
    @"sourceBox.defaultSourcesSeeded.v2";
static NSString *const LCNPSBRemovedDefaultSourcesKey =
    @"sourceBox.removedDefaultSources.v1";
// 拉黑冷却登记：与源列表分开存，删源重加也不能绕过冷却继续拉。
static NSString *const LCNPSBBlacklistCooldownsKey =
    @"sourceBox.blacklistCooldowns.v1";
static const NSTimeInterval LCNPSBBlacklistCooldownDuration = 6 * 60 * 60;
static const NSTimeInterval LCNPSBStoreForceRefreshInterval = 60.0;

static NSString *LCNPSBString(id value) {
    if ([value isKindOfClass:[NSString class]]) {
        NSString *text = [(NSString *)value stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        return text.length > 0 ? text : nil;
    }
    if ([value isKindOfClass:[NSNumber class]]) {
        return [(NSNumber *)value stringValue];
    }
    return nil;
}

// 默认源（顺序即首次添加顺序）：OneDuo 官方源（抖多/果多/音多
// 一个源全有，官方推荐）、热门软件合集、AltGallery。
static NSArray<NSString *> *LCNPSBDefaultSourceURLs(void) {
    return @[
        @"https://dl.oneduo.app/source.json",
        @"https://raw.githubusercontent.com/vaeann/AltSource/main/apps-all.json",
        @"https://gh-proxy.com/https://raw.githubusercontent.com/bebound/AltGallery/refs/heads/master/all-apps-proxy.json",
    ];
}

// 已被 OneDuo 官方源替换掉的旧默认源：迁移时从列表移除并记入
// 已删名单，宿主同步残留也不加回；用户手动重新添加仍可恢复。
static NSArray<NSString *> *LCNPSBLegacyDefaultSourceURLs(void) {
    return @[
        @"https://raw.githubusercontent.com/81199000/GuoDuo/main/docs/source/guoduo-github.json",
        @"https://dl.oneduo.app/douduo/douduo.json",
    ];
}

// 默认源身份比对：协议/主机大小写、路径尾斜杠差异都认同一源，
// 免已手动加过又被默认补齐成第二份；路径与查询保持原样区分。
static NSString *LCNPSBNormalizedSourceURLKey(NSString *urlString) {
    NSString *text = LCNPSBString(urlString);
    if (text.length == 0) return @"";
    NSURLComponents *components =
        [NSURLComponents componentsWithString:text];
    if (components.host.length == 0) {
        NSString *fallback = text.lowercaseString;
        while ([fallback hasSuffix:@"/"] && fallback.length > 1) {
            fallback = [fallback substringToIndex:fallback.length - 1];
        }
        return fallback;
    }
    NSString *path = components.percentEncodedPath ?: @"";
    while ([path hasSuffix:@"/"] && path.length > 1) {
        path = [path substringToIndex:path.length - 1];
    }
    NSMutableString *key = [NSMutableString stringWithFormat:@"%@://%@",
        components.scheme.lowercaseString ?: @"",
        components.host.lowercaseString];
    if (components.port != nil) {
        [key appendFormat:@":%@", components.port];
    }
    [key appendString:path];
    if (components.percentEncodedQuery.length > 0) {
        [key appendFormat:@"?%@", components.percentEncodedQuery];
    }
    return key;
}

static NSNumber *LCNPSBNumber(id value) {
    if ([value isKindOfClass:[NSNumber class]]) return value;
    if ([value isKindOfClass:[NSString class]]) {
        NSString *text = [(NSString *)value stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (text.length == 0) return nil;
        return @([text longLongValue]);
    }
    return nil;
}

static BOOL LCNPSBBool(id value, BOOL fallback) {
    if ([value isKindOfClass:[NSNumber class]]) return [value boolValue];
    if ([value isKindOfClass:[NSString class]]) {
        NSString *text = [value lowercaseString];
        if ([text isEqualToString:@"1"] || [text isEqualToString:@"true"] ||
            [text isEqualToString:@"yes"]) return YES;
        if ([text isEqualToString:@"0"] || [text isEqualToString:@"false"] ||
            [text isEqualToString:@"no"]) return NO;
    }
    return fallback;
}

static NSString *LCNPSBTrim(NSString *value) {
    return [value stringByTrimmingCharactersInSet:
        [NSCharacterSet whitespaceAndNewlineCharacterSet]] ?: @"";
}

/// 按字素截断到至多 maxLength 个 UTF-16 单元：截断点落在
/// emoji/代理对中间时退到该字素起点，不切出半个代理对。
static NSString *LCNPSBTruncateGraphemes(NSString *value,
                                         NSUInteger maxLength) {
    if (value.length <= maxLength) return value ?: @"";
    NSUInteger cut = maxLength;
    NSRange composed =
        [value rangeOfComposedCharacterSequenceAtIndex:cut];
    if (composed.location < cut) cut = composed.location;
    return [value substringToIndex:cut];
}

/// 首个字素（图标字母）：emoji 开头取完整 emoji 不取半个。
static NSString *LCNPSBFirstGrapheme(NSString *value) {
    if (value.length == 0) return @"";
    return [value substringWithRange:
        [value rangeOfComposedCharacterSequenceAtIndex:0]];
}

/// 剥敏感 query（udid/code）共用：镜像候选与激活登记键
/// 同一口径，改一处两处都跟。
static void LCNPSBStripSensitiveQueryItems(NSURLComponents *components) {
    NSMutableArray<NSURLQueryItem *> *items = [NSMutableArray array];
    for (NSURLQueryItem *item in components.queryItems ?: @[]) {
        NSString *name = item.name.lowercaseString;
        if (![name isEqualToString:@"udid"] &&
            ![name isEqualToString:@"code"]) {
            [items addObject:item];
        }
    }
    components.queryItems = items.count > 0 ? items : nil;
}

/// 真 UDID 形状：旧 40 位十六进制，或新 8hex-16hex。
/// identifierForVendor 等 UUID 不算，绝不拿去冒充设备 UDID。
static BOOL LCNPSBIsRealUDID(NSString *value) {
    NSString *v = LCNPSBTrim(value ?: @"");
    NSCharacterSet *hex = [NSCharacterSet
        characterSetWithCharactersInString:@"0123456789abcdefABCDEF"];
    if (v.length == 40) {
        return [v rangeOfCharacterFromSet:hex.invertedSet].location == NSNotFound;
    }
    if (v.length == 25 && [v characterAtIndex:8] == '-') {
        NSString *joined = [[v substringToIndex:8]
            stringByAppendingString:[v substringFromIndex:9]];
        return [joined rangeOfCharacterFromSet:hex.invertedSet].location == NSNotFound;
    }
    return NO;
}

/// 自动获取本机 UDID（照三合一口径）：iOS 不给应用读 UDID，
/// 但 LiveContainer 用开发者证书（SideStore/AltStore/免费或付费
/// 开发者证书）签名时，宿主 embedded.mobileprovision 的
/// ProvisionedDevices 带本机 UDID。只认单设备名单：付费团队
/// 名单有多台，第一台多半是别人的，填错会把解锁码烧到别人
/// 设备上，多台直接放弃自动填。巨魔/企业签/App Store 无此
/// 名单，读不到走手填记住。只读不打印；自动填到的值只进
/// 解锁页预填，不新增任何带 UDID 的拉取。
static NSString *LCNPSBAutoDetectedUDID(void) {
    // prefill 可从主线程与后台刷新路径并发首读：dispatch_once
    // 保证只扫一次、cached 赋值无竞态。
    static NSString *cached = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
    @try {
        NSString *profilePath = [NSBundle.mainBundle
            pathForResource:@"embedded" ofType:@"mobileprovision"];
        NSData *raw = profilePath.length > 0
            ? [NSData dataWithContentsOfFile:profilePath] : nil;
        if (raw.length >= 32) {
            NSData *startTag = [@"<plist" dataUsingEncoding:NSASCIIStringEncoding];
            NSData *endTag = [@"</plist>" dataUsingEncoding:NSASCIIStringEncoding];
            NSRange start = [raw rangeOfData:startTag options:0
                                       range:NSMakeRange(0, raw.length)];
            if (start.location != NSNotFound) {
                NSRange end = [raw rangeOfData:endTag options:0
                    range:NSMakeRange(start.location,
                                      raw.length - start.location)];
                if (end.location != NSNotFound) {
                    NSData *plistData = [raw subdataWithRange:
                        NSMakeRange(start.location,
                                    NSMaxRange(end) - start.location)];
                    id dict = [NSPropertyListSerialization
                        propertyListWithData:plistData options:0
                                      format:NULL error:nil];
                    if ([dict isKindOfClass:[NSDictionary class]]) {
                        NSMutableDictionary<NSString *, NSString *> *devices =
                            [NSMutableDictionary dictionary];
                        id list = dict[@"ProvisionedDevices"];
                        for (id device in [list isKindOfClass:[NSArray class]]
                                 ? list : @[]) {
                            NSString *udid = LCNPSBString(device);
                            if (LCNPSBIsRealUDID(udid)) {
                                devices[udid.uppercaseString] = udid;
                            }
                        }
                        if (devices.count == 1) {
                            cached = devices.allValues.firstObject;
                            return;
                        }
                    }
                }
            }
        }
        // 次选：宿主 defaults / SideStore 共享域里 *udid* 键下
        // 的 UDID 形状值（别的工具可能存过）。同样只认唯一候选，
        // 多个分不清就不猜。
        NSMutableArray<NSUserDefaults *> *suites = [NSMutableArray arrayWithObject:
            [NSUserDefaults standardUserDefaults]];
        NSUserDefaults *sideStore = [[NSUserDefaults alloc]
            initWithSuiteName:@"group.com.SideStore.SideStore"];
        if (sideStore != nil) [suites addObject:sideStore];
        NSMutableDictionary<NSString *, NSString *> *candidates =
            [NSMutableDictionary dictionary];
        for (NSUserDefaults *suite in suites) {
            NSDictionary *all = suite.dictionaryRepresentation;
            for (NSString *key in all) {
                if ([key rangeOfString:@"udid"
                               options:NSCaseInsensitiveSearch].location
                        == NSNotFound) {
                    continue;
                }
                NSString *value = LCNPSBString(all[key]);
                if (LCNPSBIsRealUDID(value)) {
                    candidates[value.uppercaseString] = value;
                }
            }
        }
        if (candidates.count == 1) {
            cached = candidates.allValues.firstObject;
            return;
        }
    } @catch (NSException *exception) {
    }
    });
    return cached;
}

static NSString *LCNPSBBytes(long long value) {
    if (value <= 0) return @"未知大小";
    return [NSByteCountFormatter stringFromByteCount:value
                                           countStyle:NSByteCountFormatterCountStyleFile];
}

static NSString *LCNPSBSpeed(double value) {
    if (value <= 0) return @"";
    return [NSString stringWithFormat:@"%@/s",
        [NSByteCountFormatter stringFromByteCount:(long long)value
                                       countStyle:NSByteCountFormatterCountStyleFile]];
}

/// 全程一次连续进度（商店/源页/桌面同口径）：下载占
/// 0–90%，下载完等待安装停 90%，安装占 90–99% 按派发
/// 时长估算爬升，装完行移出即 100%。不再下载先冲
/// 100%、安装又从 25% 重走一遍。
static double LCNPSBOverallDownloadProgress(double rawProgress) {
    return MIN(1.0, MAX(0.0, rawProgress)) * 0.90;
}
static double LCNPSBOverallInstallProgress(NSTimeInterval elapsed) {
    return MIN(0.99, 0.91 + MAX(0.0, elapsed) * 0.0015);
}
static const double LCNPSBOverallWaitingProgress = 0.90;

static NSDate *LCNPSBParseDate(NSString *value) {
    if (value.length == 0) return nil;
    static NSISO8601DateFormatter *iso = nil;
    static NSDateFormatter *formatter = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        iso = [[NSISO8601DateFormatter alloc] init];
        formatter = [[NSDateFormatter alloc] init];
        formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    });
    @synchronized (iso) {
    iso.formatOptions = NSISO8601DateFormatWithInternetDateTime |
                        NSISO8601DateFormatWithFractionalSeconds;
    NSDate *date = [iso dateFromString:value];
    if (date != nil) return date;
    iso.formatOptions = NSISO8601DateFormatWithInternetDateTime;
    date = [iso dateFromString:value];
    if (date != nil) return date;
    for (NSString *format in @[@"yyyy-MM-dd'T'HH:mm:ss", @"yyyy-MM-dd HH:mm:ss", @"yyyy-MM-dd"]) {
        formatter.dateFormat = format;
        date = [formatter dateFromString:value];
        if (date != nil) return date;
    }
    return nil;
    }
}

static NSString *LCNPSBRelativeDate(NSDate *date, BOOL withPrefix, BOOL hyphenatedDate) {
    if (date == nil) return @"尚未更新";
    NSString *prefix = withPrefix ? @"更新于 " : @"";
    NSCalendar *calendar = [NSCalendar currentCalendar];
    if ([calendar isDateInToday:date]) return [prefix stringByAppendingString:@"今天"];
    if ([calendar isDateInYesterday:date]) return [prefix stringByAppendingString:@"昨天"];
    NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
    formatter.locale = [NSLocale localeWithLocaleIdentifier:@"zh_Hans_CN"];
    // 版本历史用年-月-日（yyyy-MM-dd）；源卡保持原 yyyy/M/d。
    formatter.dateFormat = hyphenatedDate ? @"yyyy-MM-dd" : @"yyyy/M/d";
    return [prefix stringByAppendingString:[formatter stringFromDate:date] ?: @""];
}

static UIColor *LCNPSBColorFromHex(NSString *hex) {
    NSString *text = LCNPSBTrim(hex ?: @"");
    if ([text hasPrefix:@"#"]) text = [text substringFromIndex:1];
    if (text.length != 6) {
        return [UIColor colorWithRed:0.05 green:0.49 blue:0.53 alpha:1.0];
    }
    unsigned int value = 0;
    if (![[NSScanner scannerWithString:text] scanHexInt:&value]) {
        return [UIColor colorWithRed:0.05 green:0.49 blue:0.53 alpha:1.0];
    }
    return [UIColor colorWithRed:((value >> 16) & 0xFF) / 255.0
                           green:((value >> 8) & 0xFF) / 255.0
                            blue:(value & 0xFF) / 255.0 alpha:1.0];
}

static NSString *LCNPSBNormalizedName(NSString *name) {
    NSMutableString *result = [NSMutableString string];
    NSString *lower = [name lowercaseString] ?: @"";
    NSCharacterSet *allowed = [NSCharacterSet alphanumericCharacterSet];
    for (NSUInteger i = 0; i < lower.length; i++) {
        unichar c = [lower characterAtIndex:i];
        if ([allowed characterIsMember:c]) {
            [result appendFormat:@"%C", c];
        }
    }
    return result;
}

/// 宽松已装识别专用名称键（只用于显示「打开」，绝不用于更新
/// 候选/覆盖派发）：去括号内容、尾部版本号、常见改版后缀词后
/// 再规范化。源名「XX 破解版 v2.1」与桌面「XX」由此对上。
/// 剥完为空（如名字本身就是「破解版」）时退回原规范化名，
/// 防空键把无关应用全认成同一个。
static NSString *LCNPSBLooseNameKey(NSString *name) {
    // 正则只编译一次、结果按原名缓存：每格卡片/每个已装拷贝都调
    // 这里，旧实现每调用重编译两个正则。名字是不可变字符串，
    // 键即原名本身，改名自然是新键，无失效问题；NSCache 线程
    // 安全且会自动淘汰，目录再大也不无限涨。
    static NSRegularExpression *brackets = nil;
    static NSRegularExpression *tailVersion = nil;
    static NSArray<NSString *> *suffixes = nil;
    static NSCache<NSString *, NSString *> *cache = nil;
    static dispatch_once_t looseOnce;
    dispatch_once(&looseOnce, ^{
        brackets = [NSRegularExpression
            regularExpressionWithPattern:@"\\([^)]*\\)|（[^）]*）|\\[[^\\]]*\\]|【[^】]*】"
            options:0 error:NULL];
        tailVersion = [NSRegularExpression
            regularExpressionWithPattern:@"[\\s._-]*v?\\d+(\\.\\d+)+$|[\\s._-]+v\\d+$"
            options:0 error:NULL];
        suffixes = @[@"破解版", @"解锁版", @"专业版", @"高级版",
            @"会员版", @"去广告版", @"去广告", @"纯净版", @"修改版",
            @"增强版", @"中文版", @"汉化版", @"直装版", @"免越狱版",
            @"vip版", @"pro版", @"破解", @"解锁", @"汉化"];
        cache = [[NSCache alloc] init];
        cache.countLimit = 4096;
    });
    NSString *cacheKey = name ?: @"";
    NSString *cached = [cache objectForKey:cacheKey];
    if (cached != nil) return cached;
    NSString *text = [name lowercaseString] ?: @"";
    text = [brackets stringByReplacingMatchesInString:text options:0
        range:NSMakeRange(0, text.length) withTemplate:@" "];
    text = [tailVersion stringByReplacingMatchesInString:text options:0
        range:NSMakeRange(0, text.length) withTemplate:@""];
    NSString *key = LCNPSBNormalizedName(text);
    BOOL stripped = YES;
    while (stripped && key.length > 0) {
        stripped = NO;
        for (NSString *suffix in suffixes) {
            if ([key hasSuffix:suffix] && key.length > suffix.length) {
                key = [key substringToIndex:key.length - suffix.length];
                stripped = YES;
            }
        }
    }
    if (key.length == 0) key = LCNPSBNormalizedName(name);
    [cache setObject:key forKey:cacheKey];
    return key;
}

/// 宽松名别名键组（显示层专用）：原宽松键 + 中文转拼音键
/// （果多→guoduo）+ 英文名前缀键（GuoDuo红果→guoduo，
/// 英文名后拖中文后缀时只取英文段）。源用英文名、桌面是
/// 中文名（或反过来）时靠别名互认；只用于显示「打开」，
/// 不进更新候选/派发。别名至少 4 字符，防短拼音撞车。
static NSArray<NSString *> *LCNPSBLooseNameAliasKeys(NSString *name) {
    static NSCache<NSString *, NSArray<NSString *> *> *cache = nil;
    static dispatch_once_t aliasOnce;
    dispatch_once(&aliasOnce, ^{
        cache = [[NSCache alloc] init];
        cache.countLimit = 4096;
    });
    NSString *cacheKey = name ?: @"";
    NSArray<NSString *> *cached = [cache objectForKey:cacheKey];
    if (cached != nil) return cached;
    NSString *base = LCNPSBLooseNameKey(name);
    NSMutableArray<NSString *> *keys = [NSMutableArray array];
    if (base.length > 0) [keys addObject:base];
    // 英文名前缀：guoduo红果 → guoduo。
    NSUInteger latin = 0;
    while (latin < base.length) {
        unichar c = [base characterAtIndex:latin];
        if (!((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9'))) break;
        latin++;
    }
    if (latin >= 4 && latin < base.length) {
        NSString *prefix = [base substringToIndex:latin];
        if (![keys containsObject:prefix]) [keys addObject:prefix];
    }
    // 中文转拼音：果多 → guo duo → guoduo。
    BOOL hasCJK = NO;
    for (NSUInteger i = 0; i < base.length; i++) {
        if ([base characterAtIndex:i] > 0x2E7F) { hasCJK = YES; break; }
    }
    if (hasCJK) {
        NSMutableString *pinyin = [base mutableCopy];
        CFStringTransform((CFMutableStringRef)pinyin, NULL,
                          kCFStringTransformMandarinLatin, NO);
        CFStringTransform((CFMutableStringRef)pinyin, NULL,
                          kCFStringTransformStripDiacritics, NO);
        NSString *pinyinKey = LCNPSBNormalizedName(pinyin);
        if (pinyinKey.length >= 4 && ![keys containsObject:pinyinKey]) {
            [keys addObject:pinyinKey];
        }
    }
    NSArray<NSString *> *result = [keys copy];
    [cache setObject:result forKey:cacheKey];
    return result;
}

/// 图标身份键组（显示层已装传播专用）：主机+文件名为主键；
/// 文件名够独特（≥10 字符且非通用名）时再加纯文件名键，
/// 同图标被不同源镜像到不同主机也能认。通用占位图名
/// （icon.png/default.png 等）不作身份，防一堆应用共用
/// 占位图互相传播。
static NSArray<NSString *> *LCNPSBIconIdentityKeys(NSDictionary *app) {
    NSString *urlString = app[@"iconURL"] ?: @"";
    if (urlString.length == 0) return @[];
    NSURL *url = [NSURL URLWithString:urlString];
    NSString *host = url.host.lowercaseString ?: @"";
    NSString *file = url.lastPathComponent.lowercaseString ?: @"";
    if (host.length == 0 || file.length == 0) return @[];
    static NSSet<NSString *> *generic = nil;
    static dispatch_once_t genericOnce;
    dispatch_once(&genericOnce, ^{
        generic = [NSSet setWithArray:@[@"icon.png", @"icon.jpg",
            @"appicon.png", @"app-icon.png", @"default.png",
            @"placeholder.png", @"logo.png", @"image.png",
            @"img.png", @"1.png", @"0.png", @"app.png",
            @"icon@2x.png", @"icon@3x.png", @"favicon.ico"]];
    });
    if ([generic containsObject:file]) return @[];
    NSMutableArray<NSString *> *keys = [NSMutableArray arrayWithObject:
        [NSString stringWithFormat:@"h:%@|%@", host, file]];
    if (file.length >= 10) {
        [keys addObject:[@"f:" stringByAppendingString:file]];
    }
    return keys;
}

static NSString *LCNPSBHashID(NSString *prefix, NSString *seed) {
    uint64_t hash = 0xcbf29ce484222325ULL;
    NSData *data = [seed dataUsingEncoding:NSUTF8StringEncoding];
    const unsigned char *bytes = data.bytes;
    for (NSUInteger i = 0; i < data.length; i++) {
        hash ^= bytes[i];
        hash *= 0x100000001b3ULL;
    }
    return [NSString stringWithFormat:@"%@%llx", prefix, (unsigned long long)hash];
}


// Downloads 归置：只认 <根>/LC-iOSNative/SourceBox/Downloads。
// 历史/外部写入可能在根目录留 Downloads（应用组根、Documents 根、
// LiveContainer/Tweaks 子根），首次取基目录时迁移合并进来：
// 同名同内容去重，同名不同内容改名保留，jobs.json 按 id 合并
// 且旧表另存冲突备份，符号链接不碰，迁空的旧目录删除。
static BOOL LCNPSBPathIsSymlink(NSURL *url) {
    struct stat info;
    return url != nil &&
        lstat(url.path.fileSystemRepresentation, &info) == 0 &&
        S_ISLNK(info.st_mode);
}

static NSURL *LCNPSBConflictURL(NSURL *directory, NSString *name) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *extension = name.pathExtension;
    NSString *stem = extension.length > 0
        ? [name stringByDeletingPathExtension] : name;
    for (NSInteger i = 1; i < 1000; i++) {
        NSString *candidate = i == 1
            ? [stem stringByAppendingString:@"-迁移冲突"]
            : [NSString stringWithFormat:@"%@-迁移冲突%ld", stem, (long)i];
        if (extension.length > 0) {
            candidate = [candidate stringByAppendingPathExtension:extension];
        }
        NSURL *url = [directory URLByAppendingPathComponent:candidate];
        if (![fm fileExistsAtPath:url.path]) return url;
    }
    return [directory URLByAppendingPathComponent:
        [name stringByAppendingFormat:@"-%@", NSUUID.UUID.UUIDString]];
}

static BOOL LCNPSBMergeJobsFile(NSURL *source, NSURL *destination,
                                NSURL *sourceRoot, NSURL *destinationRoot) {
    @try {
        NSData *sourceData = [NSData dataWithContentsOfURL:source];
        NSData *destinationData = [NSData dataWithContentsOfURL:destination];
        id sourceJobs = sourceData.length > 0
            ? [NSJSONSerialization JSONObjectWithData:sourceData
                                              options:0 error:NULL] : nil;
        id destinationJobs = destinationData.length > 0
            ? [NSJSONSerialization JSONObjectWithData:destinationData
                                              options:0 error:NULL] : nil;
        if (![sourceJobs isKindOfClass:[NSArray class]] ||
            ![destinationJobs isKindOfClass:[NSArray class]]) {
            return NO;
        }
        NSMutableArray *merged = [NSMutableArray array];
        NSMutableDictionary<NSString *, NSNumber *> *indexByID =
            [NSMutableDictionary dictionary];
        void (^addJobs)(NSArray *) = ^(NSArray *jobs) {
            for (id item in jobs) {
                if (![item isKindOfClass:[NSDictionary class]]) continue;
                NSMutableDictionary *job = [item mutableCopy];
                NSString *iconPath = job[@"localIconPath"];
                if ([iconPath isKindOfClass:[NSString class]] &&
                    [iconPath hasPrefix:sourceRoot.path]) {
                    job[@"localIconPath"] = [destinationRoot.path
                        stringByAppendingString:
                            [iconPath substringFromIndex:sourceRoot.path.length]];
                }
                NSString *jobID = job[@"id"];
                NSNumber *existing = [jobID isKindOfClass:[NSString class]]
                    ? indexByID[jobID] : nil;
                if (existing == nil) {
                    if ([jobID isKindOfClass:[NSString class]]) {
                        indexByID[jobID] = @(merged.count);
                    }
                    [merged addObject:job];
                } else {
                    NSDictionary *old = merged[existing.unsignedIntegerValue];
                    double oldTime = MAX([old[@"finishedAt"] doubleValue],
                                         [old[@"createdAt"] doubleValue]);
                    double newTime = MAX([job[@"finishedAt"] doubleValue],
                                         [job[@"createdAt"] doubleValue]);
                    if (newTime >= oldTime) {
                        merged[existing.unsignedIntegerValue] = job;
                    }
                }
            }
        };
        addJobs(destinationJobs);
        addJobs(sourceJobs);
        NSData *mergedData = [NSJSONSerialization
            dataWithJSONObject:merged options:0 error:NULL];
        if (mergedData.length == 0 ||
            ![mergedData writeToURL:destination atomically:YES]) {
            return NO;
        }
        // 旧表另存冲突备份，用户数据不丢；备份失败则保留源文件待下次。
        NSURL *backup = LCNPSBConflictURL(destinationRoot, @"jobs.json");
        return [[NSFileManager defaultManager] moveItemAtURL:source
                                                       toURL:backup
                                                       error:NULL];
    } @catch (NSException *exception) {
        return NO;
    }
}

static void LCNPSBMergeDownloadsTree(NSURL *source, NSURL *destination,
                                     NSURL *sourceRoot,
                                     NSURL *destinationRoot) {
    NSFileManager *fm = [NSFileManager defaultManager];
    if (source == nil || destination == nil ||
        LCNPSBPathIsSymlink(source)) {
        return;
    }
    [fm createDirectoryAtURL:destination
        withIntermediateDirectories:YES attributes:nil error:NULL];
    NSArray<NSURL *> *children = [fm contentsOfDirectoryAtURL:source
        includingPropertiesForKeys:@[NSURLIsDirectoryKey]
                           options:0 error:NULL];
    for (NSURL *child in children) {
        if (LCNPSBPathIsSymlink(child)) continue;
        NSNumber *isDirectory = nil;
        [child getResourceValue:&isDirectory
                         forKey:NSURLIsDirectoryKey error:NULL];
        NSURL *target = [destination URLByAppendingPathComponent:
            child.lastPathComponent];
        if (isDirectory.boolValue) {
            BOOL targetIsDirectory = NO;
            BOOL targetExists = [fm fileExistsAtPath:target.path
                                         isDirectory:&targetIsDirectory];
            if (targetExists && !targetIsDirectory) {
                target = LCNPSBConflictURL(destination,
                                           child.lastPathComponent);
            }
            LCNPSBMergeDownloadsTree(child, target, sourceRoot,
                                     destinationRoot);
            // 子目录迁空才删，残留（链接/失败项）保留不误删。
            if ([fm contentsOfDirectoryAtPath:child.path error:NULL].count == 0) {
                [fm removeItemAtURL:child error:NULL];
            }
            continue;
        }
        if (![fm fileExistsAtPath:target.path]) {
            [fm moveItemAtURL:child toURL:target error:NULL];
            continue;
        }
        if ([child.lastPathComponent isEqualToString:@"jobs.json"] &&
            [source.path isEqualToString:sourceRoot.path] &&
            LCNPSBMergeJobsFile(child, target, sourceRoot, destinationRoot)) {
            continue;
        }
        // 同名同内容是重复份，清源；不同内容改名保留两份。
        if ([fm contentsEqualAtPath:child.path andPath:target.path]) {
            [fm removeItemAtURL:child error:NULL];
        } else {
            [fm moveItemAtURL:child
                        toURL:LCNPSBConflictURL(destination,
                                               child.lastPathComponent)
                        error:NULL];
        }
    }
}

static void LCNPSBMigrateLegacyRootDownloads(NSURL *base,
                                             NSURL *groupRoot,
                                             NSURL *documentsRoot) {
    @try {
        NSFileManager *fm = [NSFileManager defaultManager];
        NSURL *destination = [base URLByAppendingPathComponent:@"Downloads"
                                                   isDirectory:YES];
        [fm createDirectoryAtURL:destination
            withIntermediateDirectories:YES attributes:nil error:NULL];
        NSMutableArray<NSURL *> *candidates = [NSMutableArray array];
        for (NSURL *root in @[groupRoot ?: (NSURL *)NSNull.null,
                              documentsRoot ?: (NSURL *)NSNull.null]) {
            if (![root isKindOfClass:[NSURL class]]) continue;
            for (NSString *relative in @[@"Downloads",
                                         @"LiveContainer/Downloads",
                                         @"Tweaks/Downloads"]) {
                NSURL *candidate = [root URLByAppendingPathComponent:relative
                                                         isDirectory:YES];
                if (![candidates containsObject:candidate] &&
                    ![candidate.path isEqualToString:destination.path]) {
                    [candidates addObject:candidate];
                }
            }
        }
        for (NSURL *candidate in candidates) {
            BOOL isDirectory = NO;
            if (LCNPSBPathIsSymlink(candidate) ||
                ![fm fileExistsAtPath:candidate.path
                          isDirectory:&isDirectory] || !isDirectory) {
                continue;
            }
            LCNPSBMergeDownloadsTree(candidate, destination,
                                     candidate, destination);
            if ([fm contentsOfDirectoryAtPath:candidate.path
                                        error:NULL].count == 0) {
                [fm removeItemAtURL:candidate error:NULL];
            }
        }
    } @catch (NSException *exception) {
    }
}

static NSURL *LCNPSBBaseDirectory(void) {
    static NSURL *base = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        @try {
            NSString *groupID = LCNPStringFromObject(
                LCNPCallObjectClassMethod(@"LCSharedUtils", @"appGroupID"));
            NSURL *root = nil;
            if (groupID.length > 0) {
                root = [[NSFileManager defaultManager]
                    containerURLForSecurityApplicationGroupIdentifier:groupID];
            }
            if (root == nil) {
                root = [[[NSFileManager defaultManager]
                    URLsForDirectory:NSDocumentDirectory
                           inDomains:NSUserDomainMask] firstObject];
            }
            NSURL *documentsRoot = [[[NSFileManager defaultManager]
                URLsForDirectory:NSDocumentDirectory
                       inDomains:NSUserDomainMask] firstObject];
            // 强制归置：基目录只许 <根>/LC-iOSNative/SourceBox，
            // 建不出来就换 Documents 兜底，绝不退回根目录写 Downloads。
            for (NSURL *candidateRoot in @[root ?: (NSURL *)NSNull.null,
                                           documentsRoot ?: (NSURL *)NSNull.null]) {
                if (![candidateRoot isKindOfClass:[NSURL class]]) continue;
                NSURL *candidate = [[candidateRoot
                    URLByAppendingPathComponent:@"LC-iOSNative" isDirectory:YES]
                    URLByAppendingPathComponent:@"SourceBox" isDirectory:YES];
                [[NSFileManager defaultManager] createDirectoryAtURL:candidate
                                         withIntermediateDirectories:YES
                                                          attributes:nil error:NULL];
                BOOL isDirectory = NO;
                if ([[NSFileManager defaultManager]
                        fileExistsAtPath:candidate.path
                             isDirectory:&isDirectory] && isDirectory &&
                    [candidate.path hasSuffix:@"LC-iOSNative/SourceBox"]) {
                    base = candidate;
                    break;
                }
            }
            if (base != nil) {
                LCNPSBMigrateLegacyRootDownloads(base, root, documentsRoot);
            }
        } @catch (NSException *exception) {
            base = nil;
        }
    });
    return base;
}

static NSURL *LCNPSBSubdirectory(NSString *name) {
    NSURL *base = LCNPSBBaseDirectory();
    if (base == nil) return nil;
    NSURL *url = [base URLByAppendingPathComponent:name isDirectory:YES];
    [[NSFileManager defaultManager] createDirectoryAtURL:url
                             withIntermediateDirectories:YES
                                              attributes:nil error:NULL];
    return url;
}

static void LCNPSBPostChanged(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter]
            postNotificationName:LCNPSBChangedNotification object:nil];
    });
}

static UIImage *LCNPSBSymbol(NSString *name, CGFloat size, UIColor *color) {
    UIImageSymbolConfiguration *configuration =
        [UIImageSymbolConfiguration configurationWithPointSize:size
                                                        weight:UIImageSymbolWeightMedium];
    UIImage *image = [UIImage systemImageNamed:name withConfiguration:configuration];
    if (color != nil) {
        image = [image imageWithTintColor:color
                            renderingMode:UIImageRenderingModeAlwaysOriginal];
    }
    return image;
}

static UILabel *LCNPSBLabel(NSString *text, CGFloat size, UIFontWeight weight, UIColor *color) {
    UILabel *label = [[UILabel alloc] init];
    label.text = text;
    label.font = [UIFont systemFontOfSize:size weight:weight];
    label.textColor = color ?: [UIColor labelColor];
    label.numberOfLines = 1;
    label.lineBreakMode = NSLineBreakByTruncatingTail;
    return label;
}

/// 源按钮还原原样式：中性按钮实色系统分组底、主按钮实蓝底，
/// 不再叠玻璃层。文字单行完整显示，窄处自动缩字不截断。
static void LCNPSBPrepareButtonText(UIButton *button) {
    button.titleLabel.numberOfLines = 1;
    button.titleLabel.lineBreakMode = NSLineBreakByClipping;
    button.titleLabel.adjustsFontSizeToFitWidth = YES;
    button.titleLabel.minimumScaleFactor = 0.70;
    button.titleLabel.baselineAdjustment = UIBaselineAdjustmentAlignCenters;
}

static void LCNPSBApplyFlatStyle(UIView *view, CGFloat cornerRadius,
                                 UIColor *background) {
    if (view == nil) return;
    // 清掉旧玻璃层/覆盖层（复用视图时防残留）。
    for (UIView *subview in [view.subviews copy]) {
        if (subview.tag == 991001 || subview.tag == 991002) {
            [subview removeFromSuperview];
        }
    }
    view.layer.cornerRadius = cornerRadius;
    view.layer.cornerCurve = kCACornerCurveContinuous;
    view.clipsToBounds = YES;
    view.backgroundColor = background ?: [UIColor clearColor];
    view.layer.borderWidth = 0.0;
    if ([view isKindOfClass:[UIButton class]]) {
        UIButton *button = (UIButton *)view;
        button.tintColor = [UIColor labelColor];
        button.imageView.layer.shadowOpacity = 0.0;
        LCNPSBPrepareButtonText(button);
    }
}

/// 中性按钮底（导航/次要操作）：原来的实色系统分组底。
static void LCNPSBStyleNeutralButton(UIButton *button,
                                     CGFloat cornerRadius) {
    LCNPSBApplyFlatStyle(button, cornerRadius,
        [UIColor secondarySystemGroupedBackgroundColor]);
}

/// 源导航选中色：跟随当前主题代表色；未选主题/相册图回系统蓝。
/// 饱和度/明度钳制，避免浅色主题白字看不清、深色主题发黑。
static UIColor *LCNPSBNavigationAccentColor(void) {
    UIColor *accent = [LCNPSettings selectedWallpaperThemeAccentColor];
    if (accent == nil) return [UIColor systemBlueColor];
    CGFloat hue = 0, saturation = 0, brightness = 0, alpha = 1;
    if (![accent getHue:&hue saturation:&saturation
             brightness:&brightness alpha:&alpha]) {
        return [UIColor systemBlueColor];
    }
    saturation = MIN(MAX(saturation, 0.55), 0.85);
    brightness = MIN(MAX(brightness, 0.55), 0.78);
    return [UIColor colorWithHue:hue saturation:saturation
                      brightness:brightness alpha:1.0];
}

static UIButton *LCNPSBBlueCapsule(NSString *title, NSString *symbol) {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeCustom];
    LCNPSBApplyFlatStyle(button, 18.0, [UIColor systemBlueColor]);
    button.tintColor = [UIColor whiteColor];
    [button setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    [button setTitle:title forState:UIControlStateNormal];
    button.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    button.contentEdgeInsets = UIEdgeInsetsMake(0, 14, 0, 14);
    if (symbol.length > 0) {
        [button setImage:LCNPSBSymbol(symbol, 15, [UIColor whiteColor])
                forState:UIControlStateNormal];
        button.imageEdgeInsets = UIEdgeInsetsMake(0, -4, 0, 4);
    }
    return button;
}

#pragma mark - 图标缓存

@interface LCNPSBIconCache : NSObject
+ (instancetype)sharedCache;
- (nullable UIImage *)cachedImageForURLString:(nullable NSString *)urlString;
- (void)loadImageForURLString:(nullable NSString *)urlString
                   completion:(void (^)(UIImage *_Nullable image))completion;
@end

@implementation LCNPSBIconCache {
    NSCache<NSString *, UIImage *> *_memory;
    NSMutableDictionary<NSString *, NSMutableArray *> *_waiters;
    /// 负缓存：坏图标 URL 失败时刻，10 分钟内不重试，
    /// 免得列表滚动每格反复请求占满 6 路信号量。
    NSMutableDictionary<NSString *, NSDate *> *_failures;
    NSDate *_lastDiskPruneAt;
    dispatch_queue_t _queue;
    dispatch_semaphore_t _slots;
}

+ (instancetype)sharedCache {
    static LCNPSBIconCache *cache = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ cache = [[LCNPSBIconCache alloc] init]; });
    return cache;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _memory = [[NSCache alloc] init];
        _memory.countLimit = 400;
        _waiters = [NSMutableDictionary dictionary];
        _failures = [NSMutableDictionary dictionary];
        _queue = dispatch_queue_create("LCNPSourceBox.icon", DISPATCH_QUEUE_CONCURRENT);
        _slots = dispatch_semaphore_create(6);
    }
    return self;
}

- (NSString *)cacheKey:(NSString *)urlString {
    return LCNPSBHashID(@"", urlString ?: @"");
}

- (UIImage *)cachedImageForURLString:(NSString *)urlString {
    if (urlString.length == 0) return nil;
    return [_memory objectForKey:[self cacheKey:urlString]];
}

- (UIImage *)downsampledImageFromData:(NSData *)data {
    if (data.length == 0 || data.length > 12 * 1024 * 1024) return nil;
    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    if (source == NULL) return nil;
    NSDictionary *options = @{
        (id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
        (id)kCGImageSourceThumbnailMaxPixelSize: @336,
        (id)kCGImageSourceCreateThumbnailWithTransform: @YES,
    };
    CGImageRef imageRef = CGImageSourceCreateThumbnailAtIndex(
        source, 0, (__bridge CFDictionaryRef)options);
    CFRelease(source);
    if (imageRef == NULL) return nil;
    UIImage *image = [UIImage imageWithCGImage:imageRef];
    CGImageRelease(imageRef);
    return image;
}

/// completion 恒回主队列（命中缓存/空 URL/负缓存也一样），
/// 调用方不必区分同步/异步回调线程。
- (void)deliverImage:(UIImage *)image
          completion:(void (^)(UIImage *))completion {
    if (completion == nil) return;
    dispatch_async(dispatch_get_main_queue(), ^{ completion(image); });
}

/// Icons 磁盘淘汰：总量超 64MB 或文件超 2000 个时按修改
/// 时间从旧到新删到限内。后台队列调用，进程内至多每小时一轮。
- (void)pruneDiskCacheIfNeeded {
    @synchronized (self) {
        if (_lastDiskPruneAt != nil &&
            [[NSDate date] timeIntervalSinceDate:_lastDiskPruneAt] < 3600) {
            return;
        }
        _lastDiskPruneAt = [NSDate date];
    }
    NSURL *directory = LCNPSBSubdirectory(@"Icons");
    if (directory == nil) return;
    NSFileManager *manager = [NSFileManager defaultManager];
    NSArray<NSURL *> *files = [manager contentsOfDirectoryAtURL:directory
        includingPropertiesForKeys:@[NSURLFileSizeKey,
                                     NSURLContentModificationDateKey]
        options:NSDirectoryEnumerationSkipsHiddenFiles error:NULL];
    unsigned long long total = 0;
    NSMutableArray<NSDictionary *> *entries = [NSMutableArray array];
    for (NSURL *file in files ?: @[]) {
        NSNumber *size = nil;
        NSDate *modified = nil;
        [file getResourceValue:&size forKey:NSURLFileSizeKey error:NULL];
        [file getResourceValue:&modified
                        forKey:NSURLContentModificationDateKey error:NULL];
        total += size.unsignedLongLongValue;
        [entries addObject:@{@"url": file,
                             @"size": size ?: @0,
                             @"modified": modified ?: [NSDate distantPast]}];
    }
    if (total <= 64ULL * 1024 * 1024 && entries.count <= 2000) return;
    [entries sortUsingComparator:
        ^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"modified"] compare:b[@"modified"]];
    }];
    NSUInteger remaining = entries.count;
    for (NSDictionary *entry in entries) {
        if (total <= 48ULL * 1024 * 1024 && remaining <= 1500) break;
        if ([manager removeItemAtURL:entry[@"url"] error:NULL]) {
            total -= [entry[@"size"] unsignedLongLongValue];
            remaining--;
        }
    }
}

- (void)loadImageForURLString:(NSString *)urlString
                   completion:(void (^)(UIImage *))completion {
    if (urlString.length == 0) {
        [self deliverImage:nil completion:completion];
        return;
    }
    NSString *key = [self cacheKey:urlString];
    UIImage *cached = [_memory objectForKey:key];
    if (cached != nil) {
        [self deliverImage:cached completion:completion];
        return;
    }
    @synchronized (self) {
        NSDate *failedAt = _failures[key];
        if (failedAt != nil &&
            [[NSDate date] timeIntervalSinceDate:failedAt] < 600) {
            [self deliverImage:nil completion:completion];
            return;
        }
    }
    @synchronized (self) {
        NSMutableArray *waiters = _waiters[key];
        if (waiters != nil) {
            if (completion != nil) [waiters addObject:[completion copy]];
            return;
        }
        _waiters[key] = completion != nil ? [@[[completion copy]] mutableCopy]
                                          : [NSMutableArray array];
    }
    dispatch_async(_queue, ^{
        dispatch_semaphore_wait(self->_slots, DISPATCH_TIME_FOREVER);
        UIImage *image = nil;
        @try {
            NSURL *directory = LCNPSBSubdirectory(@"Icons");
            NSURL *fileURL = [directory URLByAppendingPathComponent:key];
            NSData *data = fileURL != nil ? [NSData dataWithContentsOfURL:fileURL] : nil;
            image = [self downsampledImageFromData:data];
            if (image == nil && data.length > 0 && fileURL != nil) {
                // 磁盘缓存已损坏：删掉免得每轮先读坏文件。
                [[NSFileManager defaultManager] removeItemAtURL:fileURL
                                                          error:NULL];
            }
            if (image == nil) {
                NSURL *url = [NSURL URLWithString:urlString];
                if (url != nil && ([url.scheme.lowercaseString isEqualToString:@"https"] ||
                                   [url.scheme.lowercaseString isEqualToString:@"http"])) {
                    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
                    request.timeoutInterval = 20.0;
                    [request setValue:@"LC-iOSNative/1 SourceBox" forHTTPHeaderField:@"User-Agent"];
                    dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
                    __block NSData *downloaded = nil;
                    [[[NSURLSession sharedSession] dataTaskWithRequest:request
                        completionHandler:^(NSData *taskData, NSURLResponse *response, NSError *error) {
                            NSInteger status = [response isKindOfClass:[NSHTTPURLResponse class]]
                                ? ((NSHTTPURLResponse *)response).statusCode : 0;
                            if (error == nil && status >= 200 && status < 300) {
                                downloaded = taskData;
                            }
                            dispatch_semaphore_signal(semaphore);
                        }] resume];
                    dispatch_semaphore_wait(semaphore,
                        dispatch_time(DISPATCH_TIME_NOW, (int64_t)(25 * NSEC_PER_SEC)));
                    image = [self downsampledImageFromData:downloaded];
                    if (image != nil && fileURL != nil) {
                        [downloaded writeToURL:fileURL atomically:YES];
                        [self pruneDiskCacheIfNeeded];
                    }
                }
            }
        } @catch (NSException *exception) {
            image = nil;
        }
        NSArray *waiters = nil;
        @synchronized (self) {
            if (image != nil) {
                [self->_memory setObject:image forKey:key];
                [self->_failures removeObjectForKey:key];
            } else {
                if (self->_failures.count > 500) {
                    [self->_failures removeAllObjects];
                }
                self->_failures[key] = [NSDate date];
            }
            waiters = [self->_waiters[key] copy];
            [self->_waiters removeObjectForKey:key];
        }
        dispatch_semaphore_signal(self->_slots);
        dispatch_async(dispatch_get_main_queue(), ^{
            for (void (^waiter)(UIImage *) in waiters) waiter(image);
        });
    });
}

@end

#pragma mark - IPA 检查（只读中央目录与 Info.plist，不整包解压）

static uint16_t LCNPSBReadU16(const unsigned char *bytes) {
    return (uint16_t)(bytes[0] | (bytes[1] << 8));
}
static uint32_t LCNPSBReadU32(const unsigned char *bytes) {
    return (uint32_t)bytes[0] | ((uint32_t)bytes[1] << 8) |
           ((uint32_t)bytes[2] << 16) | ((uint32_t)bytes[3] << 24);
}

static NSData *LCNPSBInflateRaw(NSData *data, NSUInteger expectedSize) {
    if (data.length == 0 || expectedSize == 0 || expectedSize > 16 * 1024 * 1024) return nil;
    NSMutableData *output = [NSMutableData dataWithLength:expectedSize];
    z_stream stream;
    memset(&stream, 0, sizeof(stream));
    stream.next_in = (Bytef *)data.bytes;
    stream.avail_in = (uInt)data.length;
    stream.next_out = output.mutableBytes;
    stream.avail_out = (uInt)output.length;
    if (inflateInit2(&stream, -MAX_WBITS) != Z_OK) return nil;
    int result = inflate(&stream, Z_FINISH);
    unsigned long produced = stream.total_out;
    inflateEnd(&stream);
    // 严格：必须到流尾且产出与中央目录声明一致，截断流
    // （Z_OK 但 total_out 不足）不接受。
    if (result != Z_STREAM_END || produced != expectedSize) return nil;
    output.length = produced;
    return output;
}


/// ZIP 中央目录共用读取（Inspect 与改包共用一份，口径差异
/// 用 strict 区分，保持各自原行为）：
/// - strict=NO（Inspect 容错）：条目越界就停，已读到的照用；
/// - strict=YES（改包严格）：多盘/条目数对不上/加密/ZIP64
///   哨兵/条目越界一律失败，绝不拿残缺目录重打包。
/// entries 为可变字典数组（含 name/nameData/全部中央目录字段）。
static BOOL LCNPSBReadZipDirectory(NSFileHandle *input,
                                   unsigned long long fileSize,
                                   BOOL strict,
                                   NSMutableArray<NSMutableDictionary *> **outEntries) {
    unsigned long long tailLength = MIN(fileSize, 66000ULL);
    [input seekToFileOffset:fileSize - tailLength];
    NSData *tail = [input readDataOfLength:(NSUInteger)tailLength];
    if (tail.length < 22) return NO;
    const unsigned char *tailBytes = tail.bytes;
    NSInteger eocd = -1;
    for (NSInteger i = (NSInteger)tail.length - 22; i >= 0; i--) {
        if (LCNPSBReadU32(tailBytes + i) == 0x06054b50 &&
            i + 22 + LCNPSBReadU16(tailBytes + i + 20) ==
                (NSInteger)tail.length) {
            eocd = i;
            break;
        }
    }
    if (eocd < 0) return NO;
    uint16_t disk = LCNPSBReadU16(tailBytes + eocd + 4);
    uint16_t cdDisk = LCNPSBReadU16(tailBytes + eocd + 6);
    uint16_t count = LCNPSBReadU16(tailBytes + eocd + 10);
    uint32_t centralSize = LCNPSBReadU32(tailBytes + eocd + 12);
    uint32_t centralOffset = LCNPSBReadU32(tailBytes + eocd + 16);
    if (centralSize == 0xFFFFFFFF || centralOffset == 0xFFFFFFFF ||
        centralSize > 64 * 1024 * 1024 ||
        (unsigned long long)centralOffset + centralSize > fileSize) {
        return NO;
    }
    if (strict && (disk != 0 || cdDisk != 0 || count == 0 ||
                   count == 0xFFFF)) {
        return NO;
    }
    [input seekToFileOffset:centralOffset];
    NSData *central = [input readDataOfLength:centralSize];
    if (central.length != centralSize) return NO;
    const unsigned char *bytes = central.bytes;
    NSMutableArray<NSMutableDictionary *> *entries = [NSMutableArray array];
    NSUInteger cursor = 0;
    while (cursor + 46 <= central.length &&
           LCNPSBReadU32(bytes + cursor) == 0x02014b50) {
        uint16_t nameLength = LCNPSBReadU16(bytes + cursor + 28);
        uint16_t extraLength = LCNPSBReadU16(bytes + cursor + 30);
        uint16_t commentLength = LCNPSBReadU16(bytes + cursor + 32);
        if (cursor + 46 + nameLength + extraLength + commentLength >
            central.length) {
            if (strict) return NO;
            break;
        }
        NSData *nameData = [central subdataWithRange:
            NSMakeRange(cursor + 46, nameLength)];
        NSString *name = [[NSString alloc] initWithData:nameData
            encoding:NSUTF8StringEncoding] ?: @"";
        NSMutableDictionary *entry = [@{
            @"name": name, @"nameData": nameData,
            @"versionMadeBy": @(LCNPSBReadU16(bytes + cursor + 4)),
            @"versionNeeded": @(LCNPSBReadU16(bytes + cursor + 6)),
            @"flags": @(LCNPSBReadU16(bytes + cursor + 8)),
            @"method": @(LCNPSBReadU16(bytes + cursor + 10)),
            @"modTime": @(LCNPSBReadU16(bytes + cursor + 12)),
            @"modDate": @(LCNPSBReadU16(bytes + cursor + 14)),
            @"crc": @(LCNPSBReadU32(bytes + cursor + 16)),
            @"compressed": @(LCNPSBReadU32(bytes + cursor + 20)),
            @"uncompressed": @(LCNPSBReadU32(bytes + cursor + 24)),
            @"internalAttrs": @(LCNPSBReadU16(bytes + cursor + 36)),
            @"externalAttrs": @(LCNPSBReadU32(bytes + cursor + 38)),
            @"localOffset": @(LCNPSBReadU32(bytes + cursor + 42)),
        } mutableCopy];
        if (strict &&
            (([entry[@"flags"] unsignedShortValue] & 0x0001) != 0 ||
             [entry[@"compressed"] unsignedIntValue] == 0xFFFFFFFF ||
             [entry[@"uncompressed"] unsignedIntValue] == 0xFFFFFFFF ||
             [entry[@"localOffset"] unsignedIntValue] == 0xFFFFFFFF ||
             LCNPSBReadU16(bytes + cursor + 34) != 0)) {
            return NO;
        }
        [entries addObject:entry];
        cursor += 46 + nameLength + extraLength + commentLength;
    }
    if (strict && entries.count != count) return NO;
    if (outEntries != NULL) *outEntries = entries;
    return YES;
}

/// 条目数据起点（本地头名字/扩展长度与中央目录可不同）：
/// 已算过 dataOffset 直接用，没算现场定位。失败返回 NO。
static BOOL LCNPSBZipEntryDataOffset(NSFileHandle *input,
                                     unsigned long long fileSize,
                                     NSMutableDictionary *entry,
                                     unsigned long long *outOffset) {
    NSNumber *cached = entry[@"dataOffset"];
    if (cached != nil) {
        if (outOffset != NULL) *outOffset = cached.unsignedLongLongValue;
        return YES;
    }
    unsigned long long local =
        [entry[@"localOffset"] unsignedLongLongValue];
    if (local + 30 > fileSize) return NO;
    [input seekToFileOffset:local];
    NSData *header = [input readDataOfLength:30];
    if (header.length != 30 ||
        LCNPSBReadU32(header.bytes) != 0x04034b50) {
        return NO;
    }
    uint16_t nameLength = LCNPSBReadU16(header.bytes + 26);
    uint16_t extraLength = LCNPSBReadU16(header.bytes + 28);
    unsigned long long start = local + 30 + nameLength + extraLength;
    if (start + [entry[@"compressed"] unsignedLongLongValue] > fileSize) {
        return NO;
    }
    entry[@"dataOffset"] = @(start);
    if (outOffset != NULL) *outOffset = start;
    return YES;
}

/// 提取单条目（stored/deflate）：uncompressed 上限 16MB；
/// maxCompressed 由调用方定（Inspect 16MB、改包不限）。
static NSData *LCNPSBExtractZipEntry(NSFileHandle *input,
                                     unsigned long long fileSize,
                                     NSMutableDictionary *entry,
                                     unsigned long long maxCompressed) {
    unsigned long long compressed =
        [entry[@"compressed"] unsignedLongLongValue];
    NSUInteger uncompressed =
        [entry[@"uncompressed"] unsignedIntegerValue];
    if (uncompressed == 0 || uncompressed > 16 * 1024 * 1024 ||
        compressed > maxCompressed) {
        return nil;
    }
    unsigned long long start = 0;
    if (!LCNPSBZipEntryDataOffset(input, fileSize, entry, &start)) {
        return nil;
    }
    [input seekToFileOffset:start];
    NSData *raw = [input readDataOfLength:(NSUInteger)compressed];
    if (raw.length != compressed) return nil;
    uint16_t method = [entry[@"method"] unsignedShortValue];
    if (method == 0) return raw;
    if (method == 8) return LCNPSBInflateRaw(raw, uncompressed);
    return nil;
}

/// 流式查 IPA：只读尾部 EOCD、中央目录与主 Info.plist/图标
/// 条目本身，包再大（>512MB）也不整读内存、不设大小上限
/// （ZIP32 偏移上限内）。改包回读校验与下载完核包名都走它，
/// 大包不再必失败。中央目录/单条目设防爆上限防坏包撑内存。
static NSDictionary *LCNPSBInspectIPAFile(NSURL *fileURL) {
    @try {
        if (fileURL == nil) return nil;
        NSNumber *sizeNumber = nil;
        [fileURL getResourceValue:&sizeNumber forKey:NSURLFileSizeKey
                            error:NULL];
        unsigned long long fileSize = sizeNumber.unsignedLongLongValue;
        if (fileSize < 22 || fileSize > 0xFFFFFFFFULL) return nil;
        NSFileHandle *input =
            [NSFileHandle fileHandleForReadingFromURL:fileURL error:NULL];
        if (input == nil) return nil;
        @try {
            NSMutableArray<NSMutableDictionary *> *entries = nil;
            if (!LCNPSBReadZipDirectory(input, fileSize, NO, &entries)) {
                return nil;
            }
            NSDictionary *infoEntry = nil;
            NSString *mainAppComponent = nil;
            NSMutableArray<NSDictionary *> *iconEntries =
                [NSMutableArray array];
            for (NSMutableDictionary *entry in entries) {
                NSArray<NSString *> *parts =
                    [entry[@"name"] componentsSeparatedByString:@"/"];
                if (parts.count != 3 ||
                    ![parts[0] isEqualToString:@"Payload"] ||
                    ![parts[1] hasSuffix:@".app"]) {
                    continue;
                }
                if ([parts[2] isEqualToString:@"Info.plist"]) {
                    // 主应用取第一个 Payload/*.app，与改包同口径；
                    // 多 .app 异常包核包名与改包认同一份。
                    if (infoEntry == nil) {
                        infoEntry = entry;
                        mainAppComponent = parts[1];
                    }
                } else if ([parts[2].lowercaseString
                               containsString:@"appicon"] &&
                           [parts[2].lowercaseString
                               hasSuffix:@".png"]) {
                    entry[@"appComponent"] = parts[1];
                    [iconEntries addObject:entry];
                }
            }
            if (infoEntry == nil) return nil;
            // 图标只认主应用那份，不拿第二个 .app 的图标冒充。
            [iconEntries filterUsingPredicate:[NSPredicate
                predicateWithFormat:@"appComponent == %@", mainAppComponent]];
            NSData *(^extract)(NSDictionary *) =
                ^NSData *(NSDictionary *entry) {
                return LCNPSBExtractZipEntry(input, fileSize,
                    (NSMutableDictionary *)entry, 16ULL * 1024 * 1024);
            };
            NSData *plistData = extract(infoEntry);
            if (plistData.length == 0) return nil;
            id plist = [NSPropertyListSerialization
                propertyListWithData:plistData options:0
                              format:NULL error:NULL];
            if (![plist isKindOfClass:[NSDictionary class]]) return nil;
            NSMutableDictionary *result = [NSMutableDictionary dictionary];
            NSString *bundleID =
                LCNPSBString(plist[@"CFBundleIdentifier"]);
            NSString *name = LCNPSBString(plist[@"CFBundleDisplayName"]) ?:
                             LCNPSBString(plist[@"CFBundleName"]);
            NSString *version =
                LCNPSBString(plist[@"CFBundleShortVersionString"]);
            NSString *build = LCNPSBString(plist[@"CFBundleVersion"]);
            if (bundleID.length > 0) {
                result[@"bundleIdentifier"] = bundleID;
            }
            if (name.length > 0) result[@"name"] = name;
            if (version.length > 0) result[@"version"] = version;
            if (build.length > 0) result[@"build"] = build;
            [iconEntries sortUsingComparator:
                ^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
                return [b[@"uncompressed"] compare:a[@"uncompressed"]];
            }];
            if (iconEntries.count > 0) {
                NSData *iconData = extract(iconEntries.firstObject);
                if (iconData.length > 0 &&
                    iconData.length < 4 * 1024 * 1024) {
                    result[@"iconData"] = iconData;
                }
            }
            return result;
        } @finally {
            [input closeFile];
        }
    } @catch (NSException *exception) {
        return nil;
    }
}

static BOOL LCNPSBZipLooksComplete(NSURL *fileURL) {
    @try {
        NSNumber *size = nil;
        [fileURL getResourceValue:&size forKey:NSURLFileSizeKey error:NULL];
        long long total = size.longLongValue;
        if (total < 22) return NO;
        NSFileHandle *handle = [NSFileHandle fileHandleForReadingFromURL:fileURL error:NULL];
        if (handle == nil) return NO;
        unsigned long long tailLength = (unsigned long long)MIN(total, 65557LL);
        [handle seekToFileOffset:(unsigned long long)total - tailLength];
        NSData *tail = [handle readDataToEndOfFile];
        [handle closeFile];
        if (tail.length < 22) return NO;
        const unsigned char *bytes = tail.bytes;
        for (NSInteger i = (NSInteger)tail.length - 22; i >= 0; i--) {
            if (LCNPSBReadU32(bytes + i) != 0x06054b50) continue;
            uint32_t centralSize = LCNPSBReadU32(bytes + i + 12);
            uint32_t centralOffset = LCNPSBReadU32(bytes + i + 16);
            // ZIP64 哨兵值不真解析就不放行：完整性校验形同虚设
            // 比误判不完整更危险，后续 Inspect 本就会拒。
            if (centralOffset == 0xFFFFFFFF || centralSize == 0xFFFFFFFF) return NO;
            return (uint64_t)centralOffset + centralSize <= (uint64_t)total;
        }
        return NO;
    } @catch (NSException *exception) { return NO; }
}

#pragma mark - IPA 包名改写（更新覆盖原包名）

// 宿主安装只认 IPA 自己的 CFBundleIdentifier：源包带后缀
// （如 com.douban.frodo.dddd）与已装原包名对不上时，autoReplace
// 也救不了，宿主当新应用装出第二个。更新派发前把主应用及扩展
// Info.plist 的包名前缀改回原包名，宿主才同包静默覆盖。
// 重打包流式拷贝各条目原始压缩数据，只替换 Info.plist 条目
// （改存不压缩），大包不整读内存。成功返回可派发文件（包名
// 本就一致时返回原文件），失败返回 nil，绝不拿原包凑数装出第二个。
static void LCNPSBAppendU16(NSMutableData *data, uint16_t value) {
    unsigned char bytes[2] = {(unsigned char)value,
                              (unsigned char)(value >> 8)};
    [data appendBytes:bytes length:2];
}
static void LCNPSBAppendU32(NSMutableData *data, uint32_t value) {
    unsigned char bytes[4] = {(unsigned char)value,
                              (unsigned char)(value >> 8),
                              (unsigned char)(value >> 16),
                              (unsigned char)(value >> 24)};
    [data appendBytes:bytes length:4];
}

static NSURL *LCNPSBRewriteIPABundleID(NSURL *fileURL,
                                       NSString *targetBundleID,
                                       NSUInteger generation) {
    if (fileURL == nil || targetBundleID.length == 0) return nil;
    NSFileManager *fm = [NSFileManager defaultManager];
    NSNumber *sizeNumber = nil;
    [fileURL getResourceValue:&sizeNumber forKey:NSURLFileSizeKey
                        error:NULL];
    unsigned long long fileSize = sizeNumber.unsignedLongLongValue;
    if (fileSize < 22 || fileSize > 0xFFFFFFFFULL) return nil;
    NSFileHandle *input = [NSFileHandle fileHandleForReadingFromURL:fileURL
                                                               error:NULL];
    if (input == nil) return nil;
    NSURL *outputURL = nil;
    NSURL *tempURL = nil;
    BOOL finished = NO;
    NSFileHandle *output = nil;
    @try {
        NSMutableArray<NSMutableDictionary *> *entries = nil;
        if (!LCNPSBReadZipDirectory(input, fileSize, YES, &entries)) {
            return nil;
        }
        // 定位每条目数据起点（本地头名字/扩展长度与中央目录可不同）。
        for (NSMutableDictionary *entry in entries) {
            if (!LCNPSBZipEntryDataOffset(input, fileSize, entry, NULL)) {
                return nil;
            }
        }
        // 主应用 Info.plist 定真实包名；一致就原文件派发，不重打包。
        // 主应用取第一个 Payload/*.app，与 Inspect 同口径。
        NSMutableDictionary *mainInfo = nil;
        for (NSMutableDictionary *entry in entries) {
            NSArray<NSString *> *parts =
                [entry[@"name"] componentsSeparatedByString:@"/"];
            if (parts.count == 3 &&
                [parts[0] isEqualToString:@"Payload"] &&
                [parts[1] hasSuffix:@".app"] &&
                [parts[2] isEqualToString:@"Info.plist"]) {
                mainInfo = entry;
                break;
            }
        }
        if (mainInfo == nil) return nil;
        NSData *(^readEntry)(NSDictionary *) = ^NSData *(NSDictionary *entry) {
            return LCNPSBExtractZipEntry(input, fileSize,
                (NSMutableDictionary *)entry, ULLONG_MAX);
        };
        NSData *mainData = readEntry(mainInfo);
        id mainPlist = mainData.length > 0
            ? [NSPropertyListSerialization propertyListWithData:mainData
                options:NSPropertyListMutableContainersAndLeaves
                 format:NULL error:NULL] : nil;
        if (![mainPlist isKindOfClass:[NSDictionary class]]) return nil;
        NSString *realBundleID = LCNPSBString(mainPlist[@"CFBundleIdentifier"]);
        if (realBundleID.length == 0) return nil;
        if ([realBundleID isEqualToString:targetBundleID]) return fileURL;
        // 收集要改的 Info.plist：主应用、扩展、Watch，包名前缀
        // 与真实包名一致的换成原包名前缀，Watch 伴随包名同步。
        NSString *realPrefix = [realBundleID stringByAppendingString:@"."];
        BOOL mainReplaced = NO;
        for (NSMutableDictionary *entry in entries) {
            NSString *name = entry[@"name"];
            if (![name hasPrefix:@"Payload/"] ||
                ![name hasSuffix:@"/Info.plist"] ||
                [name rangeOfString:@".app/"].location == NSNotFound) {
                continue;
            }
            NSData *data = readEntry(entry);
            id plist = data.length > 0
                ? [NSPropertyListSerialization propertyListWithData:data
                    options:NSPropertyListMutableContainersAndLeaves
                     format:NULL error:NULL] : nil;
            if (![plist isKindOfClass:[NSMutableDictionary class]]) {
                if (entry == mainInfo) return nil;
                continue;
            }
            BOOL changed = NO;
            NSString *bundleID = LCNPSBString(plist[@"CFBundleIdentifier"]);
            if ([bundleID isEqualToString:realBundleID]) {
                plist[@"CFBundleIdentifier"] = targetBundleID;
                changed = YES;
            } else if ([bundleID hasPrefix:realPrefix]) {
                plist[@"CFBundleIdentifier"] = [targetBundleID
                    stringByAppendingString:
                        [bundleID substringFromIndex:realBundleID.length]];
                changed = YES;
            }
            if ([LCNPSBString(plist[@"WKCompanionAppBundleIdentifier"])
                    isEqualToString:realBundleID]) {
                plist[@"WKCompanionAppBundleIdentifier"] = targetBundleID;
                changed = YES;
            }
            if (!changed) {
                if (entry == mainInfo) return nil;
                continue;
            }
            NSData *newData = [NSPropertyListSerialization
                dataWithPropertyList:plist
                              format:NSPropertyListBinaryFormat_v1_0
                             options:0 error:NULL];
            if (newData.length == 0) return nil;
            entry[@"replacement"] = newData;
            if (entry == mainInfo) mainReplaced = YES;
        }
        if (!mainReplaced) return nil;
        // 输出/临时文件带派发代次：暂停恢复/失败重试后新一轮
        // 改包与旧后台改包各写各的文件，旧回调删自己那份，
        // 不覆盖新一轮正在写/已派发的文件。
        NSString *outputName = [NSString stringWithFormat:
            @"install-%@-g%lu.ipa", targetBundleID,
            (unsigned long)generation];
        outputURL = [[fileURL URLByDeletingLastPathComponent]
            URLByAppendingPathComponent:outputName];
        tempURL = [outputURL URLByAppendingPathExtension:@"tmp"];
        [fm removeItemAtURL:tempURL error:NULL];
        if (![fm createFileAtPath:tempURL.path contents:nil
                       attributes:nil]) {
            return nil;
        }
        output = [NSFileHandle fileHandleForWritingToURL:tempURL error:NULL];
        if (output == nil) return nil;
        unsigned long long offset = 0;
        NSMutableData *centralOut = [NSMutableData data];
        for (NSMutableDictionary *entry in entries) {
            if (offset > 0xFFFFFF00ULL) return nil;
            NSData *replacement = entry[@"replacement"];
            uint16_t method = replacement != nil ? 0
                : [entry[@"method"] unsignedShortValue];
            uint16_t flags = [entry[@"flags"] unsignedShortValue] & ~0x0008;
            uint32_t crc = replacement != nil
                ? (uint32_t)crc32(crc32(0L, Z_NULL, 0),
                                  replacement.bytes,
                                  (uInt)replacement.length)
                : [entry[@"crc"] unsignedIntValue];
            uint32_t compressed = replacement != nil
                ? (uint32_t)replacement.length
                : [entry[@"compressed"] unsignedIntValue];
            uint32_t uncompressed = replacement != nil
                ? (uint32_t)replacement.length
                : [entry[@"uncompressed"] unsignedIntValue];
            NSData *nameData = entry[@"nameData"];
            NSMutableData *local = [NSMutableData data];
            LCNPSBAppendU32(local, 0x04034b50);
            LCNPSBAppendU16(local,
                [entry[@"versionNeeded"] unsignedShortValue]);
            LCNPSBAppendU16(local, flags);
            LCNPSBAppendU16(local, method);
            LCNPSBAppendU16(local, [entry[@"modTime"] unsignedShortValue]);
            LCNPSBAppendU16(local, [entry[@"modDate"] unsignedShortValue]);
            LCNPSBAppendU32(local, crc);
            LCNPSBAppendU32(local, compressed);
            LCNPSBAppendU32(local, uncompressed);
            LCNPSBAppendU16(local, (uint16_t)nameData.length);
            LCNPSBAppendU16(local, 0);
            [local appendData:nameData];
            [output writeData:local];
            unsigned long long entryOffset = offset;
            offset += local.length;
            if (replacement != nil) {
                [output writeData:replacement];
                offset += replacement.length;
            } else {
                [input seekToFileOffset:
                    [entry[@"dataOffset"] unsignedLongLongValue]];
                unsigned long long remaining = compressed;
                while (remaining > 0) {
                    NSData *chunk = [input readDataOfLength:
                        (NSUInteger)MIN(remaining, 1024ULL * 1024)];
                    if (chunk.length == 0) return nil;
                    [output writeData:chunk];
                    remaining -= chunk.length;
                    offset += chunk.length;
                }
            }
            LCNPSBAppendU32(centralOut, 0x02014b50);
            LCNPSBAppendU16(centralOut,
                [entry[@"versionMadeBy"] unsignedShortValue]);
            LCNPSBAppendU16(centralOut,
                [entry[@"versionNeeded"] unsignedShortValue]);
            LCNPSBAppendU16(centralOut, flags);
            LCNPSBAppendU16(centralOut, method);
            LCNPSBAppendU16(centralOut,
                [entry[@"modTime"] unsignedShortValue]);
            LCNPSBAppendU16(centralOut,
                [entry[@"modDate"] unsignedShortValue]);
            LCNPSBAppendU32(centralOut, crc);
            LCNPSBAppendU32(centralOut, compressed);
            LCNPSBAppendU32(centralOut, uncompressed);
            LCNPSBAppendU16(centralOut, (uint16_t)nameData.length);
            LCNPSBAppendU16(centralOut, 0);
            LCNPSBAppendU16(centralOut, 0);
            LCNPSBAppendU16(centralOut, 0);
            LCNPSBAppendU16(centralOut,
                [entry[@"internalAttrs"] unsignedShortValue]);
            LCNPSBAppendU32(centralOut,
                [entry[@"externalAttrs"] unsignedIntValue]);
            LCNPSBAppendU32(centralOut, (uint32_t)entryOffset);
            [centralOut appendData:nameData];
        }
        unsigned long long centralStart = offset;
        [output writeData:centralOut];
        offset += centralOut.length;
        NSMutableData *eocdOut = [NSMutableData data];
        LCNPSBAppendU32(eocdOut, 0x06054b50);
        LCNPSBAppendU16(eocdOut, 0);
        LCNPSBAppendU16(eocdOut, 0);
        LCNPSBAppendU16(eocdOut, (uint16_t)entries.count);
        LCNPSBAppendU16(eocdOut, (uint16_t)entries.count);
        LCNPSBAppendU32(eocdOut, (uint32_t)centralOut.length);
        LCNPSBAppendU32(eocdOut, (uint32_t)centralStart);
        LCNPSBAppendU16(eocdOut, 0);
        [output writeData:eocdOut];
        [output closeFile];
        output = nil;
        [fm removeItemAtURL:outputURL error:NULL];
        if (![fm moveItemAtURL:tempURL toURL:outputURL error:NULL]) {
            return nil;
        }
        // 回读校验主包名已是原包名才许派发。
        NSDictionary *verify = LCNPSBInspectIPAFile(outputURL);
        if (verify == nil ||
            ![verify[@"bundleIdentifier"] isEqualToString:targetBundleID]) {
            [fm removeItemAtURL:outputURL error:NULL];
            return nil;
        }
        finished = YES;
        return outputURL;
    } @catch (NSException *exception) {
        return nil;
    } @finally {
        [input closeFile];
        [output closeFile];
        if (!finished && tempURL != nil) {
            [fm removeItemAtURL:tempURL error:NULL];
        }
    }
}

#pragma mark - 下载引擎（分段、断点续传、暂停/继续、批量队列）

@class LCNPSBStore;

@interface LCNPSBDownloadEngine : NSObject <NSURLSessionDataDelegate>
@property (nonatomic, strong) NSMutableArray<NSMutableDictionary *> *jobs;
@property (nonatomic, copy, nullable) void (^onJobCompleted)(NSDictionary *job);
+ (instancetype)sharedEngine;
- (void)loadJobs;
- (NSMutableDictionary *)enqueueJob:(NSDictionary *)job;
- (void)pauseJob:(NSDictionary *)job;
/// 原子批量暂停（全部暂停）：引擎队列内一次改完、一次
/// save/pump，返回真正暂停（含合并中暂存）的 jobID。
/// 不逐个 pauseJob，避免暂停第一个就 pump 拉起排队任务。
- (NSArray<NSString *> *)pauseJobsWithIDs:(NSArray<NSString *> *)jobIDs;
- (void)resumeJob:(NSDictionary *)job;
- (void)prioritizeJob:(NSDictionary *)job;
- (void)cancelJob:(NSDictionary *)job deleteFiles:(BOOL)deleteFiles;
- (NSInteger)clearFinished;
/// 可清数（与 clearFinished 同口径）：只读快照，主线程可调。
- (NSInteger)clearableFinishedCount;
- (void)pumpQueue;
- (void)updateJob:(NSDictionary *)job values:(NSDictionary *)values;
- (nullable NSMutableDictionary *)jobWithID:(NSString *)jobID;
- (nullable NSDictionary *)activeJobForBundleID:(NSString *)bundleID
                                        version:(nullable NSString *)version;
- (long long)downloadedBytesForJob:(NSDictionary *)job;
- (double)progressForJob:(NSDictionary *)job;
- (double)speedForJob:(NSDictionary *)job;
- (NSURL *)finalFileURLForJob:(NSDictionary *)job;
- (void)handleDidEnterBackground;
- (void)handleWillEnterForeground;
- (NSArray<NSMutableDictionary *> *)jobsSnapshot;
// 内部：快照发布/磁盘字节/合并（定义在实现后段，先声明防
// 编译器按 id 猜返回值）。
- (BOOL)jobIsClearableFinished:(NSDictionary *)job;
- (void)publishSnapshot;
- (void)suppressBlueDotsForFailedJobs;
- (void)schedulePumpAfter:(NSTimeInterval)delay;
- (BOOL)scheduleAutoRetryForJob:(NSMutableDictionary *)job
                          reason:(NSString *)reason;
- (long long)downloadedBytesOnDiskForJob:(NSDictionary *)job;
- (BOOL)jobIsLiveActive:(NSDictionary *)job;
- (void)finishJobIfComplete:(NSMutableDictionary *)job;
- (NSDictionary *)performMergeForJobCopy:(NSDictionary *)job;
- (void)applyMergeResult:(NSDictionary *)result
                   jobID:(NSString *)jobID
              generation:(NSInteger)generation;
@end

static const void *LCNPSBEngineQueueKey = &LCNPSBEngineQueueKey;

@implementation LCNPSBDownloadEngine {
    NSURLSession *_session;
    NSMutableDictionary<NSString *, NSMutableArray<NSURLSessionDataTask *> *> *_tasks;
    NSMutableDictionary<NSString *, NSMutableDictionary *> *_speedSamples;
    NSMutableDictionary<NSString *, NSFileHandle *> *_segmentHandles;
    NSMutableDictionary<NSString *, NSNumber *> *_hostCooldownUntil;
    NSMutableDictionary<NSString *, NSNumber *> *_hostConcurrencyLimit;
    // 自适应加路的进程内测速状态（不落盘）：每任务当前路数
    // 起算时间、速度 EMA、升路前基线、升路后是否已评估收益。
    NSMutableDictionary<NSString *, NSMutableDictionary *> *_adaptiveState;
    // 已登记蓝点失败抑制的任务键（jobID|版本），saveJobs
    // 扫描失败任务时去重，不每轮落盘都重写抑制表。
    NSMutableSet<NSString *> *_blueDotSuppressedJobs;
    dispatch_queue_t _queue;
    // 合并/查包专用串行队列：整包合并+解压查包是秒级文件活，
    // 不再占引擎队列堵分段写块、状态查询与用户动作。
    dispatch_queue_t _mergeQueue;
    NSMutableSet<NSString *> *_mergingJobIDs;
    // 已发布只读快照：引擎队列变更后原子替换，主线程只读指针，
    // 绝不 dispatch_sync 引擎队列等写块/合并。快照里的 job 是
    // 不可变拷贝，metrics 是发布时在引擎队列算好的
    // bytes/progress/speed，读方不碰文件系统。
    NSArray<NSDictionary *> *_publishedJobs;
    NSDictionary<NSString *, NSDictionary *> *_publishedMetrics;
    NSUInteger _publishedActiveCount;
    NSUInteger _publishedMergingCount;
    NSTimeInterval _lastSnapshotPublishAt;
    UIBackgroundTaskIdentifier _backgroundTask;
    BOOL _notifyPending;
}

+ (instancetype)sharedEngine {
    static LCNPSBDownloadEngine *engine = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ engine = [[LCNPSBDownloadEngine alloc] init]; });
    return engine;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _jobs = [NSMutableArray array];
        _tasks = [NSMutableDictionary dictionary];
        _speedSamples = [NSMutableDictionary dictionary];
        _segmentHandles = [NSMutableDictionary dictionary];
        _hostCooldownUntil = [NSMutableDictionary dictionary];
        _hostConcurrencyLimit = [NSMutableDictionary dictionary];
        _adaptiveState = [NSMutableDictionary dictionary];
        _blueDotSuppressedJobs = [NSMutableSet set];
        _queue = dispatch_queue_create("LCNPSourceBox.download", DISPATCH_QUEUE_SERIAL);
        dispatch_queue_set_specific(_queue, LCNPSBEngineQueueKey,
                                    (void *)LCNPSBEngineQueueKey, NULL);
        _mergeQueue = dispatch_queue_create("LCNPSourceBox.merge", DISPATCH_QUEUE_SERIAL);
        _mergingJobIDs = [NSMutableSet set];
        _publishedJobs = @[];
        _publishedMetrics = @{};
        _backgroundTask = UIBackgroundTaskInvalid;
        NSURLSessionConfiguration *configuration =
            [NSURLSessionConfiguration defaultSessionConfiguration];
        // 同主机最多 2 个任务、每任务自适应最高 8 路，连接上限
        // 按 2×8 给足；起步仍是每任务 4 路，升路有收益判断与
        // 429 减半/同主机冷却兜底，不是一上来开满。
        configuration.HTTPMaximumConnectionsPerHost = 16;
        configuration.timeoutIntervalForRequest = 30.0;
        configuration.timeoutIntervalForResource = 24 * 60 * 60;
        configuration.allowsCellularAccess = YES;
        // 不等连通性：境外直连不通时 waitsForConnectivity 会让任务
        // 长时间停在 0% 不报错，关掉才能尽快超时换镜像重试。
        configuration.waitsForConnectivity = NO;
        _session = [NSURLSession sessionWithConfiguration:configuration
                                                 delegate:self delegateQueue:nil];
        [self loadJobs];
        // 还在 sharedEngine 的 dispatch_once 里，外界拿不到引擎，
        // 直接发布首份快照，首帧读到的就是恢复的任务列表。
        [self publishSnapshot];
    }
    return self;
}

// 引擎状态只在串行队列上改。写操作（入队/暂停/继续/取消等
// 用户动作）从主线程同步切队列保证顺序与即时生效；只读查询
// 一律读已发布快照，禁止主线程 dispatch_sync 等队列——队列上
// 排着分段写块时每格卡片同步等一次就是整页卡死。
- (BOOL)isOnEngineQueue {
    return dispatch_get_specific(LCNPSBEngineQueueKey) != NULL;
}
/// 发布不可变快照（只能在引擎队列或 init 调用）：job 浅拷贝
/// （segments 数组一并拷贝，段字典从不原地改）、metrics 在
/// 本队列算好文件字节数，读方零文件 IO。任务数通常个位数，
/// 全量拷贝便宜；进度发布在 didReceiveData 侧节流，不每块发。
- (void)publishSnapshot {
    NSMutableArray<NSDictionary *> *jobs = [NSMutableArray array];
    NSMutableDictionary<NSString *, NSDictionary *> *metrics =
        [NSMutableDictionary dictionary];
    NSUInteger active = 0;
    for (NSMutableDictionary *job in _jobs) {
        NSMutableDictionary *copy = [job mutableCopy];
        if ([copy[@"segments"] isKindOfClass:[NSArray class]]) {
            copy[@"segments"] = [copy[@"segments"] copy];
        }
        // 合并期用户动作的暂存标记不外露、不落盘。
        [copy removeObjectForKey:@"pauseAfterMerge"];
        [copy removeObjectForKey:@"cancelAfterMerge"];
        [copy removeObjectForKey:@"cancelDeleteFiles"];
        [jobs addObject:[copy copy]];
        // 非下载中任务的分段文件不会变，字节数复用上一轮
        // metrics，不每次 saveJobs 都把全部任务分段 stat 一遍
        // （批量入队时 saveJobs 频繁，这笔开销会叠起来）。
        NSString *state = job[@"state"];
        BOOL live = [state isEqualToString:@"downloading"] ||
            [state isEqualToString:@"preparing"];
        NSDictionary *previous = job[@"id"] != nil
            ? _publishedMetrics[job[@"id"]] : nil;
        NSUInteger segmentCount =
            [job[@"segments"] isKindOfClass:[NSArray class]]
                ? [job[@"segments"] count] : 0;
        // 分段被重置（单流重下）时段数变了，旧字节数作废重测。
        BOOL reuseBytes = !live && previous != nil &&
            [previous[@"segmentCount"] unsignedIntegerValue] == segmentCount;
        long long bytes = reuseBytes
            ? [previous[@"bytes"] longLongValue]
            : [self downloadedBytesOnDiskForJob:job];
        long long total = [job[@"totalBytes"] longLongValue];
        double progress = total > 0
            ? MIN(1.0, MAX(0.0, (double)bytes / (double)total))
            : ([job[@"state"] isEqualToString:@"completed"] ? 1.0 : 0.0);
        double speed = [_speedSamples[job[@"id"] ?: @""][@"speed"] doubleValue];
        if (job[@"id"] != nil) {
            metrics[job[@"id"]] = @{@"bytes": @(bytes),
                                     @"progress": @(progress),
                                     @"speed": @(speed),
                                     @"segmentCount": @(segmentCount)};
        }
        if ([self jobIsLiveActive:job]) active++;
    }
    NSUInteger merging = _mergingJobIDs.count;
    NSArray<NSDictionary *> *publishedJobs = [jobs copy];
    NSDictionary *publishedMetrics = [metrics copy];
    @synchronized (self) {
        _publishedJobs = publishedJobs;
        _publishedMetrics = publishedMetrics;
        _publishedActiveCount = active;
        _publishedMergingCount = merging;
    }
    _lastSnapshotPublishAt = [NSDate date].timeIntervalSince1970;
}
- (NSArray<NSDictionary *> *)publishedJobs {
    @synchronized (self) { return _publishedJobs ?: @[]; }
}
- (NSDictionary *)publishedMetricsForJobID:(NSString *)jobID {
    if (jobID.length == 0) return nil;
    @synchronized (self) { return _publishedMetrics[jobID]; }
}
- (NSArray<NSMutableDictionary *> *)jobsSnapshot {
    // 引擎队列内调用方（后台到期处理）要真 job 原地改状态；
    // 队列外一律给不可变快照，读方改它会直接崩——现有读方
    // 全是只读+按 id 回引擎执行动作，已逐一核对。
    if ([self isOnEngineQueue]) return [_jobs copy];
    return (NSArray<NSMutableDictionary *> *)[self publishedJobs];
}
- (NSInteger)bumpGenerationForJob:(NSMutableDictionary *)job {
    NSInteger generation = [job[@"generation"] integerValue] + 1;
    job[@"generation"] = @(generation);
    return generation;
}
- (BOOL)generationMatches:(NSArray<NSString *> *)parts job:(NSDictionary *)job {
    if (parts.count < 4) return YES;
    return parts[3].integerValue == [job[@"generation"] integerValue];
}

- (NSURL *)jobsFileURL {
    NSURL *directory = LCNPSBSubdirectory(@"Downloads");
    return [directory URLByAppendingPathComponent:@"jobs.json"];
}

- (NSURL *)jobDirectory:(NSString *)jobID {
    NSURL *directory = LCNPSBSubdirectory(@"Downloads");
    NSURL *url = [directory URLByAppendingPathComponent:jobID ?: @"unknown"
                                            isDirectory:YES];
    [[NSFileManager defaultManager] createDirectoryAtURL:url
                             withIntermediateDirectories:YES
                                              attributes:nil error:NULL];
    return url;
}

- (void)loadJobs {
    @try {
        NSData *data = [NSData dataWithContentsOfURL:[self jobsFileURL]];
        id json = data.length > 0
            ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
        if ([json isKindOfClass:[NSArray class]]) {
            for (id item in json) {
                if (![item isKindOfClass:[NSDictionary class]]) continue;
                NSMutableDictionary *job = [item mutableCopy];
                if ([job[@"state"] isEqualToString:@"downloading"] ||
                    [job[@"state"] isEqualToString:@"preparing"]) {
                    job[@"state"] = @"paused";
                    job[@"errorMessage"] = @"下载已暂停，点继续可断点续传";
                }
                // 退避时间是进程内状态，重启后不该继续挡着排队任务。
                [job removeObjectForKey:@"retryNotBefore"];
                [job removeObjectForKey:@"segmentRetryNotBefore"];
                // 整任务自动重试的等待要跨重启恢复：queued 且
                // autoRetryNotBefore 还在的，到点自动续传只补
                // 缺口；已过期的立刻排队（轮数已落盘，不无限
                // 循环）。暂停/失败/完成的不复活，清掉等待标记。
                if ([job[@"state"] isEqualToString:@"queued"] &&
                    [job[@"autoRetryNotBefore"] doubleValue] > 0) {
                    NSTimeInterval now =
                        [NSDate date].timeIntervalSince1970;
                    NSTimeInterval until =
                        [job[@"autoRetryNotBefore"] doubleValue];
                    // 系统时钟被改到远未来时钳住等待，不让任务
                    // 假死等几天；最长再等一轮上限 120 秒。
                    if (until > now + 120.0) until = now + 120.0;
                    job[@"autoRetryNotBefore"] = @(until);
                    job[@"retryNotBefore"] = @(until);
                } else {
                    [job removeObjectForKey:@"autoRetryNotBefore"];
                }
                // 合并期暂存动作同理：重启后任务已转 paused，
                // 旧标记不能在下次合并完突然删任务。
                [job removeObjectForKey:@"pauseAfterMerge"];
                [job removeObjectForKey:@"cancelAfterMerge"];
                [job removeObjectForKey:@"cancelDeleteFiles"];
                // 旧版本 dispatching 从未被现行代码写入：归一化
                // 为 waitingResult 走对账，不再各处留遗留分支。
                if ([job[@"dispatchState"] isEqualToString:@"dispatching"]) {
                    job[@"dispatchState"] = @"waitingResult";
                }
                [_jobs addObject:job];
            }
        }
    } @catch (NSException *exception) {
    }
    // 存量失败/待重试任务先登记蓝点抑制，重启后首次桌面
    // 对账不把失败更新误亮成已更新未打开。
    [self suppressBlueDotsForFailedJobs];
    // 重启恢复待自动重试：未来到点的排定时泵，已过期的
    // 立刻泵（pumpQueue 自带 retryNotBefore 门控与并发口径）。
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    NSTimeInterval earliestWake = 0;
    for (NSDictionary *job in _jobs) {
        if (![job[@"state"] isEqualToString:@"queued"]) continue;
        NSTimeInterval until = [job[@"autoRetryNotBefore"] doubleValue];
        if (until <= 0) continue;
        if (earliestWake == 0 || until < earliestWake) {
            earliestWake = until;
        }
    }
    if (earliestWake > now) {
        [self schedulePumpAfter:earliestWake - now + 0.05];
    } else if (earliestWake > 0) {
        [self pumpQueue];
    }
}

// 失败/待重试任务登记蓝点抑制：saveJobs 是下载失败与派发
// 失败共同落盘口，loadJobs 恢复存量失败任务时也扫一遍，
// 免得重启后首次对账先亮点。更新没成功不亮蓝点，哪怕宿主
// 已把新版落盘一半/装成第二份，对账也不误记。暂停
// （paused/pausedDispatch）不是失败，不登记；同版本重试
// 真装成功时 RecordInstalledUpdate 自动解除。
- (void)suppressBlueDotsForFailedJobs {
    for (NSDictionary *job in _jobs) {
        // 自动重试等待中（queued+autoRetryNotBefore）也算
        // 没装成功：期间不亮蓝点，真装成功才由
        // RecordInstalledUpdate 解除抑制照常亮。
        BOOL failed = [job[@"state"] isEqualToString:@"failed"] ||
            [job[@"dispatchState"] isEqualToString:@"failed"] ||
            ([job[@"state"] isEqualToString:@"queued"] &&
             [job[@"autoRetryNotBefore"] doubleValue] > 0);
        if (!failed) continue;
        NSString *version = LCNPSBString(job[@"version"]) ?: @"";
        NSString *bundleId =
            LCNPSBString(job[@"targetBundleIdentifier"]) ?:
            LCNPSBString(job[@"realBundleIdentifier"]) ?:
            LCNPSBString(job[@"bundleIdentifier"]) ?: @"";
        NSString *name = LCNPSBString(job[@"appName"]) ?: @"";
        if (version.length == 0 ||
            (bundleId.length == 0 && name.length == 0)) continue;
        NSString *suppressKey = [NSString stringWithFormat:@"%@|%@",
            job[@"id"] ?: @"", version];
        if ([_blueDotSuppressedJobs containsObject:suppressKey]) continue;
        [_blueDotSuppressedJobs addObject:suppressKey];
        LCNPSuppressBlueDotForFailedUpdate(bundleId,
            LCNPSBString(job[@"targetFolderName"]) ?: @"",
            version, name);
    }
}

- (void)saveJobs {
    if (dispatch_get_specific(LCNPSBEngineQueueKey) == NULL) {
        dispatch_sync(_queue, ^{ [self saveJobs]; });
        return;
    }
    [self suppressBlueDotsForFailedJobs];
    @try {
        NSMutableArray *plain = [NSMutableArray array];
        for (NSDictionary *job in _jobs) {
            NSMutableDictionary *copy = [job mutableCopy];
            [copy removeObjectForKey:@"speed"];
            [copy removeObjectForKey:@"retryNotBefore"];
            [copy removeObjectForKey:@"segmentRetryNotBefore"];
            [copy removeObjectForKey:@"pauseAfterMerge"];
            [copy removeObjectForKey:@"cancelAfterMerge"];
            [copy removeObjectForKey:@"cancelDeleteFiles"];
            [plain addObject:copy];
        }
        // 非 JSON 值混入时逐个剔除坏任务再落盘，不让一份坏
        // 数据把全部任务持久化静默拖没。
        if (![NSJSONSerialization isValidJSONObject:plain]) {
            NSMutableArray *valid = [NSMutableArray array];
            for (id item in plain) {
                if ([NSJSONSerialization isValidJSONObject:@[item]]) {
                    [valid addObject:item];
                }
            }
            plain = valid;
        }
        NSError *saveError = nil;
        NSData *data = [NSJSONSerialization dataWithJSONObject:plain
            options:0 error:&saveError];
        if (data.length > 0 && saveError == nil) {
            [data writeToURL:[self jobsFileURL] atomically:YES];
        }
    } @catch (NSException *exception) {
    }
    // 状态变更几乎都经 saveJobs 落盘，顺带发布快照，主线程
    // 下一帧读到的就是新状态，不必各调用点手动发布漏一处。
    [self publishSnapshot];
}

- (void)notifyChangedSoon {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->_notifyPending) return;
        self->_notifyPending = YES;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            self->_notifyPending = NO;
            LCNPSBPostChanged();
        });
    });
}

- (NSMutableDictionary *)jobWithID:(NSString *)jobID {
    // 队列内给真 job（内部改状态）；队列外给快照拷贝（只读，
    // 动作按 id 回队列执行），不同步等队列。
    NSArray *jobs = [self isOnEngineQueue] ? _jobs : [self publishedJobs];
    for (NSMutableDictionary *job in jobs) {
        if ([job[@"id"] isEqualToString:jobID]) return job;
    }
    return nil;
}


- (NSString *)hostForJob:(NSDictionary *)job {
    NSURL *url = [NSURL URLWithString:
        LCNPSBString(job[@"finalURLString"]) ?:
        LCNPSBString(job[@"mirrorURLString"]) ?:
        LCNPSBString(job[@"urlString"]) ?: @""];
    return url.host.lowercaseString ?: @"";
}

// 每任务默认 4 路起步；自适应测速有收益时逐步升到 6/8 路
// （见 maybeAdaptConcurrencyForJob），被限流后逐级减半到
// 1 路单流兜底。降下来的路数记在任务上，续传也保持低并发，
// 不再一上来冲服务器；升上去的路数在每次重新开下时回到
// 4 路重新测（见 beginSegmentsForJob），网络变了不硬冲。
- (NSInteger)segmentConcurrencyForJob:(NSDictionary *)job {
    NSInteger value = [job[@"segmentConcurrency"] integerValue];
    if (value <= 0) value = 4;
    value = MIN(8, MAX(1, value));
    // 同主机刚被限流降过路数，新任务也按降下来的路数开，
    // 不让每个新任务都重新冲一遍 429（进程内记忆，重启恢复默认）。
    NSInteger hostLimit = [_hostConcurrencyLimit[[self hostForJob:job]] integerValue];
    if (hostLimit > 0) value = MIN(value, hostLimit);
    return value;
}

- (NSTimeInterval)retryAfterSecondsFromResponse:(NSHTTPURLResponse *)http {
    NSString *raw = nil;
    for (NSString *key in http.allHeaderFields) {
        if ([key.lowercaseString isEqualToString:@"retry-after"]) {
            raw = [NSString stringWithFormat:@"%@", http.allHeaderFields[key]];
            break;
        }
    }
    if (raw.length == 0) return 0;
    NSTimeInterval seconds = raw.doubleValue;
    if (seconds > 0) return MIN(seconds, 120.0);
    NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
    formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    formatter.timeZone = [NSTimeZone timeZoneWithAbbreviation:@"GMT"];
    formatter.dateFormat = @"EEE, dd MMM yyyy HH:mm:ss zzz";
    NSDate *date = [formatter dateFromString:raw];
    if (date != nil) return MIN(MAX(0.0, date.timeIntervalSinceNow), 120.0);
    return 0;
}

- (void)closeSegmentHandlesForJobID:(NSString *)jobID {
    NSString *prefix = [NSString stringWithFormat:@"%@|", jobID ?: @""];
    for (NSString *key in [_segmentHandles.allKeys copy]) {
        if ([key hasPrefix:prefix]) {
            [_segmentHandles[key] closeFile];
            [_segmentHandles removeObjectForKey:key];
        }
    }
}

- (void)schedulePumpAfter:(NSTimeInterval)delay {
    if (delay <= 0) return;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(delay * NSEC_PER_SEC)),
                   _queue, ^{
        [weakSelf pumpQueue];
    });
}

// 整任务自动重试：单段重试/429 退避/换镜像都耗尽后，下载
// 类可恢复失败（网络中断、超时、连接截断、镜像都失败、
// 429 连续限流）再自动排最多 3 轮，间隔 30/60/120 秒递增
// 退避，断点续传只补缺口；轮数耗尽返回 NO，调用方标
// failed 停在「重试」等手动。安装类安全错误（装成第二份、
// 包名不一致、解析/改包失败、等 LC 确认超时）不走这里，
// 仍手动重试防装出两份。等待时间落盘 autoRetryNotBefore，
// 重启恢复到点自动续；用户暂停/取消清标记不复活（见
// pauseJob/cancelJob），手动重试计数清零（见 resumeJob）。
// 429 降路记忆与 segmentRateLimited 不动：限流任务自动
// 重试仍按降下来的低路数开，不复升冲服务器。
- (BOOL)scheduleAutoRetryForJob:(NSMutableDictionary *)job
                          reason:(NSString *)reason {
    if (job == nil) return NO;
    if ([_mergingJobIDs containsObject:job[@"id"] ?: @""]) return NO;
    NSString *state = job[@"state"];
    if ([state isEqualToString:@"paused"] ||
        [state isEqualToString:@"completed"]) return NO;
    NSInteger round = [job[@"autoRetryCount"] integerValue] + 1;
    if (round > 3) {
        [job removeObjectForKey:@"autoRetryNotBefore"];
        return NO;
    }
    NSTimeInterval delay = MIN(120.0, 30.0 * pow(2.0, round - 1)) +
        (NSTimeInterval)arc4random_uniform(1000) / 1000.0;
    NSTimeInterval until = [NSDate date].timeIntervalSince1970 + delay;
    NSString *jobID = job[@"id"];
    [self bumpGenerationForJob:job];
    for (NSURLSessionDataTask *task in _tasks[jobID] ?: @[]) [task cancel];
    [_tasks removeObjectForKey:jobID];
    [self closeSegmentHandlesForJobID:jobID];
    [_adaptiveState removeObjectForKey:jobID ?: @""];
    // 新一轮从原地址重新探活、镜像候选重新轮：签名直链
    // 过期/镜像当时挂了，过几十秒可能已恢复；探活核总
    // 大小/ETag，已下分段保留只补缺口，文件换版才清段。
    job[@"retryCount"] = @0;
    [job removeObjectForKey:@"mirrorIndex"];
    [job removeObjectForKey:@"mirrorURLString"];
    [job removeObjectForKey:@"proxyPlan"];
    [job removeObjectForKey:@"finalURLString"];
    [job removeObjectForKey:@"finalURLFallbackUsed"];
    [job removeObjectForKey:@"segmentRetryNotBefore"];
    job[@"needsProbe"] = @YES;
    job[@"autoRetryCount"] = @(round);
    job[@"autoRetryNotBefore"] = @(until);
    job[@"retryNotBefore"] = @(until);
    job[@"state"] = @"queued";
    job[@"stateChangedAt"] = @([NSDate date].timeIntervalSince1970);
    job[@"errorMessage"] = [NSString stringWithFormat:
        @"%@，%ld 秒后自动重试（第 %ld/3 轮，已下进度保留）",
        reason.length > 0 ? reason : @"下载失败",
        (long)ceil(delay), (long)round];
    [self saveJobs];
    LCNPSBPostChanged();
    [self schedulePumpAfter:delay + 0.05];
    [self pumpQueue];
    return YES;
}

// HTTP 429：不是下载坏了，是服务器嫌连接太密。停掉本任务全部连接、
// 并发减半（8→4→2→1 单路兜底）、按 Retry-After 或指数退避等一会再续传，
// 同一主机其他任务也一起冷却，避免刚降下来又被别的任务冲限流。
// 已下分段全保留，退避结束只补缺口。连续限流 6 次才标失败等手动重试。
- (void)handleRateLimitForJob:(NSMutableDictionary *)job
                   retryAfter:(NSTimeInterval)retryAfter {
    if (job == nil) return;
    if ([_mergingJobIDs containsObject:job[@"id"] ?: @""]) return;
    NSString *state = job[@"state"];
    if ([state isEqualToString:@"paused"] || [state isEqualToString:@"failed"] ||
        [state isEqualToString:@"completed"]) return;
    // 同一轮多个分段同时吃 429，只处理第一次，后面的看到已排队退避就跳过。
    if ([state isEqualToString:@"queued"] &&
        [job[@"retryNotBefore"] doubleValue] > [NSDate date].timeIntervalSince1970) return;
    NSInteger count = [job[@"rateLimitCount"] integerValue] + 1;
    job[@"rateLimitCount"] = @(count);
    NSInteger concurrency = MAX(1, [self segmentConcurrencyForJob:job] / 2);
    job[@"segmentConcurrency"] = @(concurrency);
    // 吃过 429 的任务本轮不再自适应升路（手动重试也保持降
    // 下来的路数，见 resumeJob 注释口径），防反复冲限流。
    job[@"segmentRateLimited"] = @YES;
    [_adaptiveState removeObjectForKey:job[@"id"] ?: @""];
    [self bumpGenerationForJob:job];
    for (NSURLSessionDataTask *task in _tasks[job[@"id"]] ?: @[]) [task cancel];
    [_tasks removeObjectForKey:job[@"id"]];
    [self closeSegmentHandlesForJobID:job[@"id"]];
    [job removeObjectForKey:@"segmentRetryNotBefore"];
    NSInteger totalRetries = [job[@"totalRetryCount"] integerValue] + 1;
    job[@"totalRetryCount"] = @(totalRetries);
    if (count > 6 || totalRetries > 30) {
        // 连续限流先走整任务自动重试（间隔拉长到 30 秒级、
        // 路数已降到最低且不复升），3 轮还限流才停手动。
        if ([self scheduleAutoRetryForJob:job
            reason:@"下载失败（服务器限流 HTTP 429）"]) return;
        job[@"state"] = @"failed";
        job[@"stateChangedAt"] = @([NSDate date].timeIntervalSince1970);
        [job removeObjectForKey:@"retryNotBefore"];
        job[@"errorMessage"] = @"下载失败（服务器限流 HTTP 429），稍后再重试";
        [self saveJobs];
        LCNPSBPostChanged();
        [self pumpQueue];
        return;
    }
    NSTimeInterval backoff = MIN(45.0, 3.0 * pow(2.0, count - 1));
    NSTimeInterval delay = MAX(retryAfter, backoff) +
        (NSTimeInterval)arc4random_uniform(1000) / 1000.0;
    NSTimeInterval until = [NSDate date].timeIntervalSince1970 + delay;
    job[@"state"] = @"queued";
    job[@"stateChangedAt"] = @([NSDate date].timeIntervalSince1970);
    job[@"retryNotBefore"] = @(until);
    job[@"errorMessage"] = [NSString stringWithFormat:
        @"服务器限流，%ld 秒后自动重试（已降为 %ld 路）",
        (long)ceil(delay), (long)concurrency];
    NSString *host = [self hostForJob:job];
    if (host.length > 0) {
        _hostCooldownUntil[host] = @(until);
        _hostConcurrencyLimit[host] = @(concurrency);
    }
    [self saveJobs];
    LCNPSBPostChanged();
    [self schedulePumpAfter:delay + 0.05];
    [self pumpQueue];
}

- (NSURL *)finalFileURLForJob:(NSDictionary *)job {
    // 纯按字段拼路径，不需要上引擎队列；队列外优先用快照里的
    // 同 id 任务字段，避免读正在被引擎改的真 job 字典。
    if (![self isOnEngineQueue]) {
        NSDictionary *snapshot = [self jobWithID:job[@"id"]];
        if (snapshot != nil) job = snapshot;
    }
    NSString *fileName = LCNPSBString(job[@"fileName"]);
    if (fileName.length == 0) {
        NSString *extension = LCNPSBBool(job[@"isAPK"], NO) ? @"apk" : @"ipa";
        fileName = [NSString stringWithFormat:@"%@.%@",
            LCNPSBString(job[@"appName"]) ?: @"app", extension];
    }
    fileName = [[fileName componentsSeparatedByCharactersInSet:
        [NSCharacterSet characterSetWithCharactersInString:@"/:"]] componentsJoinedByString:@"-"];
    return [[self jobDirectory:job[@"id"]] URLByAppendingPathComponent:fileName];
}

- (long long)fileSizeAtURL:(NSURL *)url {
    NSNumber *size = nil;
    [url getResourceValue:&size forKey:NSURLFileSizeKey error:NULL];
    return size.longLongValue;
}

/// 磁盘实测字节数：只许引擎队列（真 job）或合并队列
/// （任务拷贝）调用，读方 UI 走快照 metrics 不碰文件。
- (long long)downloadedBytesOnDiskForJob:(NSDictionary *)job {
    if ([job[@"state"] isEqualToString:@"completed"]) {
        long long finalSize = [self fileSizeAtURL:[self finalFileURLForJob:job]];
        if (finalSize > 0) return finalSize;
    }
    long long total = 0;
    NSArray *segments = [job[@"segments"] isKindOfClass:[NSArray class]]
        ? job[@"segments"] : @[];
    if (segments.count == 0) return 0;
    NSURL *directory = [self jobDirectory:job[@"id"]];
    for (NSUInteger i = 0; i < segments.count; i++) {
        NSURL *file = [directory URLByAppendingPathComponent:
            [NSString stringWithFormat:@"seg-%lu.part", (unsigned long)i]];
        total += [self fileSizeAtURL:file];
    }
    return total;
}

- (long long)downloadedBytesForJob:(NSDictionary *)job {
    if ([self isOnEngineQueue]) return [self downloadedBytesOnDiskForJob:job];
    NSDictionary *metrics = [self publishedMetricsForJobID:job[@"id"]];
    if (metrics != nil) return [metrics[@"bytes"] longLongValue];
    // 快照里没有（刚删/未知任务）：已完成按总大小，其余 0，
    // 不为一个查不到的任务去同步等队列或扫文件。
    return [job[@"state"] isEqualToString:@"completed"]
        ? [job[@"totalBytes"] longLongValue] : 0;
}

- (double)progressForJob:(NSDictionary *)job {
    if (![self isOnEngineQueue]) {
        NSDictionary *metrics = [self publishedMetricsForJobID:job[@"id"]];
        if (metrics != nil) return [metrics[@"progress"] doubleValue];
        return [job[@"state"] isEqualToString:@"completed"] ? 1.0 : 0.0;
    }
    long long total = [job[@"totalBytes"] longLongValue];
    if (total <= 0) return [job[@"state"] isEqualToString:@"completed"] ? 1.0 : 0.0;
    return MIN(1.0, MAX(0.0, (double)[self downloadedBytesOnDiskForJob:job] / (double)total));
}

- (double)speedForJob:(NSDictionary *)job {
    if (![self isOnEngineQueue]) {
        return [[self publishedMetricsForJobID:job[@"id"]][@"speed"] doubleValue];
    }
    NSDictionary *sample = _speedSamples[job[@"id"] ?: @""];
    return [sample[@"speed"] doubleValue];
}

- (NSDictionary *)activeJobForBundleID:(NSString *)bundleID version:(NSString *)version {
    // 每格卡片都调：队列外读快照，绝不同步等引擎队列。
    NSArray *jobs = [self isOnEngineQueue] ? _jobs : [self publishedJobs];
    for (NSDictionary *job in jobs) {
        if (![job[@"bundleIdentifier"] isEqualToString:bundleID]) continue;
        if (version.length > 0 && ![job[@"version"] isEqualToString:version]) continue;
        NSString *state = job[@"state"];
        if ([state isEqualToString:@"downloading"] || [state isEqualToString:@"preparing"] ||
            [state isEqualToString:@"queued"] || [state isEqualToString:@"paused"] ||
            ([state isEqualToString:@"completed"] &&
             ([job[@"dispatchState"] isEqualToString:@"waitingResult"] ||
              [job[@"dispatchState"] isEqualToString:@"deferred"] ||
              [job[@"dispatchState"] isEqualToString:@"pausedDispatch"]))) {
            return job;
        }
    }
    return nil;
}


- (NSMutableDictionary *)enqueueJob:(NSDictionary *)jobInfo {
    if (dispatch_get_specific(LCNPSBEngineQueueKey) == NULL) {
        __block NSString *enqueuedID = nil;
        dispatch_sync(_queue, ^{
            enqueuedID = [self enqueueJob:jobInfo][@"id"];
        });
        // 回快照拷贝：调用方只读 id/state，不拿真 job 在主线程
        // 与引擎队列并发读同一可变字典。
        return [self jobWithID:enqueuedID];
    }
    NSString *bundleID = LCNPSBString(jobInfo[@"bundleIdentifier"]) ?: @"";
    NSString *version = LCNPSBString(jobInfo[@"version"]) ?: @"";
    if (LCNPSBBool(jobInfo[@"isLocalFile"], NO) &&
        bundleID.length > 0) {
        // 手动导入重复包判重：同包同版（build 都带时也要同）的
        // 旧本地导入记录已装完/失败/未派发时不再留一行，新导入
        // 直接顶替旧记录派发，下载页只剩一行。还在等待确认/
        // 排队派发的旧任务不删，走下方 active 合并，不重复派发。
        // 查不到版本（APK/查包失败）时按文件名+大小判重。
        NSString *build = LCNPSBString(jobInfo[@"build"]) ?: @"";
        NSMutableArray *stale = [NSMutableArray array];
        for (NSMutableDictionary *old in _jobs) {
            if (!LCNPSBBool(old[@"isLocalFile"], NO)) continue;
            if ([old[@"id"] isEqualToString:jobInfo[@"id"]]) continue;
            if (![old[@"bundleIdentifier"] isEqualToString:bundleID]) {
                continue;
            }
            if (version.length > 0) {
                if (![old[@"version"] isEqualToString:version]) continue;
                NSString *oldBuild = LCNPSBString(old[@"build"]) ?: @"";
                if (build.length > 0 && oldBuild.length > 0 &&
                    ![oldBuild isEqualToString:build]) {
                    continue;
                }
            } else if (![old[@"fileName"]
                           isEqualToString:jobInfo[@"fileName"]] ||
                       [old[@"totalBytes"] longLongValue] !=
                           [jobInfo[@"totalBytes"] longLongValue]) {
                continue;
            }
            if (![self jobIsClearableFinished:old]) continue;
            [stale addObject:old];
        }
        for (NSMutableDictionary *old in stale) {
            [_jobs removeObject:old];
            [[NSFileManager defaultManager]
                removeItemAtURL:[self jobDirectory:old[@"id"]]
                          error:NULL];
        }
        if (stale.count > 0) [self saveJobs];
    }
    NSDictionary *active = [self activeJobForBundleID:bundleID version:version];
    // 同源包名+版本但覆盖目标不同（同包名多份不同文件夹）是
    // 两份更新，不能合并进同一任务，否则后一份 target 被吞、
    // 派发覆盖错拷贝或装成第二份。目标都带且不一致就另建任务。
    // 同文件夹即同一份拷贝：旧任务 target 是签名改过的
    // bundleId、新入队优先 originalBundleId 时包名不同
    // 不是冲突，合并并把 target 更新成原包名（见下方补齐）；
    // 文件夹不同、或无文件夹可核时包名不同才是真冲突。
    BOOL sameTargetFolder =
        LCNPSBString(active[@"targetFolderName"]).length > 0 &&
        [active[@"targetFolderName"]
            isEqualToString:jobInfo[@"targetFolderName"]];
    BOOL targetConflict = active != nil &&
        ((LCNPSBString(active[@"targetFolderName"]).length > 0 &&
          LCNPSBString(jobInfo[@"targetFolderName"]).length > 0 &&
          ![active[@"targetFolderName"]
              isEqualToString:jobInfo[@"targetFolderName"]]) ||
         (!sameTargetFolder &&
          LCNPSBString(active[@"targetBundleIdentifier"]).length > 0 &&
          LCNPSBString(jobInfo[@"targetBundleIdentifier"]).length > 0 &&
          ![active[@"targetBundleIdentifier"]
              isEqualToString:jobInfo[@"targetBundleIdentifier"]]));
    if (active != nil && !targetConflict) {
        // 已有同应用任务不能直接返回了事：已暂停/失败要点安装就续传，
        // 排队中要优先并重新泵队列，否则点了像没反应。
        NSMutableDictionary *existing = (NSMutableDictionary *)active;
        if ([_mergingJobIDs containsObject:existing[@"id"] ?: @""] &&
            (LCNPSBBool(existing[@"cancelAfterMerge"], NO) ||
             LCNPSBBool(existing[@"pauseAfterMerge"], NO))) {
            // 合并中刚取消/暂停又点安装：以最新点击为准，
            // 撤销暂存动作，不然合并完任务被删、这次安装白点。
            [existing removeObjectForKey:@"cancelAfterMerge"];
            [existing removeObjectForKey:@"cancelDeleteFiles"];
            [existing removeObjectForKey:@"pauseAfterMerge"];
            [self saveJobs];
        }
        // 旧任务没带原包名/文件夹时补上，派发仍直接覆盖不弹
        // 选择，派发/对账按文件夹精确选那份拷贝。
        BOOL targetSupplemented = NO;
        if (LCNPSBString(jobInfo[@"targetBundleIdentifier"]).length > 0) {
            existing[@"targetBundleIdentifier"] =
                jobInfo[@"targetBundleIdentifier"];
            targetSupplemented = YES;
        }
        if (LCNPSBString(jobInfo[@"targetFolderName"]).length > 0) {
            existing[@"targetFolderName"] = jobInfo[@"targetFolderName"];
            targetSupplemented = YES;
        }
        if (targetSupplemented) [self saveJobs];
        NSString *state = existing[@"state"];
        if ([state isEqualToString:@"completed"]) {
            if ([existing[@"dispatchState"]
                    isEqualToString:@"pausedDispatch"] &&
                LCNPSBBool(jobInfo[@"userInitiated"], NO)) {
                // 用户明确点更新合并进已暂停派发任务：标记恢复，
                // queueDispatch 见标记放行（自动回调不擅自续派）。
                existing[@"dispatchResumeOnQueue"] = @YES;
                [self saveJobs];
            }
            // 已下载完的旧任务被单行更新合并进来：必须触发派发，
            // 只 pumpQueue（下载队列）会停在 deferred 显示等待安装
            // 没反应、不覆盖、不进最近更新。queueDispatch 自带
            // waiting/succeeded 守卫，不会重复派发。
            if (self.onJobCompleted != nil) {
                self.onJobCompleted([existing copy]);
            }
        } else if ([state isEqualToString:@"paused"] ||
            [state isEqualToString:@"failed"]) {
            [self resumeJob:existing];
        } else if ([state isEqualToString:@"queued"]) {
            [self prioritizeJob:existing];
        } else {
            [self pumpQueue];
            LCNPSBPostChanged();
        }
        return existing;
    }
    NSMutableDictionary *job = [jobInfo mutableCopy];
    if (LCNPSBString(job[@"id"]).length == 0) job[@"id"] = [NSUUID UUID].UUIDString;
    if (job[@"state"] == nil) job[@"state"] = @"queued";
    if (job[@"dispatchState"] == nil) job[@"dispatchState"] = @"notDispatched";
    if (job[@"createdAt"] == nil) job[@"createdAt"] = @([NSDate date].timeIntervalSince1970);
    if (job[@"segments"] == nil) job[@"segments"] = @[];
    if (LCNPSBBool(jobInfo[@"userInitiated"], NO)) {
        job[@"priorityAt"] = @([NSDate date].timeIntervalSince1970);
    }
    [job removeObjectForKey:@"userInitiated"];
    job[@"stateChangedAt"] = @([NSDate date].timeIntervalSince1970);
    [_jobs insertObject:job atIndex:0];
    [self saveJobs];
    LCNPSBPostChanged();
    [self pumpQueue];
    return job;
}

// 真正在跑才占并发位：downloading 却没有活任务、preparing 探活
// 超时（探活请求 45 秒超时）的僵尸任务不占位，新点安装能立刻开始。
- (BOOL)jobIsLiveActive:(NSDictionary *)job {
    // 合并中的任务不再占下载并发位：合并走独立队列，
    // 下一个任务可以立刻开下，不等整包合并+查包。
    if ([_mergingJobIDs containsObject:job[@"id"] ?: @""]) return NO;
    NSString *state = job[@"state"];
    NSTimeInterval age = [NSDate date].timeIntervalSince1970 -
        [job[@"stateChangedAt"] doubleValue];
    if ([state isEqualToString:@"downloading"]) {
        return [_tasks[job[@"id"]] count] > 0 || age < 10.0;
    }
    if ([state isEqualToString:@"preparing"]) {
        return [job[@"stateChangedAt"] doubleValue] <= 0 || age < 30.0;
    }
    return NO;
}

- (NSUInteger)activeDownloadCount {
    if (![self isOnEngineQueue]) {
        @synchronized (self) { return _publishedActiveCount; }
    }
    NSUInteger count = 0;
    for (NSDictionary *job in _jobs) {
        if ([self jobIsLiveActive:job]) count++;
    }
    return count;
}

// 把僵尸任务重新排队（保留已下分段续传），避免永久占位/假进度。
- (void)reviveZombieJobs {
    BOOL changed = NO;
    for (NSMutableDictionary *job in _jobs) {
        // 合并中不是僵尸：没活任务但合并队列在干活，
        // 误判重排会让分段写入与合并读同一批文件打架。
        if ([_mergingJobIDs containsObject:job[@"id"] ?: @""]) continue;
        NSString *state = job[@"state"];
        if (![state isEqualToString:@"downloading"] &&
            ![state isEqualToString:@"preparing"]) continue;
        if ([self jobIsLiveActive:job]) continue;
        for (NSURLSessionDataTask *task in _tasks[job[@"id"]] ?: @[]) [task cancel];
        [_tasks removeObjectForKey:job[@"id"]];
        job[@"state"] = @"queued";
        job[@"stateChangedAt"] = @([NSDate date].timeIntervalSince1970);
        [job removeObjectForKey:@"errorMessage"];
        changed = YES;
    }
    if (changed) {
        [self saveJobs];
        LCNPSBPostChanged();
    }
}

- (void)pumpQueue {
    if (dispatch_get_specific(LCNPSBEngineQueueKey) == NULL) {
        dispatch_async(_queue, ^{ [self pumpQueue]; });
        return;
    }
    [self reviveZombieJobs];
    // 多线程下载：最多 3 个任务并行（不同主机时提速），
    // 每任务 4 路分段连接起步、自适应最高 8 路；同主机最多
    // 2 个任务并行（App 并发口径不变，升路只加分段连接）。
    // 被服务器限流（429）后同主机冷却+分段逐级降到 1 路，
    // 退避保留。用户刚点的安装优先；退避中/同主机冷却中
    // 的任务先跳过，到点自动再泵，不占并发位。
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    NSTimeInterval earliestWake = 0;
    while ([self activeDownloadCount] < 3) {
        NSMutableDictionary *next = nil;
        double bestPriority = 0;
        for (NSMutableDictionary *job in [_jobs reverseObjectEnumerator]) {
            if (![job[@"state"] isEqualToString:@"queued"]) continue;
            if ([_mergingJobIDs containsObject:job[@"id"] ?: @""]) continue;
            NSTimeInterval notBefore = [job[@"retryNotBefore"] doubleValue];
            NSString *host = [self hostForJob:job];
            NSTimeInterval hostUntil = [_hostCooldownUntil[host] doubleValue];
            NSTimeInterval wake = MAX(notBefore, hostUntil);
            if (wake > now) {
                if (earliestWake == 0 || wake < earliestWake) earliestWake = wake;
                continue;
            }
            // 同主机并行上限 2：第三个同主机任务排队等，
            // 不同主机的任务可占用第 3 个并发位提速。
            if (host.length > 0) {
                NSInteger hostActive = 0;
                for (NSDictionary *other in _jobs) {
                    if ([self jobIsLiveActive:other] &&
                        [[self hostForJob:other] isEqualToString:host]) {
                        hostActive++;
                    }
                }
                if (hostActive >= 2) continue;
            }
            double priority = [job[@"priorityAt"] doubleValue];
            if (next == nil || priority > bestPriority) {
                next = job;
                bestPriority = priority;
            }
        }
        if (next == nil) break;
        [next removeObjectForKey:@"retryNotBefore"];
        [next removeObjectForKey:@"autoRetryNotBefore"];
        if ([[next[@"errorMessage"] description] hasPrefix:@"服务器限流"] ||
            [[next[@"errorMessage"] description] containsString:@"自动重试"]) {
            [next removeObjectForKey:@"errorMessage"];
        }
        [self startJob:next];
    }
    if (earliestWake > now) [self schedulePumpAfter:earliestWake - now + 0.05];
}

- (void)updateJob:(NSDictionary *)job values:(NSDictionary *)values {
    if (dispatch_get_specific(LCNPSBEngineQueueKey) == NULL) {
        dispatch_sync(_queue, ^{ [self updateJob:job values:values]; });
        return;
    }
    NSMutableDictionary *target = [self jobWithID:job[@"id"]];
    if (target == nil) return;
    for (NSString *key in values) {
        id value = values[key];
        if (value == [NSNull null]) [target removeObjectForKey:key];
        else target[key] = value;
    }
    [self saveJobs];
    LCNPSBPostChanged();
}


// GitHub 加速：github/raw 下载先走代理（远程镜像列表+内置
// 兜底、测速排序），失败或过慢逐个轮换，最后直连原址；
// 已下分段保留、探活核总大小/ETag 后断点续传，只补缺口。
- (NSArray<NSString *> *)mirrorCandidateURLStringsForJob:(NSDictionary *)job {
    // GitHub 加速计划快照：任务开下时定下代理顺序（当前/测速
    // 排序，封顶 12 个）+ 直连最后，下载中途改设置不影响已
    // 开始的任务。无快照（旧任务）现算一份。只对 github.com /
    // raw.githubusercontent.com 生效，加速关或非 GitHub 地址
    // 返回空、直连原址。
    id plan = job[@"proxyPlan"];
    if ([plan isKindOfClass:[NSArray class]] &&
        [(NSArray *)plan count] > 0) {
        return plan;
    }
    return LCNPGitHubProxyCandidateURLs(
        LCNPSBString(job[@"urlString"]) ?: @"");
}

/// 失败换镜像：还有候选就排队重试并返回 YES。reason 是给
/// 用户看的失败原因（超时/HTTP 码），拼进提示说明正在换镜像、
/// 已下进度保留。候选试完返回 NO，调用方标失败。
- (BOOL)tryNextMirrorForJob:(NSMutableDictionary *)job
                     reason:(NSString *)reason {
    if (job == nil) return NO;
    if ([_mergingJobIDs containsObject:job[@"id"] ?: @""]) return NO;
    NSString *state = job[@"state"];
    if ([state isEqualToString:@"paused"] ||
        [state isEqualToString:@"completed"]) return NO;
    NSArray<NSString *> *candidates =
        [self mirrorCandidateURLStringsForJob:job];
    NSInteger index = [job[@"mirrorIndex"] integerValue];
    if (index < 0) index = 0;
    if (index >= (NSInteger)candidates.count) return NO;
    NSString *jobID = job[@"id"];
    [self bumpGenerationForJob:job];
    for (NSURLSessionDataTask *task in _tasks[jobID] ?: @[]) [task cancel];
    [_tasks removeObjectForKey:jobID];
    [self closeSegmentHandlesForJobID:jobID];
    job[@"mirrorIndex"] = @(index + 1);
    job[@"mirrorURLString"] = candidates[index];
    [job removeObjectForKey:@"finalURLString"];
    [job removeObjectForKey:@"finalURLFallbackUsed"];
    [job removeObjectForKey:@"segmentRetryNotBefore"];
    [job removeObjectForKey:@"retryNotBefore"];
    job[@"retryCount"] = @0;
    job[@"needsProbe"] = @YES;
    job[@"state"] = @"queued";
    job[@"stateChangedAt"] = @([NSDate date].timeIntervalSince1970);
    job[@"errorMessage"] = [NSString stringWithFormat:
        @"%@，正在换代理重试（已下进度保留，断点续传）",
        reason.length > 0 ? reason : @"下载失败"];
    [self saveJobs];
    LCNPSBPostChanged();
    [self pumpQueue];
    return YES;
}

- (NSString *)downloadFailureReasonForError:(NSError *)error
                                     status:(NSInteger)status {
    if (error != nil && error.code == NSURLErrorTimedOut) {
        return @"连接超时（网络无响应）";
    }
    if (status > 0) {
        return [NSString stringWithFormat:@"下载失败（HTTP %ld）",
            (long)status];
    }
    return error.localizedDescription ?: @"下载失败";
}

- (void)startJob:(NSMutableDictionary *)job {
    if (LCNPSBBool(job[@"isLocalFile"], NO)) {
        job[@"state"] = @"completed";
        job[@"finishedAt"] = @([NSDate date].timeIntervalSince1970);
        [self saveJobs];
        LCNPSBPostChanged();
        if (self.onJobCompleted != nil) self.onJobCompleted([job copy]);
        [self pumpQueue];
        return;
    }
    // GitHub 加速：新开下（无当前代理）先定计划快照，首选
    // 当前代理开下；续传/换代理后 mirrorURLString 已有值，
    // 不重排。远程列表顺带后台刷新（4 小时内不重复拉）。
    if (LCNPSBString(job[@"mirrorURLString"]).length == 0 &&
        job[@"mirrorIndex"] == nil) {
        NSArray<NSString *> *plan =
            [self mirrorCandidateURLStringsForJob:job];
        if (plan.count > 0) {
            job[@"proxyPlan"] = plan;
            job[@"mirrorURLString"] = plan.firstObject;
            job[@"mirrorIndex"] = @1;
            LCNPGitHubProxyRefreshList(NO, nil);
        }
    }
    NSURL *url = [NSURL URLWithString:
        LCNPSBString(job[@"mirrorURLString"]) ?:
        LCNPSBString(job[@"urlString"]) ?: @""];
    if (url == nil || url.host.length == 0) {
        job[@"state"] = @"failed";
        job[@"errorMessage"] = @"下载地址无效";
        [self saveJobs];
        LCNPSBPostChanged();
        [self pumpQueue];
        return;
    }
    job[@"state"] = @"preparing";
    job[@"stateChangedAt"] = @([NSDate date].timeIntervalSince1970);
    // 换代理重试的提示留着，用户知道为什么还停在 0%；
    // 普通开始清掉旧错误。
    if (![[job[@"errorMessage"] description] containsString:@"换代理"]) {
        [job removeObjectForKey:@"errorMessage"];
    }
    [self saveJobs];
    LCNPSBPostChanged();
    NSString *jobID = job[@"id"];
    // 先探活：Range 0-0 拿到总大小、是否支持分段、最终地址与校验头。
    // 已有分段进度且总大小已知时直接续传，不重复探活拖慢恢复；
    // 签名直链过期回退时 needsProbe 置位，强制回原地址重新探活。
    if (!LCNPSBBool(job[@"needsProbe"], NO) &&
        [job[@"totalBytes"] longLongValue] > 0 &&
        [job[@"segments"] isKindOfClass:[NSArray class]] &&
        [job[@"segments"] count] > 0) {
        [self beginSegmentsForJob:job];
        return;
    }
    [job removeObjectForKey:@"needsProbe"];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.timeoutInterval = 20.0;
    [request setValue:@"bytes=0-0" forHTTPHeaderField:@"Range"];
    NSString *validator = LCNPSBString(job[@"etag"]) ?:
        LCNPSBString(job[@"lastModified"]);
    if (validator.length > 0) {
        [request setValue:validator forHTTPHeaderField:@"If-Range"];
    }
    [request setValue:@"LC-iOSNative/1 SourceBox" forHTTPHeaderField:@"User-Agent"];
    // 探活走本引擎 delegate：收到响应头立刻取消，不把不支持 Range
    // 时服务器回的整包 IPA 下载进内存（见 didReceiveResponse 的
    // probe 分支与 finishProbeForJobID）。
    NSURLSessionDataTask *probe = [_session dataTaskWithRequest:request];
    probe.taskDescription = [NSString stringWithFormat:@"%@|probe|%ld",
        jobID, (long)[job[@"generation"] integerValue]];
    if (_tasks[jobID] == nil) _tasks[jobID] = [NSMutableArray array];
    [_tasks[jobID] addObject:probe];
    [probe resume];
}

// 探活响应头处理（引擎队列）：总大小/最终地址/校验头落盘后开分段。
// 已有分段进度时若总大小或 ETag 变了，说明文件已换版，旧分段
// 不能再混拼：清掉分段重下。
- (void)finishProbeForJobID:(NSString *)jobID
                     status:(NSInteger)status
                    headers:(NSDictionary *)headers
                   finalURL:(NSURL *)finalURL
           expectedLength:(long long)expectedLength
                      error:(NSError *)error
                  retryAfter:(NSTimeInterval)retryAfter {
    NSMutableDictionary *target = [self jobWithID:jobID];
    if (target == nil || ![target[@"state"] isEqualToString:@"preparing"]) return;
    if (status == 429) {
        [self handleRateLimitForJob:target retryAfter:retryAfter];
        return;
    }
    if (error != nil || (status != 206 && status != 200)) {
        NSString *reason = [self downloadFailureReasonForError:error
                                                        status:status];
        if ([self tryNextMirrorForJob:target reason:reason]) return;
        if ([self scheduleAutoRetryForJob:target reason:reason]) return;
        target[@"state"] = @"failed";
        target[@"errorMessage"] = [NSString stringWithFormat:
            @"%@。已下进度保留，点重试可断点续传；仍失败可开魔法或换网络再试",
            reason];
        [self saveJobs];
        LCNPSBPostChanged();
        [self pumpQueue];
        return;
    }
    long long total = 0;
    BOOL acceptsRanges = status == 206;
    NSString *contentRange = headers[@"Content-Range"];
    if (contentRange.length > 0) {
        NSArray<NSString *> *parts = [contentRange componentsSeparatedByString:@"/"];
        if (parts.count == 2) total = [parts.lastObject longLongValue];
    }
    if (total <= 0 && expectedLength > 0 && status == 200) {
        total = expectedLength;
    }
    NSString *etag = headers[@"ETag"];
    NSString *modified = headers[@"Last-Modified"];
    long long oldTotal = [target[@"totalBytes"] longLongValue];
    NSString *oldETag = LCNPSBString(target[@"etag"]);
    BOOL hasSegments = [target[@"segments"] isKindOfClass:[NSArray class]] &&
        [target[@"segments"] count] > 0;
    BOOL fileChanged = hasSegments &&
        ((oldTotal > 0 && total > 0 && oldTotal != total) ||
         (oldETag.length > 0 && etag.length > 0 &&
          ![oldETag isEqualToString:etag]));
    if (fileChanged) {
        NSURL *directory = [self jobDirectory:jobID];
        for (NSUInteger i = 0; i < [target[@"segments"] count]; i++) {
            [[NSFileManager defaultManager] removeItemAtURL:
                [directory URLByAppendingPathComponent:
                    [NSString stringWithFormat:@"seg-%lu.part", (unsigned long)i]]
                error:NULL];
        }
        target[@"segments"] = @[];
        [target removeObjectForKey:@"totalBytes"];
    }
    if (finalURL != nil) target[@"finalURLString"] = finalURL.absoluteString;
    if (etag.length > 0) target[@"etag"] = etag;
    if (modified.length > 0) target[@"lastModified"] = modified;
    if (total > 0) target[@"totalBytes"] = @(total);
    target[@"acceptsRanges"] = @(acceptsRanges);
    [self planSegmentsForJob:target total:total acceptsRanges:acceptsRanges];
    [self saveJobs];
    [self beginSegmentsForJob:target];
}

- (void)planSegmentsForJob:(NSMutableDictionary *)job
                     total:(long long)total
            acceptsRanges:(BOOL)acceptsRanges {
    if ([job[@"segments"] isKindOfClass:[NSArray class]] &&
        [job[@"segments"] count] > 0) return;
    NSMutableArray *segments = [NSMutableArray array];
    if (total <= 0 || !acceptsRanges) {
        [segments addObject:@{@"start": @0, @"end": @-1}];
    } else {
        // 约 4MB 一段、最多拆 8 段（≤16MB 仍 ≤4 段，小文件
        // 不无谓多开）；同时开几路由 segmentConcurrency 控制
        // （4 路起步，自适应有收益升 6/8，限流后降到 2/1，
        // 未开的分段排队等空位，慢段尾巴靠抢活再拆）。
        long long segmentSize = 4LL * 1024 * 1024;
        NSInteger count = (NSInteger)MIN(8, MAX(1, (total + segmentSize - 1) / segmentSize));
        long long each = (total + count - 1) / count;
        for (NSInteger i = 0; i < count; i++) {
            long long start = i * each;
            long long end = MIN(total - 1, start + each - 1);
            if (start > end) break;
            [segments addObject:@{@"start": @(start), @"end": @(end)}];
        }
    }
    job[@"segments"] = segments;
}

- (BOOL)segmentCompleteForJob:(NSDictionary *)job index:(NSUInteger)index {
    NSArray *segments = job[@"segments"];
    if (index >= segments.count) return YES;
    NSDictionary *segment = segments[index];
    long long start = [segment[@"start"] longLongValue];
    long long end = [segment[@"end"] longLongValue];
    if (end < start) return NO;
    NSURL *file = [[self jobDirectory:job[@"id"]] URLByAppendingPathComponent:
        [NSString stringWithFormat:@"seg-%lu.part", (unsigned long)index]];
    return [self fileSizeAtURL:file] == end - start + 1;
}

- (void)beginSegmentsForJob:(NSMutableDictionary *)job {
    NSString *jobID = job[@"id"];
    NSURL *url = [NSURL URLWithString:
        LCNPSBString(job[@"finalURLString"]) ?:
        LCNPSBString(job[@"mirrorURLString"]) ?:
        LCNPSBString(job[@"urlString"]) ?: @""];
    if (url == nil) {
        job[@"state"] = @"failed";
        job[@"errorMessage"] = @"下载地址无效";
        [self saveJobs];
        LCNPSBPostChanged();
        [self pumpQueue];
        return;
    }
    job[@"state"] = @"downloading";
    job[@"stateChangedAt"] = @([NSDate date].timeIntervalSince1970);
    // 升上去的路数只在本轮下载内有效：重新开下（暂停续传/
    // 重启恢复/手动重试）回到 4 路重新测速升路；限流降下来
    // 的低路数（<4）原样保留，不冲服务器。
    if ([job[@"segmentConcurrency"] integerValue] > 4) {
        job[@"segmentConcurrency"] = @4;
    }
    [_adaptiveState removeObjectForKey:jobID ?: @""];
    if (_tasks[jobID] == nil) _tasks[jobID] = [NSMutableArray array];
    _speedSamples[jobID] = [@{@"bytes": @([self downloadedBytesForJob:job]),
                                @"time": @([NSDate date].timeIntervalSince1970),
                                @"speed": @0} mutableCopy];
    [self saveJobs];
    LCNPSBPostChanged();
    [self scheduleSegmentsForJob:job];
}

// 自适应加路（引擎队列，didReceiveData 测速采样时调）：
// 4 路起步，槽位全满、无 429、剩余量与剩余时间都够大时，
// 在当前路数稳定测速约 4 秒后试升一档（4→6→8）；升路后
// 再测约 4 秒，吞吐没涨够 15% 就不再升（源/节点已到顶，
// 多开连接只添限流风险）。吃过 429 的任务（segmentRateLimited）
// 与同主机已被限流降路的任务永不升路；单流/小文件/快下完
// 不升。升路只是放开排队分段，App 并发口径不变。
- (void)maybeAdaptConcurrencyForJob:(NSMutableDictionary *)job
                                now:(NSTimeInterval)now
                              bytes:(long long)bytes
                              speed:(double)speed {
    if (job == nil || ![job[@"state"] isEqualToString:@"downloading"]) return;
    if (!LCNPSBBool(job[@"acceptsRanges"], NO)) return;
    if (LCNPSBBool(job[@"segmentRateLimited"], NO)) return;
    NSInteger limit = [self segmentConcurrencyForJob:job];
    if (limit < 4 || limit >= 8) return;
    NSArray *segments = job[@"segments"];
    if (![segments isKindOfClass:[NSArray class]] ||
        (NSInteger)segments.count <= limit) return;
    long long total = [job[@"totalBytes"] longLongValue];
    if (total < 16LL * 1024 * 1024) return;
    long long remaining = total - bytes;
    if (remaining < 8LL * 1024 * 1024) return;
    if (speed <= 0 || (double)remaining / speed < 12.0) return;
    // 槽位没满说明瓶颈不在路数（排队段还没开/在退避），不升。
    if ((NSInteger)[_tasks[job[@"id"]] count] < limit) return;
    NSInteger hostLimit = [_hostConcurrencyLimit[[self hostForJob:job]] integerValue];
    if (hostLimit > 0 && hostLimit <= limit) return;
    NSString *jobID = job[@"id"] ?: @"";
    NSMutableDictionary *state = _adaptiveState[jobID];
    if (state == nil) {
        state = [@{@"since": @(now), @"ema": @(speed),
                   @"baseline": @0, @"evaluated": @YES,
                   @"noGain": @NO, @"lastSeen": @(now)} mutableCopy];
        _adaptiveState[jobID] = state;
        return;
    }
    // 采样断档（暂停/退避/条件曾不满足）后旧基线作废，
    // 重新稳定测速约 4 秒再判，不拿旧速度误升路。
    if (now - [state[@"lastSeen"] doubleValue] > 3.0) {
        state[@"since"] = @(now);
        state[@"ema"] = @(speed);
        state[@"baseline"] = @0;
        state[@"evaluated"] = @YES;
    }
    state[@"lastSeen"] = @(now);
    double ema = [state[@"ema"] doubleValue];
    ema = ema > 0 ? ema * 0.5 + speed * 0.5 : speed;
    state[@"ema"] = @(ema);
    if (now - [state[@"since"] doubleValue] < 4.0) return;
    double baseline = [state[@"baseline"] doubleValue];
    if (baseline > 0 && !LCNPSBBool(state[@"evaluated"], NO)) {
        state[@"evaluated"] = @YES;
        if (ema < baseline * 1.15) {
            // 上次升路没换来吞吐：到顶了，停在当前路数。
            state[@"noGain"] = @YES;
            return;
        }
    }
    if (LCNPSBBool(state[@"noGain"], NO)) return;
    NSInteger next = limit < 6 ? 6 : 8;
    state[@"baseline"] = @(ema);
    state[@"since"] = @(now);
    state[@"evaluated"] = @NO;
    job[@"segmentConcurrency"] = @(next);
    [self saveJobs];
    [self scheduleSegmentsForJob:job];
}

// 慢段抢活（引擎队列）：有空连接位、却没有排队分段可开时，
// 把剩余量最大的在下分段从中间拆开，空位接管后半段，尾巴
// 不再被一段慢连接拖住。拆分只动未下部分：原段文件已写
// 前缀原样保留、段尾收到拆分点，新段从拆分点下到原段尾；
// 两段范围不重叠不缺口，合并按段起排序拼（见 performMerge）。
// 原连接取消并以 epoch 区分，迟到数据/完成回调丢弃防串写。
// 门槛：整包 ≥16MB、被拆段剩余 ≥4MB、总段数 <16，防小文件
// 与无限碎片化；连接总数仍受当前路数上限管，不额外冲源。
- (BOOL)stealSlowSegmentForJob:(NSMutableDictionary *)job
                         limit:(NSInteger)limit {
    if (job == nil || ![job[@"state"] isEqualToString:@"downloading"]) return NO;
    if (!LCNPSBBool(job[@"acceptsRanges"], NO)) return NO;
    long long total = [job[@"totalBytes"] longLongValue];
    if (total < 16LL * 1024 * 1024) return NO;
    NSArray *segments = job[@"segments"];
    if (![segments isKindOfClass:[NSArray class]] ||
        segments.count == 0 || segments.count >= 16) return NO;
    NSString *jobID = job[@"id"];
    NSMutableArray<NSURLSessionDataTask *> *tasks = _tasks[jobID];
    if (tasks.count == 0 || (NSInteger)tasks.count >= limit) return NO;
    NSMutableSet<NSNumber *> *activeIndexes = [NSMutableSet set];
    for (NSURLSessionDataTask *task in tasks) {
        NSArray<NSString *> *parts =
            [task.taskDescription componentsSeparatedByString:@"|"];
        if (parts.count >= 2) [activeIndexes addObject:@(parts[1].integerValue)];
    }
    NSURL *directory = [self jobDirectory:jobID];
    NSInteger bestIndex = -1;
    long long bestRemaining = 0;
    long long bestWritten = 0;
    for (NSUInteger i = 0; i < segments.count; i++) {
        if ([self segmentCompleteForJob:job index:i]) continue;
        // 还有排队段没开就先开排队段，不拆在下的。
        if (![activeIndexes containsObject:@(i)]) return NO;
        NSDictionary *segment = segments[i];
        long long start = [segment[@"start"] longLongValue];
        long long end = [segment[@"end"] longLongValue];
        if (end < start) return NO;
        NSURL *file = [directory URLByAppendingPathComponent:
            [NSString stringWithFormat:@"seg-%lu.part", (unsigned long)i]];
        long long written = [self fileSizeAtURL:file];
        long long remaining = end - (start + written) + 1;
        if (remaining > bestRemaining) {
            bestRemaining = remaining;
            bestIndex = (NSInteger)i;
            bestWritten = written;
        }
    }
    if (bestIndex < 0 || bestRemaining < 4LL * 1024 * 1024) return NO;
    NSDictionary *segment = segments[bestIndex];
    long long start = [segment[@"start"] longLongValue];
    long long end = [segment[@"end"] longLongValue];
    long long splitPoint = start + bestWritten + bestRemaining / 2;
    if (splitPoint <= start + bestWritten || splitPoint > end) return NO;
    // 先摘掉并取消原连接、关写句柄，再改段表落盘；旧连接
    // 迟到回调靠 epoch 不符被丢弃，不会写进新段范围。
    for (NSURLSessionDataTask *task in [tasks copy]) {
        NSArray<NSString *> *parts =
            [task.taskDescription componentsSeparatedByString:@"|"];
        if (parts.count >= 2 && parts[1].integerValue == bestIndex) {
            [tasks removeObject:task];
            [task cancel];
        }
    }
    NSString *handleKey =
        [NSString stringWithFormat:@"%@|%ld", jobID, (long)bestIndex];
    [_segmentHandles[handleKey] closeFile];
    [_segmentHandles removeObjectForKey:handleKey];
    NSMutableArray *updated = [segments mutableCopy];
    NSMutableDictionary *shrunk = [segment mutableCopy];
    shrunk[@"end"] = @(splitPoint - 1);
    shrunk[@"epoch"] = @([segment[@"epoch"] integerValue] + 1);
    updated[bestIndex] = shrunk;
    [updated addObject:@{@"start": @(splitPoint), @"end": @(end)}];
    job[@"segments"] = updated;
    [self saveJobs];
    return YES;
}

// 按当前并发上限开分段：4 路起步、自适应升 6/8，限流降到
// 2/1 路时其余分段排队等空位，一段完成再补下一段；空位
// 没段可补时抢活拆最慢段尾巴；1 路就是严格单流兜底。
- (void)scheduleSegmentsForJob:(NSMutableDictionary *)job {
    if (job == nil || ![job[@"state"] isEqualToString:@"downloading"]) return;
    if ([_mergingJobIDs containsObject:job[@"id"] ?: @""]) return;
    NSString *jobID = job[@"id"];
    NSTimeInterval retryAt = [job[@"segmentRetryNotBefore"] doubleValue];
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    if (retryAt > now) {
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)((retryAt - now + 0.05) * NSEC_PER_SEC)),
                       _queue, ^{
            NSMutableDictionary *target = [weakSelf jobWithID:jobID];
            if (target != nil) {
                [target removeObjectForKey:@"segmentRetryNotBefore"];
                [weakSelf scheduleSegmentsForJob:target];
            }
        });
        return;
    }
    NSURL *url = [NSURL URLWithString:
        LCNPSBString(job[@"finalURLString"]) ?:
        LCNPSBString(job[@"mirrorURLString"]) ?:
        LCNPSBString(job[@"urlString"]) ?: @""];
    if (url == nil) return;
    NSArray *segments = job[@"segments"];
    NSURL *directory = [self jobDirectory:jobID];
    NSMutableArray<NSURLSessionDataTask *> *tasks = _tasks[jobID];
    if (tasks == nil) {
        tasks = [NSMutableArray array];
        _tasks[jobID] = tasks;
    }
    NSMutableSet<NSNumber *> *activeIndexes = [NSMutableSet set];
    for (NSURLSessionDataTask *task in tasks) {
        NSArray<NSString *> *parts = [task.taskDescription componentsSeparatedByString:@"|"];
        if (parts.count >= 2) [activeIndexes addObject:@(parts[1].integerValue)];
    }
    NSInteger limit = [self segmentConcurrencyForJob:job];
    BOOL allComplete = YES;
    for (NSUInteger i = 0; i < segments.count; i++) {
        if ([self segmentCompleteForJob:job index:i]) continue;
        allComplete = NO;
        if ((NSInteger)tasks.count >= limit) continue;
        if ([activeIndexes containsObject:@(i)]) continue;
        NSDictionary *segment = segments[i];
        long long start = [segment[@"start"] longLongValue];
        long long end = [segment[@"end"] longLongValue];
        NSURL *file = [directory URLByAppendingPathComponent:
            [NSString stringWithFormat:@"seg-%lu.part", (unsigned long)i]];
        long long written = [self fileSizeAtURL:file];
        if (end >= start && written > end - start + 1) {
            // 旧版本坏包残留/服务器多给：截回段长，不把多余字节拼进整包。
            NSFileHandle *trim = [NSFileHandle fileHandleForWritingToURL:file error:NULL];
            @try { [trim truncateFileAtOffset:(unsigned long long)(end - start + 1)]; }
            @catch (NSException *exception) {}
            [trim closeFile];
            written = end - start + 1;
            continue;
        }
        NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
        request.timeoutInterval = 30.0;
        [request setValue:@"LC-iOSNative/1 SourceBox" forHTTPHeaderField:@"User-Agent"];
        if (end >= start) {
            [request setValue:[NSString stringWithFormat:@"bytes=%lld-%lld",
                start + written, end] forHTTPHeaderField:@"Range"];
        } else if (written > 0 && LCNPSBBool(job[@"acceptsRanges"], NO)) {
            [request setValue:[NSString stringWithFormat:@"bytes=%lld-", written]
                forHTTPHeaderField:@"Range"];
        } else if (written > 0) {
            // 服务器不支持断点：单流只能重下这一段，不假装续传。
            [[NSFileManager defaultManager] removeItemAtURL:file error:NULL];
            written = 0;
        }
        NSString *validator = LCNPSBString(job[@"etag"]) ?:
            LCNPSBString(job[@"lastModified"]);
        if (validator.length > 0 &&
            [request valueForHTTPHeaderField:@"Range"] != nil) {
            [request setValue:validator forHTTPHeaderField:@"If-Range"];
        }
        NSURLSessionDataTask *task = [_session dataTaskWithRequest:request];
        // 描述：jobID|分段号|开工已写|generation|段起|段止|段数|
        // 总大小|段 epoch。响应校验/generation 判定靠它，不必回
        // 引擎队列查 job；epoch 是抢活拆段后区分新旧连接的，
        // 旧连接迟到的数据/完成回调按 epoch 不符丢弃，防串写。
        task.taskDescription = [NSString stringWithFormat:
            @"%@|%lu|%lld|%ld|%lld|%lld|%lu|%lld|%ld",
            jobID, (unsigned long)i, written,
            (long)[job[@"generation"] integerValue], start, end,
            (unsigned long)segments.count,
            [job[@"totalBytes"] longLongValue],
            (long)[segment[@"epoch"] integerValue]];
        [tasks addObject:task];
        [activeIndexes addObject:@(i)];
        [task resume];
    }
    // 有空位却没排队段可开（在下段占满未完成段）：抢活拆
    // 剩余最大的慢段尾巴，拆完递归调度把两半都开起来。
    if (!allComplete && tasks.count > 0 &&
        (NSInteger)tasks.count < limit &&
        [self stealSlowSegmentForJob:job limit:limit]) {
        [self scheduleSegmentsForJob:job];
        return;
    }
    if (tasks.count == 0) {
        BOOL everyComplete = segments.count > 0;
        for (NSUInteger i = 0; i < segments.count; i++) {
            if (![self segmentCompleteForJob:job index:i]) everyComplete = NO;
        }
        if (allComplete || everyComplete) {
            [_tasks removeObjectForKey:jobID];
            [self finishJobIfComplete:job];
        }
    }
}

/// 单任务暂停体（引擎队列内，pauseJob 与批量暂停共用）：
/// 只改状态/取消连接，不 save/pump，收尾由调用方统一做。
/// 返回 YES 表示已暂停或已记合并后暂停。
- (BOOL)applyPauseToTarget:(NSMutableDictionary *)target {
    // 状态守卫：只有排队/准备/下载中能暂停。已完成（待安装/
    // 等待确认）走派发停止等待语义，暂停/失败/成功点了也不
    // 能把状态打回 paused 丢掉派发结论。
    NSString *pauseState = target[@"state"];
    if (![pauseState isEqualToString:@"queued"] &&
        ![pauseState isEqualToString:@"preparing"] &&
        ![pauseState isEqualToString:@"downloading"]) {
        return NO;
    }
    if ([_mergingJobIDs containsObject:target[@"id"] ?: @""]) {
        // 合并中暂停：先记下，合并完若还要补段就停在 paused，
        // 若已合并完成就停待安装（pausedDispatch）不自动派发，
        // 等手动点发送。不当场改状态，免得分段文件被合并
        // 队列读着又被续传写。
        target[@"pauseAfterMerge"] = @YES;
        return YES;
    }
    [self bumpGenerationForJob:target];
    target[@"state"] = @"paused";
    target[@"stateChangedAt"] = @([NSDate date].timeIntervalSince1970);
    [target removeObjectForKey:@"priorityAt"];
    [target removeObjectForKey:@"retryNotBefore"];
    [target removeObjectForKey:@"segmentRetryNotBefore"];
    // 手动暂停取消待自动重试，不许到点自己复活；继续时
    // resumeJob 重新计数。
    [target removeObjectForKey:@"autoRetryNotBefore"];
    [target removeObjectForKey:@"autoRetryCount"];
    if ([[target[@"errorMessage"] description] hasPrefix:@"服务器限流"] ||
        [[target[@"errorMessage"] description] containsString:@"自动重试"]) {
        [target removeObjectForKey:@"errorMessage"];
    }
    for (NSURLSessionDataTask *task in _tasks[target[@"id"]] ?: @[]) {
        [task cancel];
    }
    [_tasks removeObjectForKey:target[@"id"]];
    [self closeSegmentHandlesForJobID:target[@"id"]];
    return YES;
}

- (void)pauseJob:(NSDictionary *)job {
    if (dispatch_get_specific(LCNPSBEngineQueueKey) == NULL) {
        dispatch_sync(_queue, ^{ [self pauseJob:job]; });
        return;
    }
    NSMutableDictionary *target = [self jobWithID:job[@"id"]];
    if (target == nil) return;
    if (![self applyPauseToTarget:target]) return;
    [self saveJobs];
    LCNPSBPostChanged();
    // 合并中暂存暂停不 pump：任务还在合并，泵队列无事可做
    // 还可能拉起别的排队任务抢带宽（与旧行为一致）。
    if (![_mergingJobIDs containsObject:target[@"id"] ?: @""]) {
        [self pumpQueue];
    }
}

/// 原子批量暂停：全部目标先在引擎队列内一并改状态、取消
/// 连接，最后只 save/pump 一次。逐个 pauseJob 会在暂停
/// 第一个后 pump 把后面排队的可见更新拉起来下载，与
/// 「全部暂停」相悖。合并中的记 pauseAfterMerge，合并完
/// 停待安装不自动派发（见 applyMergeResult）。
- (NSArray<NSString *> *)pauseJobsWithIDs:(NSArray<NSString *> *)jobIDs {
    if (dispatch_get_specific(LCNPSBEngineQueueKey) == NULL) {
        __block NSArray<NSString *> *paused = @[];
        dispatch_sync(_queue, ^{
            paused = [self pauseJobsWithIDs:jobIDs];
        });
        return paused;
    }
    NSMutableArray<NSString *> *paused = [NSMutableArray array];
    for (NSString *jobID in jobIDs ?: @[]) {
        if ([paused containsObject:jobID]) continue;
        NSMutableDictionary *target = [self jobWithID:jobID];
        if (target == nil) continue;
        if ([self applyPauseToTarget:target]) {
            [paused addObject:jobID];
        }
    }
    if (paused.count > 0) {
        [self saveJobs];
        LCNPSBPostChanged();
        [self pumpQueue];
    }
    return [paused copy];
}

- (void)prioritizeJob:(NSDictionary *)job {
    if (dispatch_get_specific(LCNPSBEngineQueueKey) == NULL) {
        dispatch_sync(_queue, ^{ [self prioritizeJob:job]; });
        return;
    }
    NSMutableDictionary *target = [self jobWithID:job[@"id"]];
    if (target == nil) return;
    if ([_mergingJobIDs containsObject:target[@"id"] ?: @""]) return;
    target[@"priorityAt"] = @([NSDate date].timeIntervalSince1970);
    // 用户明确点安装/更新：自动重试等待中的立刻开下，
    // 不必等退避到点（轮数保留，失败仍按剩余轮数退避）。
    if ([target[@"autoRetryNotBefore"] doubleValue] > 0) {
        [target removeObjectForKey:@"autoRetryNotBefore"];
        [target removeObjectForKey:@"retryNotBefore"];
        if ([[target[@"errorMessage"] description]
                containsString:@"自动重试"]) {
            [target removeObjectForKey:@"errorMessage"];
        }
    }
    [self saveJobs];
    LCNPSBPostChanged();
    [self pumpQueue];
}

- (void)resumeJob:(NSDictionary *)job {
    if (dispatch_get_specific(LCNPSBEngineQueueKey) == NULL) {
        dispatch_sync(_queue, ^{ [self resumeJob:job]; });
        return;
    }
    NSMutableDictionary *target = [self jobWithID:job[@"id"]];
    if (target == nil) return;
    if ([_mergingJobIDs containsObject:target[@"id"] ?: @""]) {
        // 正在合并收尾，继续/重试都无事可做，合并完自会派发
        // 或重新排队；当场重排会与合并抢分段文件。合并中先
        // 暂停/取消又点继续的，以最新点击为准撤销暂存动作，
        // 不然合并完停待安装/被删，这次继续白点。
        if (LCNPSBBool(target[@"pauseAfterMerge"], NO) ||
            LCNPSBBool(target[@"cancelAfterMerge"], NO)) {
            [target removeObjectForKey:@"pauseAfterMerge"];
            [target removeObjectForKey:@"cancelAfterMerge"];
            [target removeObjectForKey:@"cancelDeleteFiles"];
            [self saveJobs];
        }
        LCNPSBPostChanged();
        return;
    }
    if ([target[@"state"] isEqualToString:@"completed"]) {
        if (self.onJobCompleted != nil) self.onJobCompleted([target copy]);
        return;
    }
    if ([self jobIsLiveActive:target]) {
        LCNPSBPostChanged();
        return;
    }
    // 已暂停/失败/排队/僵尸：重新排队并优先，立刻泵队列开始下载。
    target[@"state"] = @"queued";
    target[@"stateChangedAt"] = @([NSDate date].timeIntervalSince1970);
    target[@"priorityAt"] = @([NSDate date].timeIntervalSince1970);
    // 手动重试重新计数（并发保持已降下来的路数，不再冲限流）。
    [self bumpGenerationForJob:target];
    target[@"retryCount"] = @0;
    target[@"rateLimitCount"] = @0;
    target[@"totalRetryCount"] = @0;
    target[@"autoRetryCount"] = @0;
    [target removeObjectForKey:@"autoRetryNotBefore"];
    [target removeObjectForKey:@"finalURLFallbackUsed"];
    [target removeObjectForKey:@"mirrorIndex"];
    [target removeObjectForKey:@"mirrorURLString"];
    [target removeObjectForKey:@"proxyPlan"];
    [target removeObjectForKey:@"retryProgressBytes"];
    [target removeObjectForKey:@"retryNotBefore"];
    [target removeObjectForKey:@"segmentRetryNotBefore"];
    [target removeObjectForKey:@"errorMessage"];
    [self saveJobs];
    LCNPSBPostChanged();
    [self pumpQueue];
}

- (void)cancelJob:(NSDictionary *)job deleteFiles:(BOOL)deleteFiles {
    if (dispatch_get_specific(LCNPSBEngineQueueKey) == NULL) {
        dispatch_sync(_queue, ^{ [self cancelJob:job deleteFiles:deleteFiles]; });
        return;
    }
    NSString *jobID = job[@"id"];
    if ([_mergingJobIDs containsObject:jobID ?: @""]) {
        // 合并中取消：记下等合并完再删。当场删目录会让合并
        // 队列把文件写回已删目录、任务删了又冒出残包。
        // 主线程不等合并，界面几秒后随通知刷新掉这一行。
        NSMutableDictionary *merging = [self jobWithID:jobID];
        if (merging != nil) {
            merging[@"cancelAfterMerge"] = @YES;
            merging[@"cancelDeleteFiles"] = @(deleteFiles);
            [self saveJobs];
            LCNPSBPostChanged();
        }
        return;
    }
    for (NSURLSessionDataTask *task in _tasks[jobID] ?: @[]) [task cancel];
    [_tasks removeObjectForKey:jobID];
    [self closeSegmentHandlesForJobID:jobID];
    NSMutableDictionary *target = [self jobWithID:jobID];
    if (target != nil) [_jobs removeObject:target];
    if (deleteFiles) {
        [[NSFileManager defaultManager] removeItemAtURL:[self jobDirectory:jobID]
                                                  error:NULL];
    }
    [self saveJobs];
    LCNPSBPostChanged();
    [self pumpQueue];
}

/// 可清口径单一事实源：已完成且派发已有结论（成功/失败/
/// 未派发残留）才清；待发送/等待确认的已完成任务不清，
/// 按钮显隐与提示计数都按这个数，不按 completed 总数。
- (BOOL)jobIsClearableFinished:(NSDictionary *)job {
    return [job[@"state"] isEqualToString:@"completed"] &&
        ([job[@"dispatchState"] isEqualToString:@"succeeded"] ||
         [job[@"dispatchState"] isEqualToString:@"failed"] ||
         [job[@"dispatchState"] isEqualToString:@"notDispatched"]);
}

- (NSInteger)clearableFinishedCount {
    // 只读已发布快照计数，主线程调用不等待引擎队列、不扫目录。
    NSInteger count = 0;
    for (NSDictionary *job in [self jobsSnapshot]) {
        if ([self jobIsClearableFinished:job]) count++;
    }
    return count;
}

- (NSInteger)clearFinished {
    if (dispatch_get_specific(LCNPSBEngineQueueKey) == NULL) {
        __block NSInteger cleared = 0;
        dispatch_sync(_queue, ^{ cleared = [self clearFinished]; });
        return cleared;
    }
    NSMutableArray *keep = [NSMutableArray array];
    NSInteger cleared = 0;
    for (NSMutableDictionary *job in _jobs) {
        if ([self jobIsClearableFinished:job]) {
            cleared++;
            [[NSFileManager defaultManager] removeItemAtURL:[self jobDirectory:job[@"id"]]
                                                      error:NULL];
        } else {
            [keep addObject:job];
        }
    }
    _jobs = keep;
    [self saveJobs];
    LCNPSBPostChanged();
    return cleared;
}

- (void)finishJobIfComplete:(NSMutableDictionary *)job {
    if (![self isOnEngineQueue]) {
        NSString *jobID = job[@"id"];
        dispatch_async(_queue, ^{
            NSMutableDictionary *target = [self jobWithID:jobID];
            if (target != nil) [self finishJobIfComplete:target];
        });
        return;
    }
    NSString *jobID = job[@"id"];
    if (jobID.length == 0) return;
    // 防重复合并：多段同时完成/旧回调补位都可能再走到这里，
    // 同一任务同时只许一份合并在跑。
    if ([_mergingJobIDs containsObject:jobID]) return;
    NSMutableDictionary *target = [self jobWithID:jobID];
    if (target == nil) return;
    [_mergingJobIDs addObject:jobID];
    // 合并前关写句柄刷盘、摘掉任务表：合并期间分段文件只读，
    // 用户暂停/取消先暂存（见 pauseJob/cancelJob），合并完
    // 回引擎队列统一执行，不与合并抢文件。
    [self closeSegmentHandlesForJobID:jobID];
    [_tasks removeObjectForKey:jobID];
    target[@"stateChangedAt"] = @([NSDate date].timeIntervalSince1970);
    NSMutableDictionary *copy = [target mutableCopy];
    if ([copy[@"segments"] isKindOfClass:[NSArray class]]) {
        copy[@"segments"] = [copy[@"segments"] copy];
    }
    NSInteger generation = [target[@"generation"] integerValue];
    [self saveJobs];
    LCNPSBPostChanged();
    // 整包合并+查包是秒级文件活，挪独立串行队列：引擎
    // 队列继续写其他任务分段、处理暂停/取消/入队，快照读
    // 更不受影响。合并只读任务拷贝，结果回引擎队列落状态。
    dispatch_async(_mergeQueue, ^{
        NSDictionary *result = [self performMergeForJobCopy:copy];
        dispatch_async(self->_queue, ^{
            [self applyMergeResult:result jobID:jobID
                        generation:generation];
        });
    });
    // 本任务不再占下载并发位，立刻让下一个排队任务开下。
    [self pumpQueue];
}

/// 合并本体（合并队列，只读任务拷贝、不碰引擎状态）：
/// 逐段校验→拼整包→完整性/包名核对，结论以结果字典返回，
/// 状态落盘由 applyMergeResult 在引擎队列做。判定口径与
/// 旧 finishJobIfComplete 完全一致，只改在哪算。
- (NSDictionary *)performMergeForJobCopy:(NSDictionary *)job {
    @try {
    NSString *jobID = job[@"id"];
    NSArray *segments = job[@"segments"];
    NSURL *directory = [self jobDirectory:jobID];
    long long total = [job[@"totalBytes"] longLongValue];
    // 合并前逐段校验：定长段必须等长（超长截回段长、缺段/短段
    // 重新排队补），未知总大小的开放段也必须有数据。残包绝不
    // 判 completed 派发给宿主。
    BOOL needsMore = segments.count == 0;
    for (NSUInteger i = 0; i < segments.count; i++) {
        NSDictionary *segment = segments[i];
        long long segStart = [segment[@"start"] longLongValue];
        long long segEnd = [segment[@"end"] longLongValue];
        NSURL *segFile = [directory URLByAppendingPathComponent:
            [NSString stringWithFormat:@"seg-%lu.part", (unsigned long)i]];
        long long segSize = [self fileSizeAtURL:segFile];
        if (segEnd >= segStart) {
            long long expected = segEnd - segStart + 1;
            if (segSize > expected) {
                NSFileHandle *trim =
                    [NSFileHandle fileHandleForWritingToURL:segFile error:NULL];
                @try { [trim truncateFileAtOffset:(unsigned long long)expected]; }
                @catch (NSException *exception) {}
                [trim closeFile];
                segSize = expected;
            }
            if (segSize != expected) needsMore = YES;
        } else if (segSize <= 0) {
            needsMore = YES;
        }
    }
    long long downloaded = [self downloadedBytesOnDiskForJob:job];
    if (needsMore || (total > 0 && downloaded != total)) {
        return @{@"outcome": @"needsMore"};
    }
    NSURL *finalURL = [self finalFileURLForJob:job];
    [[NSFileManager defaultManager] removeItemAtURL:finalURL error:NULL];
    [[NSFileManager defaultManager] createFileAtPath:finalURL.path
                                            contents:nil attributes:nil];
    NSFileHandle *output = [NSFileHandle fileHandleForWritingToURL:finalURL error:NULL];
    if (output == nil) {
        return @{@"outcome": @"failed",
                 @"errorMessage": @"下载文件合并失败"};
    }
    @try {
        // 按段起排序拼：抢活拆出的后半段追加在段表末尾，
        // 数组顺序不再等于文件顺序；旧任务段表本就按起排序，
        // 排序后口径不变。逐段等长与总长校验在上面已做。
        NSMutableArray<NSNumber *> *order = [NSMutableArray array];
        for (NSUInteger i = 0; i < segments.count; i++) {
            [order addObject:@(i)];
        }
        [order sortUsingComparator:^NSComparisonResult(NSNumber *a, NSNumber *b) {
            long long startA =
                [segments[a.unsignedIntegerValue][@"start"] longLongValue];
            long long startB =
                [segments[b.unsignedIntegerValue][@"start"] longLongValue];
            if (startA < startB) return NSOrderedAscending;
            if (startA > startB) return NSOrderedDescending;
            return NSOrderedSame;
        }];
        for (NSNumber *indexNumber in order) {
            NSUInteger i = indexNumber.unsignedIntegerValue;
            NSURL *file = [directory URLByAppendingPathComponent:
                [NSString stringWithFormat:@"seg-%lu.part", (unsigned long)i]];
            NSFileHandle *input = [NSFileHandle fileHandleForReadingFromURL:file error:NULL];
            if (input == nil) {
                [output closeFile];
                return @{@"outcome": @"needsMore"};
            }
            NSDictionary *segment = segments[i];
            long long segStart = [segment[@"start"] longLongValue];
            long long segEnd = [segment[@"end"] longLongValue];
            long long remaining = segEnd >= segStart
                ? segEnd - segStart + 1 : LLONG_MAX;
            while (remaining > 0) {
                NSData *chunk = [input readDataOfLength:
                    (NSUInteger)MIN(1024LL * 1024, remaining)];
                if (chunk.length == 0) break;
                [output writeData:chunk];
                remaining -= (long long)chunk.length;
            }
            [input closeFile];
            if (remaining > 0 && remaining != LLONG_MAX) {
                [output closeFile];
                return @{@"outcome": @"needsMore"};
            }
        }
        [output closeFile];
    } @catch (NSException *exception) {
        @try { [output closeFile]; } @catch (NSException *ignored) {}
        return @{@"outcome": @"failed",
                 @"errorMessage": @"下载文件合并失败"};
    }
    long long finalSize = [self fileSizeAtURL:finalURL];
    // 查包只查一次：完整性判定与包名核对看的是同一份文件，
    // 旧代码整包解压查两遍，结论不变、白等一遍。
    NSDictionary *info = nil;
    BOOL infoChecked = NO;
    // 流式查包无大小上限，大包也核真实包名。
    if (!LCNPSBBool(job[@"isAPK"], NO) && total <= 0 && finalSize > 0) {
        info = LCNPSBInspectIPAFile(finalURL);
        infoChecked = YES;
    }
    if ((total > 0 && finalSize != total) || finalSize <= 0 ||
        !LCNPSBZipLooksComplete(finalURL) ||
        (infoChecked && info[@"bundleIdentifier"] == nil)) {
        return @{@"outcome": @"failed",
                 @"errorMessage": @"下载文件不完整或已损坏，请重新下载"};
    }
    NSMutableDictionary *fields = [NSMutableDictionary dictionary];
    if (total <= 0) fields[@"totalBytes"] = @(finalSize);
    // 下载完核对真实包名/版本（占位包名源与链接下载靠这一步对账）。
    if (!LCNPSBBool(job[@"isAPK"], NO)) {
        if (!infoChecked) info = LCNPSBInspectIPAFile(finalURL);
        if (info[@"bundleIdentifier"] != nil) {
            fields[@"realBundleIdentifier"] = info[@"bundleIdentifier"];
            if ([job[@"bundleIdentifier"] hasPrefix:@"sb."]) {
                fields[@"bundleIdentifier"] = info[@"bundleIdentifier"];
            }
        }
        if (info[@"name"] != nil && LCNPSBBool(job[@"isLinkDownload"], NO)) {
            fields[@"appName"] = info[@"name"];
        }
        if (info[@"version"] != nil &&
            (LCNPSBString(job[@"version"]).length == 0 ||
             LCNPSBBool(job[@"isLinkDownload"], NO))) {
            fields[@"version"] = info[@"version"];
        }
        if (info[@"build"] != nil) fields[@"build"] = info[@"build"];
        if (info[@"iconData"] != nil) {
            NSURL *iconURL = [directory URLByAppendingPathComponent:@"icon.png"];
            [info[@"iconData"] writeToURL:iconURL atomically:YES];
            fields[@"localIconPath"] = iconURL.path;
        }
    }
    return @{@"outcome": @"completed", @"fields": fields};
    } @catch (NSException *exception) {
        return @{@"outcome": @"failed",
                 @"errorMessage": @"下载文件合并失败"};
    }
}

/// 合并结果落状态（引擎队列）：执行合并期间暂存的取消/暂停，
/// 其余口径与旧同步合并一致（完成即派发、缺段重排补缺口）。
- (void)applyMergeResult:(NSDictionary *)result
                   jobID:(NSString *)jobID
              generation:(NSInteger)generation {
    [_mergingJobIDs removeObject:jobID];
    NSMutableDictionary *job = [self jobWithID:jobID];
    if (job == nil) {
        [self publishSnapshot];
        [self pumpQueue];
        return;
    }
    BOOL cancelAfter = LCNPSBBool(job[@"cancelAfterMerge"], NO);
    BOOL deleteFiles = LCNPSBBool(job[@"cancelDeleteFiles"], NO);
    BOOL pauseAfter = LCNPSBBool(job[@"pauseAfterMerge"], NO);
    [job removeObjectForKey:@"cancelAfterMerge"];
    [job removeObjectForKey:@"cancelDeleteFiles"];
    [job removeObjectForKey:@"pauseAfterMerge"];
    if (cancelAfter) {
        [_jobs removeObject:job];
        if (deleteFiles) {
            [[NSFileManager defaultManager]
                removeItemAtURL:[self jobDirectory:jobID] error:NULL];
        }
        [self saveJobs];
        LCNPSBPostChanged();
        [self pumpQueue];
        return;
    }
    if ([job[@"generation"] integerValue] != generation) {
        // 合并期间任务已被别的路径改代（理论上暂存机制已挡住，
        // 这里兜底）：丢弃合并结论，按当前状态重新排队，
        // 不拿旧结论覆盖新状态。
        if ([job[@"state"] isEqualToString:@"downloading"] ||
            [job[@"state"] isEqualToString:@"preparing"]) {
            job[@"state"] = pauseAfter ? @"paused" : @"queued";
            job[@"stateChangedAt"] = @([NSDate date].timeIntervalSince1970);
        }
        [self saveJobs];
        LCNPSBPostChanged();
        [self pumpQueue];
        return;
    }
    NSString *outcome = result[@"outcome"];
    if ([outcome isEqualToString:@"needsMore"]) {
        // 还有缺口：重新排队补缺失分段（断点续传只补缺口）；
        // 合并期间点了暂停的停在 paused，不自动续下。
        if (pauseAfter) {
            [self bumpGenerationForJob:job];
            job[@"state"] = @"paused";
            [job removeObjectForKey:@"priorityAt"];
            [job removeObjectForKey:@"retryNotBefore"];
            [job removeObjectForKey:@"segmentRetryNotBefore"];
        } else {
            job[@"state"] = @"queued";
        }
        job[@"stateChangedAt"] = @([NSDate date].timeIntervalSince1970);
        [self saveJobs];
        LCNPSBPostChanged();
        [self pumpQueue];
        return;
    }
    if ([outcome isEqualToString:@"failed"]) {
        job[@"state"] = @"failed";
        job[@"errorMessage"] = result[@"errorMessage"] ?: @"下载失败";
        [self saveJobs];
        LCNPSBPostChanged();
        [self pumpQueue];
        return;
    }
    NSDictionary *fields = result[@"fields"];
    for (NSString *key in fields) job[key] = fields[key];
    job[@"state"] = @"completed";
    job[@"finishedAt"] = @([NSDate date].timeIntervalSince1970);
    [job removeObjectForKey:@"errorMessage"];
    [job removeObjectForKey:@"autoRetryCount"];
    [job removeObjectForKey:@"autoRetryNotBefore"];
    [_tasks removeObjectForKey:jobID];
    if (pauseAfter) {
        // 合并期点过暂停/全部暂停：停待安装不自动派发，
        // 与 pauseJobsWithIDs 注释口径一致。记 pausedDispatch
        // （手动点发送/再点继续走 resumeDispatch），清排队
        // 标记防 recoverDeferredDispatches 自动收回派发。
        job[@"dispatchState"] = @"pausedDispatch";
        job[@"dispatchWasWaiting"] = @NO;
        job[@"dispatchMessage"] = @"已暂停安装，点按可继续安装";
        [job removeObjectForKey:@"dispatchQueuedAt"];
        [job removeObjectForKey:@"dispatchStartedAt"];
        [self saveJobs];
        LCNPSBPostChanged();
        [self pumpQueue];
        return;
    }
    [self saveJobs];
    LCNPSBPostChanged();
    if (self.onJobCompleted != nil) self.onJobCompleted([job copy]);
    [self pumpQueue];
}

#pragma mark NSURLSessionDataDelegate

// 服务器忽略 Range/If-Range 不匹配时整包回 200：不能追加进分段。
// 退回单流从零重下（清分段文件），不拼坏包。
- (void)resetJobToSingleStream:(NSMutableDictionary *)job {
    if ([_mergingJobIDs containsObject:job[@"id"] ?: @""]) return;
    NSString *jobID = job[@"id"];
    [self bumpGenerationForJob:job];
    for (NSURLSessionDataTask *task in _tasks[jobID] ?: @[]) [task cancel];
    [_tasks removeObjectForKey:jobID];
    [self closeSegmentHandlesForJobID:jobID];
    NSURL *directory = [self jobDirectory:jobID];
    NSUInteger oldCount = [job[@"segments"] isKindOfClass:[NSArray class]]
        ? [job[@"segments"] count] : 0;
    for (NSUInteger i = 0; i < MAX(oldCount, (NSUInteger)1); i++) {
        [[NSFileManager defaultManager] removeItemAtURL:
            [directory URLByAppendingPathComponent:
                [NSString stringWithFormat:@"seg-%lu.part", (unsigned long)i]]
            error:NULL];
    }
    job[@"segments"] = @[@{@"start": @0, @"end": @-1}];
    job[@"acceptsRanges"] = @NO;
    job[@"state"] = @"queued";
    job[@"stateChangedAt"] = @([NSDate date].timeIntervalSince1970);
    [self saveJobs];
    LCNPSBPostChanged();
    [self pumpQueue];
}

// 签名直链过期：清 finalURL 回原地址重新探活，只回退一次防循环。
- (BOOL)fallbackToOriginalURLForJob:(NSMutableDictionary *)job {
    if ([_mergingJobIDs containsObject:job[@"id"] ?: @""]) return NO;
    if (LCNPSBString(job[@"finalURLString"]).length == 0 ||
        LCNPSBBool(job[@"finalURLFallbackUsed"], NO)) return NO;
    NSString *jobID = job[@"id"];
    [self bumpGenerationForJob:job];
    for (NSURLSessionDataTask *task in _tasks[jobID] ?: @[]) [task cancel];
    [_tasks removeObjectForKey:jobID];
    [self closeSegmentHandlesForJobID:jobID];
    [job removeObjectForKey:@"finalURLString"];
    job[@"finalURLFallbackUsed"] = @YES;
    job[@"needsProbe"] = @YES;
    job[@"state"] = @"queued";
    job[@"stateChangedAt"] = @([NSDate date].timeIntervalSince1970);
    [self saveJobs];
    LCNPSBPostChanged();
    [self pumpQueue];
    return YES;
}

- (void)URLSession:(NSURLSession *)session
          dataTask:(NSURLSessionDataTask *)dataTask
didReceiveResponse:(NSURLResponse *)response
 completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler {
    NSHTTPURLResponse *http = [response isKindOfClass:[NSHTTPURLResponse class]]
        ? (NSHTTPURLResponse *)response : nil;
    NSInteger status = http.statusCode;
    NSArray<NSString *> *parts =
        [dataTask.taskDescription componentsSeparatedByString:@"|"];
    // 探活：只取响应头，立刻取消，整包不进内存。
    if (parts.count >= 2 && [parts[1] isEqualToString:@"probe"]) {
        completionHandler(NSURLSessionResponseCancel);
        NSDictionary *headers = http.allHeaderFields ?: @{};
        NSURL *finalURL = response.URL;
        long long expected = response.expectedContentLength;
        NSTimeInterval retryAfter = [self retryAfterSecondsFromResponse:http];
        NSString *jobID = parts[0];
        dispatch_async(_queue, ^{
            [self->_tasks[jobID] removeObject:dataTask];
            NSMutableDictionary *job = [self jobWithID:jobID];
            if (job == nil) return;
            if (parts.count >= 3 &&
                parts[2].integerValue != [job[@"generation"] integerValue]) return;
            [self finishProbeForJobID:jobID status:status headers:headers
                             finalURL:finalURL expectedLength:expected
                                error:nil retryAfter:retryAfter];
        });
        return;
    }
    if (status != 200 && status != 206) {
        completionHandler(NSURLSessionResponseCancel);
        NSTimeInterval retryAfter = [self retryAfterSecondsFromResponse:http];
        dispatch_async(_queue, ^{
            NSMutableDictionary *job = [self jobWithID:parts.firstObject];
            if (job == nil || ![self generationMatches:parts job:job]) return;
            if ([self->_mergingJobIDs containsObject:job[@"id"] ?: @""]) return;
            if (![job[@"state"] isEqualToString:@"downloading"] &&
                ![job[@"state"] isEqualToString:@"preparing"]) return;
            if (status == 429) {
                [self handleRateLimitForJob:job retryAfter:retryAfter];
                return;
            }
            if ((status == 401 || status == 403 || status == 410) &&
                [self fallbackToOriginalURLForJob:job]) {
                return;
            }
            NSString *reason =
                [self downloadFailureReasonForError:nil status:status];
            if ([self tryNextMirrorForJob:job reason:reason]) return;
            if ([self scheduleAutoRetryForJob:job reason:reason]) return;
            [self bumpGenerationForJob:job];
            job[@"state"] = @"failed";
            job[@"errorMessage"] = [NSString stringWithFormat:
                @"%@。已下进度保留，点重试可断点续传；仍失败可开魔法或换网络再试",
                reason];
            for (NSURLSessionDataTask *task in self->_tasks[job[@"id"]] ?: @[]) [task cancel];
            [self->_tasks removeObjectForKey:job[@"id"]];
            [self closeSegmentHandlesForJobID:job[@"id"]];
            [self saveJobs];
            LCNPSBPostChanged();
            [self pumpQueue];
        });
        return;
    }
    // Range 校验：定长分段必须 206 且 Content-Range 起止与请求一致；
    // 200 只许单段从零开始的单流。开放段续传（written>0）也必须 206。
    if (parts.count >= 8) {
        long long written = [parts[2] longLongValue];
        long long segStart = [parts[4] longLongValue];
        long long segEnd = [parts[5] longLongValue];
        NSUInteger segmentCount = (NSUInteger)parts[6].integerValue;
        long long jobTotal = [parts[7] longLongValue];
        BOOL ranged = segEnd >= segStart;
        BOOL singleFromZero = segmentCount <= 1 && segStart == 0 && written == 0;
        BOOL valid = NO;
        if (status == 200) {
            valid = singleFromZero;
        } else if (status == 206) {
            NSString *contentRange = http.allHeaderFields[@"Content-Range"];
            long long rangeStart = -1, rangeEnd = -1, rangeTotal = -1;
            if (contentRange.length > 0) {
                NSString *spec = [[contentRange componentsSeparatedByString:@" "]
                    lastObject];
                NSArray<NSString *> *halves =
                    [spec componentsSeparatedByString:@"/"];
                NSArray<NSString *> *bounds =
                    [halves.firstObject componentsSeparatedByString:@"-"];
                if (bounds.count == 2) {
                    rangeStart = [bounds[0] longLongValue];
                    rangeEnd = [bounds[1] longLongValue];
                }
                if (halves.count == 2 &&
                    ![halves[1] isEqualToString:@"*"]) {
                    rangeTotal = [halves[1] longLongValue];
                }
            }
            long long expectedStart = ranged ? segStart + written : written;
            valid = rangeStart == expectedStart &&
                (!ranged || rangeEnd == segEnd) &&
                (jobTotal <= 0 || rangeTotal <= 0 || rangeTotal == jobTotal);
        }
        if (!valid) {
            completionHandler(NSURLSessionResponseCancel);
            dispatch_async(_queue, ^{
                NSMutableDictionary *job = [self jobWithID:parts.firstObject];
                if (job == nil || ![self generationMatches:parts job:job]) return;
                if (![job[@"state"] isEqualToString:@"downloading"]) return;
                [self resetJobToSingleStream:job];
            });
            return;
        }
    }
    completionHandler(NSURLSessionResponseAllow);
}

- (void)URLSession:(NSURLSession *)session
          dataTask:(NSURLSessionDataTask *)dataTask
    didReceiveData:(NSData *)data {
    NSArray<NSString *> *parts = [dataTask.taskDescription componentsSeparatedByString:@"|"];
    if (parts.count < 2 || [parts[1] isEqualToString:@"probe"]) return;
    NSString *jobID = parts[0];
    NSUInteger segmentIndex = (NSUInteger)parts[1].integerValue;
    dispatch_async(_queue, ^{
        NSMutableDictionary *job = [self jobWithID:jobID];
        if (job == nil || ![job[@"state"] isEqualToString:@"downloading"]) return;
        // 合并中迟到的数据块丢弃：分段文件正被合并队列读，
        // 再写进去会拼出坏包（正常时任务已结束，这里兜底）。
        if ([self->_mergingJobIDs containsObject:jobID]) return;
        // generation 不符是暂停/取消/限流前排队的旧数据，丢弃防重复写入。
        if (![self generationMatches:parts job:job]) return;
        // 抢活拆段前的旧连接数据：epoch 不符丢弃，防写进已
        // 收缩的段范围与新连接串写同一文件。
        if (parts.count >= 9) {
            NSArray *currentSegments = job[@"segments"];
            if (segmentIndex >= currentSegments.count ||
                parts[8].integerValue !=
                    [currentSegments[segmentIndex][@"epoch"] integerValue]) return;
        }
        NSURL *file = [[self jobDirectory:jobID] URLByAppendingPathComponent:
            [NSString stringWithFormat:@"seg-%lu.part", (unsigned long)segmentIndex]];
        if (![[NSFileManager defaultManager] fileExistsAtPath:file.path]) {
            [[NSFileManager defaultManager] createFileAtPath:file.path
                                                    contents:nil attributes:nil];
        }
        // 写入封顶到段长：服务器多给的字节不进分段文件。
        NSData *toWrite = data;
        NSArray *segments = job[@"segments"];
        if (segmentIndex < segments.count) {
            NSDictionary *segment = segments[segmentIndex];
            long long segStart = [segment[@"start"] longLongValue];
            long long segEnd = [segment[@"end"] longLongValue];
            if (segEnd >= segStart) {
                long long remaining = segEnd - segStart + 1 -
                    [self fileSizeAtURL:file];
                if (remaining <= 0) { [dataTask cancel]; return; }
                if ((long long)data.length > remaining) {
                    toWrite = [data subdataWithRange:
                        NSMakeRange(0, (NSUInteger)remaining)];
                }
            }
        }
        NSString *handleKey = [NSString stringWithFormat:@"%@|%lu", jobID, (unsigned long)segmentIndex];
        NSFileHandle *handle = self->_segmentHandles[handleKey];
        if (handle == nil) {
            handle = [NSFileHandle fileHandleForWritingToURL:file error:NULL];
            if (handle != nil) {
                [handle seekToEndOfFile];
                self->_segmentHandles[handleKey] = handle;
            }
        }
        @try {
            [handle writeData:toWrite];
        } @catch (NSException *exception) {
            [self bumpGenerationForJob:job];
            job[@"state"] = @"failed";
            job[@"errorMessage"] = @"写入下载文件失败";
            for (NSURLSessionDataTask *task in self->_tasks[jobID] ?: @[]) [task cancel];
            [self->_tasks removeObjectForKey:jobID];
            [self closeSegmentHandlesForJobID:jobID];
            [self saveJobs];
            LCNPSBPostChanged();
            [self pumpQueue];
            return;
        }
        if (toWrite.length < data.length) [dataTask cancel];
        NSMutableDictionary *sample = self->_speedSamples[jobID];
        NSTimeInterval now = [NSDate date].timeIntervalSince1970;
        if (sample != nil && now - [sample[@"time"] doubleValue] >= 0.8) {
            long long bytes = [self downloadedBytesForJob:job];
            double elapsed = now - [sample[@"time"] doubleValue];
            double speed = elapsed > 0
                ? MAX(0, (double)(bytes - [sample[@"bytes"] longLongValue])) / elapsed : 0;
            sample[@"bytes"] = @(bytes);
            sample[@"time"] = @(now);
            sample[@"speed"] = @(speed);
            job[@"stateChangedAt"] = @(now);
            [self maybeAdaptConcurrencyForJob:job now:now
                                        bytes:bytes speed:speed];
            // GitHub 加速自动轮换：代理速度持续低于 200 KB/s
            // 满 6 秒换下一个（手动选代理不自动换；已是直连
            // 兜底或快下完不换）。已下分段保留，断点续传。
            NSArray *proxyPlan = job[@"proxyPlan"];
            long long totalBytes = [job[@"totalBytes"] longLongValue];
            if (LCNPGitHubProxyEnabled() &&
                LCNPGitHubProxyAutoRotate() &&
                [proxyPlan isKindOfClass:[NSArray class]] &&
                [job[@"mirrorIndex"] integerValue] <
                    (NSInteger)proxyPlan.count &&
                totalBytes > 0 &&
                totalBytes - bytes > 2LL * 1024 * 1024 &&
                speed > 0 && speed < 200.0 * 1024.0) {
                NSTimeInterval slowSince =
                    [sample[@"slowSince"] doubleValue];
                if (slowSince <= 0) {
                    sample[@"slowSince"] = @(now);
                } else if (now - slowSince >= 6.0) {
                    [sample removeObjectForKey:@"slowSince"];
                    [self tryNextMirrorForJob:job
                        reason:@"代理速度低于 200 KB/s"];
                    return;
                }
            } else {
                [sample removeObjectForKey:@"slowSince"];
            }
        }
        // 进度快照节流发布：最多约 4 次/秒，不每块全量拷贝；
        // 界面刷新本身也经 notifyChangedSoon 节流到 0.35 秒，
        // 进度圈粒度与旧实现一致。
        if (now - self->_lastSnapshotPublishAt >= 0.25) {
            [self publishSnapshot];
        }
        [self notifyChangedSoon];
    });
}

- (void)URLSession:(NSURLSession *)session
              task:(NSURLSessionTask *)task
didCompleteWithError:(NSError *)error {
    NSArray<NSString *> *parts = [task.taskDescription componentsSeparatedByString:@"|"];
    if (parts.count < 2) return;
    NSString *jobID = parts[0];
    if ([parts[1] isEqualToString:@"probe"]) {
        if (error == nil || error.code == NSURLErrorCancelled) return;
        dispatch_async(_queue, ^{
            [self->_tasks[jobID] removeObject:(NSURLSessionDataTask *)task];
            NSMutableDictionary *job = [self jobWithID:jobID];
            if (job == nil) return;
            if (parts.count >= 3 &&
                parts[2].integerValue != [job[@"generation"] integerValue]) return;
            [self finishProbeForJobID:jobID status:0 headers:@{}
                             finalURL:nil expectedLength:0
                                error:error retryAfter:0];
        });
        return;
    }
    NSUInteger segmentIndex = (NSUInteger)parts[1].integerValue;
    long long writtenAtStart = parts.count >= 3 ? [parts[2] longLongValue] : 0;
    dispatch_async(_queue, ^{
        NSMutableDictionary *job = [self jobWithID:jobID];
        if (job == nil) return;
        if (![self generationMatches:parts job:job]) return;
        // 合并已接管：迟到的分段完成回调不再补位/重试，
        // 合并结论统一由 applyMergeResult 落状态。
        if ([self->_mergingJobIDs containsObject:jobID]) return;
        // 抢活拆段前的旧连接完成回调：epoch 不符直接丢弃，
        // 不关新连接的写句柄、不重复补位（任务表已在拆段时摘掉）。
        if (parts.count >= 9) {
            NSArray *currentSegments = job[@"segments"];
            if (segmentIndex >= currentSegments.count ||
                parts[8].integerValue !=
                    [currentSegments[segmentIndex][@"epoch"] integerValue]) {
                [self->_tasks[jobID] removeObject:(NSURLSessionDataTask *)task];
                return;
            }
        }
        NSString *handleKey = [NSString stringWithFormat:@"%@|%@", jobID, parts[1]];
        [self->_segmentHandles[handleKey] closeFile];
        [self->_segmentHandles removeObjectForKey:handleKey];
        // 暂停/失败/限流退避时取消掉的任务回调到这里直接忽略，
        // 状态已由暂停/失败/429 处理定好，不重复处理。
        if (![job[@"state"] isEqualToString:@"downloading"]) return;
        NSMutableArray *tasks = self->_tasks[jobID];
        [tasks removeObject:(NSURLSessionDataTask *)task];
        job[@"stateChangedAt"] = @([NSDate date].timeIntervalSince1970);
        NSArray *segments = job[@"segments"];
        NSDictionary *segment = segmentIndex < segments.count
            ? segments[segmentIndex] : nil;
        BOOL openEnded = segment != nil &&
            [segment[@"end"] longLongValue] < [segment[@"start"] longLongValue];
        long long jobTotal = [job[@"totalBytes"] longLongValue];
        BOOL openEndedComplete = openEnded &&
            (jobTotal <= 0 || [self downloadedBytesForJob:job] == jobTotal);
        if (error == nil && openEndedComplete) {
            // 不支持分段的单流下完就是整包完成。
            for (NSURLSessionDataTask *other in tasks) [other cancel];
            [self->_tasks removeObjectForKey:jobID];
            [self finishJobIfComplete:job];
            return;
        }
        BOOL segmentDone = [self segmentCompleteForJob:job index:segmentIndex];
        NSURL *file = [[self jobDirectory:jobID] URLByAppendingPathComponent:
            [NSString stringWithFormat:@"seg-%lu.part", (unsigned long)segmentIndex]];
        long long progressed = [self fileSizeAtURL:file] - writtenAtStart;
        BOOL madeProgress = progressed > 0;
        // 重试/限流计数只在实质进展（整段完成或新增 ≥1MB）时清零，
        // 收到一点数据就断不能把计数刷没无限重试。
        if (segmentDone || progressed >= 1024 * 1024) {
            job[@"retryCount"] = @0;
            job[@"rateLimitCount"] = @0;
            // 实质进展说明网络已恢复，整任务自动重试轮数
            // 一并清零；文件有限，不会靠进展无限循环。
            job[@"autoRetryCount"] = @0;
            [job removeObjectForKey:@"retryProgressBytes"];
        }
        if (openEnded && !openEndedComplete &&
            !LCNPSBBool(job[@"acceptsRanges"], NO)) {
            // 不支持断点又被截断：重下也只会截在同一处，计入重试上限。
            madeProgress = NO;
        }
        if (!segmentDone && (error != nil || !madeProgress) &&
            error.code != NSURLErrorCancelled) {
            // 单段失败/无进展：只退避重试这一段，其他分段照常下；
            // 连续 3 次无进展才标失败，已下分段保留点重试补缺口。
            // 另有总重试上限，防有进展但永远下不完时无限重试。
            NSInteger retries = [job[@"retryCount"] integerValue];
            NSInteger totalRetries = [job[@"totalRetryCount"] integerValue] + 1;
            job[@"totalRetryCount"] = @(totalRetries);
            if (retries < 3 && totalRetries <= 30) {
                job[@"retryCount"] = @(retries + 1);
                job[@"retryProgressBytes"] = @([self downloadedBytesForJob:job]);
                NSTimeInterval delay = 2.0 * (retries + 1);
                job[@"segmentRetryNotBefore"] =
                    @([NSDate date].timeIntervalSince1970 + delay);
                [self saveJobs];
                LCNPSBPostChanged();
                [self scheduleSegmentsForJob:job];
                return;
            }
            NSString *reason =
                [self downloadFailureReasonForError:error status:0];
            if ([self tryNextMirrorForJob:job reason:reason]) return;
            if ([self scheduleAutoRetryForJob:job reason:reason]) return;
            [self bumpGenerationForJob:job];
            job[@"state"] = @"failed";
            job[@"errorMessage"] = [NSString stringWithFormat:
                @"%@。已下进度保留，点重试可断点续传；仍失败可开魔法或换网络再试",
                reason];
            for (NSURLSessionDataTask *other in tasks) [other cancel];
            [self->_tasks removeObjectForKey:jobID];
            [self closeSegmentHandlesForJobID:jobID];
            [self saveJobs];
            LCNPSBPostChanged();
            [self pumpQueue];
            return;
        }
        if (error != nil && error.code == NSURLErrorCancelled) {
            // 非暂停/限流引起的取消（状态仍在下载）：补位调度续上。
            [self scheduleSegmentsForJob:job];
            return;
        }
        // 本段完成或有进展但被服务器提前断开：补空位/续传缺口，
        // 全部下完时 scheduleSegments 内部走合并完成。
        [self scheduleSegmentsForJob:job];
    });
}

- (void)handleDidEnterBackground {
    // 插件在 LC 宿主进程内，没有独立后台下载会话；切后台申请后台时间
    // 继续下，时间用完暂停保留进度，回前台自动续传。
    NSUInteger merging = 0;
    @synchronized (self) { merging = _publishedMergingCount; }
    if ([self activeDownloadCount] == 0 && merging == 0) return;
    __weak typeof(self) weakSelf = self;
    _backgroundTask = [[UIApplication sharedApplication]
        beginBackgroundTaskWithName:@"LCNPSourceBoxDownload"
                  expirationHandler:^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf != nil) {
            dispatch_sync(strongSelf->_queue, ^{
                for (NSMutableDictionary *job in [strongSelf jobsSnapshot]) {
                    // 合并中的不打断：合并队列继续收尾（后台时间
                    // 用完被挂起也无妨，回前台继续），改成 queued
                    // 会让回前台泵队列与合并抢分段文件。
                    if ([strongSelf->_mergingJobIDs
                            containsObject:job[@"id"] ?: @""]) continue;
                    if ([job[@"state"] isEqualToString:@"downloading"] ||
                        [job[@"state"] isEqualToString:@"preparing"]) {
                        [strongSelf bumpGenerationForJob:job];
                        job[@"state"] = @"queued";
                        for (NSURLSessionDataTask *task in strongSelf->_tasks[job[@"id"]] ?: @[]) {
                            [task cancel];
                        }
                        [strongSelf->_tasks removeObjectForKey:job[@"id"]];
                        [strongSelf closeSegmentHandlesForJobID:job[@"id"]];
                    }
                }
                [strongSelf saveJobs];
            });
        }
        if (strongSelf->_backgroundTask != UIBackgroundTaskInvalid) {
            [[UIApplication sharedApplication] endBackgroundTask:strongSelf->_backgroundTask];
            strongSelf->_backgroundTask = UIBackgroundTaskInvalid;
        }
    }];
}

- (void)handleWillEnterForeground {
    if (_backgroundTask != UIBackgroundTaskInvalid) {
        [[UIApplication sharedApplication] endBackgroundTask:_backgroundTask];
        _backgroundTask = UIBackgroundTaskInvalid;
    }
    [self pumpQueue];
}

@end

#pragma mark - 链接下载解析

static NSDictionary *LCNPSBParseDownloadLink(NSString *raw, NSString **errorMessage) {
    NSString *trimmed = LCNPSBTrim(raw ?: @"");
    if (trimmed.length == 0) {
        if (errorMessage != NULL) *errorMessage = @"先粘贴一个下载链接";
        return nil;
    }
    NSString *candidate = trimmed;
    if ([NSURL URLWithString:trimmed].scheme.length == 0) {
        NSRegularExpression *regex = [NSRegularExpression
            regularExpressionWithPattern:@"(?i)(https?|altstore|sidestore|sourcebox|itms-services)://[^\\s<>\"'，。；]+"
                                 options:0 error:NULL];
        NSTextCheckingResult *match = [regex firstMatchInString:trimmed options:0
                                                           range:NSMakeRange(0, trimmed.length)];
        if (match == nil) {
            if (errorMessage != NULL) *errorMessage = @"链接格式不正确，请粘贴 IPA 直链或 altstore:// 安装链接";
            return nil;
        }
        candidate = [trimmed substringWithRange:match.range];
        while (candidate.length > 0 &&
               [@")]}>,.;" containsString:[candidate substringFromIndex:candidate.length - 1]]) {
            candidate = [candidate substringToIndex:candidate.length - 1];
        }
    }
    for (NSInteger depth = 0; depth <= 3; depth++) {
        NSURL *url = [NSURL URLWithString:candidate];
        NSString *scheme = url.scheme.lowercaseString;
        if (url == nil || scheme.length == 0) break;
        if ([@[@"altstore", @"sidestore", @"sourcebox", @"itms-services"] containsObject:scheme]) {
            NSURLComponents *components = [NSURLComponents componentsWithURL:url
                                                     resolvingAgainstBaseURL:NO];
            NSString *inner = nil;
            for (NSString *name in @[@"url", @"downloadURL", @"downloadUrl", @"ipa", @"link", @"file"]) {
                for (NSURLQueryItem *item in components.queryItems ?: @[]) {
                    if ([item.name.lowercaseString isEqualToString:name.lowercaseString] &&
                        item.value.length > 0) {
                        inner = item.value;
                        break;
                    }
                }
                if (inner.length > 0) break;
            }
            if (inner.length == 0) break;
            if ([scheme isEqualToString:@"itms-services"]) {
                return @{@"url": inner, @"isManifest": @YES};
            }
            candidate = inner;
            continue;
        }
        if ([scheme isEqualToString:@"http"] || [scheme isEqualToString:@"https"]) {
            NSURL *direct = url;
            if ([url.host.lowercaseString isEqualToString:@"github.com"]) {
                NSArray<NSString *> *parts = [url.pathComponents filteredArrayUsingPredicate:
                    [NSPredicate predicateWithFormat:@"SELF != '/'"]];
                if (parts.count >= 5 &&
                    ([parts[2] isEqualToString:@"blob"] || [parts[2] isEqualToString:@"raw"])) {
                    NSString *rest = [[parts subarrayWithRange:NSMakeRange(3, parts.count - 3)]
                        componentsJoinedByString:@"/"];
                    direct = [NSURL URLWithString:[NSString stringWithFormat:
                        @"https://raw.githubusercontent.com/%@/%@/%@", parts[0], parts[1], rest]] ?: url;
                }
            }
            if ([direct.pathExtension.lowercaseString isEqualToString:@"json"]) {
                if (errorMessage != NULL) {
                    *errorMessage = @"这是源链接，不是 IPA。请到「源页」里添加这个源";
                }
                return nil;
            }
            NSString *base = [direct.lastPathComponent stringByRemovingPercentEncoding] ?:
                             direct.lastPathComponent;
            if ([base.lowercaseString hasSuffix:@".ipa"] ||
                [base.lowercaseString hasSuffix:@".apk"]) {
                base = [base substringToIndex:base.length - 4];
            }
            base = LCNPSBTrim([base stringByReplacingOccurrencesOfString:@"_" withString:@" "]);
            NSSet *generic = [NSSet setWithArray:@[@"", @"download", @"app", @"file", @"index", @"manifest"]];
            if ([generic containsObject:base.lowercaseString]) base = direct.host ?: @"链接下载";
            NSString *version = nil;
            NSRegularExpression *versionRegex = [NSRegularExpression
                regularExpressionWithPattern:@"(?i)(?:^|[^0-9])v?(\\d+\\.\\d+(?:\\.\\d+){0,3})"
                                     options:0 error:NULL];
            NSTextCheckingResult *match = [versionRegex firstMatchInString:direct.lastPathComponent
                                                                    options:0
                                                                      range:NSMakeRange(0, direct.lastPathComponent.length)];
            if (match != nil && match.numberOfRanges > 1) {
                version = [direct.lastPathComponent substringWithRange:[match rangeAtIndex:1]];
            }
            NSMutableDictionary *result = [@{
                @"url": direct.absoluteString,
                @"isManifest": @([direct.pathExtension.lowercaseString isEqualToString:@"plist"]),
                @"name": LCNPSBTruncateGraphemes(base, 60),
                @"isAPK": @([direct.pathExtension.lowercaseString isEqualToString:@"apk"]),
            } mutableCopy];
            if (version.length > 0) result[@"version"] = version;
            return result;
        }
        if (errorMessage != NULL) {
            *errorMessage = [NSString stringWithFormat:
                @"不支持 %@:// 链接，请粘贴 http(s) IPA 直链", scheme];
        }
        return nil;
    }
    if (errorMessage != NULL) *errorMessage = @"链接格式不正确，请粘贴 IPA 直链或 altstore:// 安装链接";
    return nil;
}

#pragma mark - 数据层

@interface LCNPSBStore : NSObject <NSURLSessionDataDelegate>
@property (nonatomic, strong) NSMutableArray<NSMutableDictionary *> *records;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSDictionary *> *payloads;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSDictionary *> *metadata;
@property (nonatomic, strong) NSMutableSet<NSString *> *refreshing;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *refreshProgress;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSDate *> *refreshFinishedAt;
@property (nonatomic, strong) NSArray<NSDictionary *> *catalog;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSArray<NSDictionary *> *> *sourceEntries;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSMutableArray<LCNPAppModel *> *> *installedByBundleID;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSMutableArray<LCNPAppModel *> *> *installedByNameKey;
/// 宽松名称键索引（显示层已装识别专用，不进更新/派发判定）。
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSMutableArray<LCNPAppModel *> *> *installedByLooseNameKey;
/// 包名前缀索引：短包名（点段前缀）→ 更长包名的已装拷贝。
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSMutableArray<LCNPAppModel *> *> *installedByBundlePrefix;
@property (nonatomic, copy, nullable) NSString *globalError;
+ (instancetype)sharedStore;
- (void)loadIfNeeded;
- (void)refreshInstalled;
- (void)autoRefreshIfNeeded;
- (void)refreshAllForce:(BOOL)force completion:(nullable void (^)(void))completion;
/// 真刷新：等本地缓存与已安装扫描就绪、强制拉全部启用源（不走
/// ETag/时间缓存）、目录重建并发布统一更新信息后才回调。
- (void)refreshAllForce:(BOOL)force
             withResult:(nullable void (^)(BOOL success,
                                           NSString *_Nullable errorMessage))completion;
- (void)refreshRecord:(NSDictionary *)record force:(BOOL)force
           completion:(nullable void (^)(void))completion;
- (NSArray<NSString *> *)extractSourceLinks:(NSString *)text;
- (NSArray<NSDictionary *> *)addSourcesFromText:(NSString *)text;
- (NSDictionary *)importHostSources;
- (void)addLocalSourceData:(NSData *)data suggestedName:(NSString *)name;
- (void)deleteRecord:(NSDictionary *)record;
- (void)setRecord:(NSDictionary *)record enabled:(BOOL)enabled;
- (void)applyRecordOrder:(NSArray<NSString *> *)recordIDs;
- (NSMutableDictionary *)newSourceRecordWithURLString:(NSString *)urlString
                                          isLocalFile:(BOOL)isLocalFile;
- (NSString *)sourceNameForRecord:(NSDictionary *)record;
/// 快照版：只读传入的 record/payload/metadata，不回读
/// _payloads/_metadata 本体，后台队列安全。
- (NSString *)sourceNameForRecord:(NSDictionary *)record
                          payload:(nullable NSDictionary *)payload
                         metadata:(nullable NSDictionary *)metadata;
- (nullable NSNumber *)appCountForRecord:(NSDictionary *)record;
- (NSInteger)filteredCountForRecord:(NSDictionary *)record;
- (NSInteger)lockedCountForRecord:(NSDictionary *)record;
- (NSInteger)downloadableCountForRecord:(NSDictionary *)record;
- (BOOL)isStoreRecord:(NSDictionary *)record;
- (NSDictionary *)bestEntryForEntry:(NSDictionary *)entry;
- (NSArray<NSDictionary *> *)membersForEntry:(NSDictionary *)entry;
/// 版本列表不保证排序：按版本号+build+日期取真正最新版，
/// 更新判定/卡片显示不要只认 versions.firstObject。
- (nullable NSDictionary *)latestVersionForApp:(NSDictionary *)app;
/// 全部版本里可下载（未锁定+有效链接）的最高版；全锁定返回 nil。
- (nullable NSDictionary *)downloadableVersionForApp:(NSDictionary *)app;
/// 源版本是否比已装新：版本号更高，或同版本 build 号更高
/// （build 两边都须纯数字段才比，缺失/不可比不误报）。
- (BOOL)version:(NSDictionary *)version
    isNewerThanInstalled:(LCNPAppModel *)installed;
- (NSComparisonResult)compareVersionEntry:(NSDictionary *)a
                                  toEntry:(NSDictionary *)b;
- (BOOL)isNumericBuild:(NSString *)build;
- (nullable LCNPAppModel *)installedAppForEntry:(NSDictionary *)entry;
/// 显示层宽松已装识别：严格识别之外再认包名前缀/去后缀同名/
/// 已装比源新。只供按钮显示「打开」与点按打开；更新候选与
/// 覆盖派发目标仍走 installedAppForEntry: 严格口径，不认错覆盖。
- (nullable LCNPAppModel *)displayInstalledAppForEntry:(NSDictionary *)entry;
/// 已是最新行钉住的已装拷贝：按文件夹精确回查当前已装名单，
/// 同包名多份/包名不一致不回落别份，查不到返回 nil 等重算。
- (nullable LCNPAppModel *)installedCopyForUpToDateEntry:(NSDictionary *)entry;
/// 统一更新候选（更新页与商店 App 更新共用同一口径）：
/// member/installed/latest/exactIdentity；同包精确匹配优先，
/// 商店占位包名只按同名同版本系匹配，不跨源张冠李戴。
- (nullable NSDictionary *)updateCandidateForEntry:(NSDictionary *)entry;
- (NSDictionary *)installStateForEntry:(NSDictionary *)entry;
/// 卡片状态快照（best/latest/state/installed/memberCount）：
/// 按派生/已装/任务快照版本缓存，应用页每格只读字段。
- (NSDictionary *)cardStateForEntry:(NSDictionary *)entry;
- (NSArray<NSDictionary *> *)visibleUpdates;
- (NSArray<NSDictionary *> *)upToDateEntries;
- (NSArray<NSDictionary *> *)ignoredEntries;
- (NSInteger)badgeUpdateCount;
- (BOOL)ignoreEntry:(NSDictionary *)entry;
- (BOOL)skipVersionForEntry:(NSDictionary *)entry;
- (void)unignoreEntry:(NSDictionary *)entry;
/// 手动绑定（用户确证，优先于包名/别名一切自动匹配）：
/// 绑定那份已装解析不到（被删）时回退自动匹配，不崩不误报。
- (nullable LCNPAppModel *)boundInstalledForEntry:(NSDictionary *)entry;
- (BOOL)isManuallyBoundEntry:(NSDictionary *)entry;
- (void)bindEntry:(NSDictionary *)entry toInstalled:(LCNPAppModel *)installed;
- (void)unbindEntry:(NSDictionary *)entry;
/// 已装应用全名单（绑定选择列表用，按名称排序）。
- (NSArray<LCNPAppModel *> *)allInstalledApps;
- (NSArray<LCNPAppModel *> *)installedCopiesUnsorted;
- (nullable NSDictionary *)enqueueEntry:(NSDictionary *)entry version:(nullable NSDictionary *)version;
/// 商店 App 更新入口：按已安装真实包名找「更新」页同一可见更新条目，
/// 动作与源内更新胶囊完全一致（入队/暂停/续传/优先/重发安装），
/// 走同一下载引擎与派发安装，不另拼 LC 安装链接。
- (void)performVisibleUpdateActionForBundleID:(NSString *)bundleID
                                      version:(nullable NSString *)version
                                   completion:(nullable void (^)(
                                       NSDictionary *_Nullable state,
                                       NSString *_Nullable errorMessage))completion;
/// 商店单行转交带 updateKey（包名|文件夹）/文件夹精确找条目，
/// 同包名多份不回落第一条，找不到不动作防更新错应用。
- (void)performVisibleUpdateActionForBundleID:(NSString *)bundleID
                                      version:(nullable NSString *)version
                                    updateKey:(nullable NSString *)updateKey
                                   folderName:(nullable NSString *)folderName
                                   completion:(nullable void (^)(
                                       NSDictionary *_Nullable state,
                                       NSString *_Nullable errorMessage))completion;
- (nullable NSDictionary *)visibleUpdateDownloadStateForBundleID:(NSString *)bundleID
                                                         version:(nullable NSString *)version;
- (nullable NSDictionary *)visibleUpdateDownloadStateForBundleID:(NSString *)bundleID
                                                         version:(nullable NSString *)version
                                                       updateKey:(nullable NSString *)updateKey
                                                      folderName:(nullable NSString *)folderName;
/// 桌面安装中效果快照（见 LCNPSettings.h 声明）：只读任务
/// 已发布快照 + 进度指标，主线程调用不等待、不扫目录。
- (NSArray<NSDictionary *> *)desktopInstallStatesSnapshot;
/// 桌面长按「取消更新」：按 jobID 精确取消下载任务并删文件，
/// 安装中（已交宿主）不取消。找不到任务静默无动作。
- (void)cancelUpdateJobID:(nullable NSString *)jobID;
- (void)toggleUpdateJobID:(nullable NSString *)jobID;
- (NSInteger)enqueueBatchEntries:(NSArray<NSDictionary *> *)entries;
/// 更新批量（全部更新）：candidate/installed 认不准就跳过报错，
/// 绝不生成无 target 任务派发装成第二份。
- (void)enqueueAllVisibleUpdatesWithCompletion:
    (nullable void (^)(NSInteger queued,
                       NSString *_Nullable errorMessage))completion;
/// 全部暂停：只暂停可见更新 candidate target 对上的任务
/// （下载中原子批量暂停、待发送移出派发队列标待重试、
/// 等待确认停止等待），走 _workQueue 排在批量入队之后。
- (void)pauseAllVisibleUpdatesWithCompletion:(nullable void (^)(NSInteger paused, NSString *_Nullable errorMessage))completion;
/// 可见更新活动摘要：@{@"active":@n,@"paused":@n}，按
/// visibleUpdates candidate target 匹配 jobs；active =
/// queued/preparing/downloading/deferred/waitingResult。
- (NSDictionary *)visibleUpdateActivitySummary;
- (void)enqueueLinkURL:(NSURL *)url name:(NSString *)name
               version:(nullable NSString *)version isAPK:(BOOL)isAPK;
- (NSInteger)enqueueLocalFiles:(NSArray<NSURL *> *)fileURLs;
- (void)dispatchJob:(NSDictionary *)job;
- (void)postDispatchForJob:(NSDictionary *)job
               installURL:(NSURL *)installURL
          payloadBundleID:(nullable NSString *)payloadBundleID
         effectiveBundleID:(nullable NSString *)effectiveBundleID;
- (void)checkPendingDispatches;
- (void)startManualPromptWatcherIfNeeded;
- (void)stopManualPromptWatcher;
- (void)noteManualPromptTerminatedForJobID:(NSString *)jobID;
- (void)removeDispatchFileForJob:(NSDictionary *)job;
- (NSTimeInterval)dispatchLastHostActivityForJob:(NSDictionary *)job;
- (NSString *)activationKeyForURLString:(NSString *)urlString;
- (BOOL)applySavedActivationToRecord:(NSMutableDictionary *)record;
- (void)rememberActivationForRecord:(NSDictionary *)record
                               udid:(NSString *)udid code:(NSString *)code;
- (NSString *)unlockStateForRecord:(NSDictionary *)record;
/// 解锁诊断（截图定位用）：上次刷新状态/是否带 UDID/可下载与
/// 待解锁数/服务器原文。不含 UDID 与解锁码本身。
- (NSString *)unlockDiagnosticForRecord:(NSDictionary *)record;
/// 拉黑冷却剩余秒数（>0 冷却中：不拉源、不提交解锁码，只用缓存）。
- (NSTimeInterval)blacklistCooldownRemainingForRecord:(NSDictionary *)record;
- (NSString *)blacklistCooldownTextForRecord:(NSDictionary *)record;
- (void)clearBlacklistCooldownForRecord:(NSDictionary *)record;
- (nullable NSString *)effectiveUDIDForRecord:(NSDictionary *)record;
/// 解锁页 UDID 预填：该源已绑定的 > 手填记住的 > 自动获取的
/// （开发者证书签名名单，单设备才认）。autoDetected 回报是否
/// 来自自动获取，界面据此换提示文案；预填可编辑，不落盘。
- (nullable NSString *)prefillUDIDForRecord:(NSDictionary *)record
                               autoDetected:(nullable BOOL *)autoDetected;
- (void)setUDID:(NSString *)udid forRecord:(NSDictionary *)record;
- (void)unlockRecord:(NSDictionary *)record udid:(NSString *)udid code:(NSString *)code
          completion:(void (^)(BOOL bound, NSString *message))completion;
- (BOOL)showFilteredEntries;
- (NSInteger)layoutModeForPage:(NSInteger)page;
- (void)setLayoutMode:(NSInteger)mode forPage:(NSInteger)page;
- (NSInteger)sortMode;
- (void)setSortMode:(NSInteger)mode;
- (BOOL)sortAscending;
- (NSString *)sortTitle;
- (NSArray<NSString *> *)sortModeNames;
- (UIMenu *)sortMenu;
- (NSArray<NSDictionary *> *)catalogEntries;
- (NSArray<NSDictionary *> *)visibleSortedCatalog:(NSArray<NSDictionary *> *)catalog
                                          sortMode:(NSInteger)mode
                                         ascending:(BOOL)ascending
                                      showFiltered:(BOOL)showFiltered;
/// 全目录含已过滤组：搜索时用，被垃圾过滤藏起来的条目
/// 用户明确搜了就要找得到（搜「果」少一半就是它挡的）。
- (NSArray<NSDictionary *> *)allCatalogEntries;
/// 派生结果修订令牌（汇总指针）：界面刷新签名带上它，
/// 派生算完必须整页重建行数据，不能被增量刷新吞掉。
- (id)derivedRevisionToken;
/// 目录修订令牌（排序缓存指针）：异步排序算完换新数组，
/// 界面据此判断要整页重建还是只刷可见格。
- (id)catalogRevisionToken;
- (NSArray<NSDictionary *> *)entriesForRecord:(NSDictionary *)record;
- (void)queueDispatchForJob:(NSDictionary *)job;
- (void)queueDispatchForJob:(NSDictionary *)job manual:(BOOL)manual;
- (void)setShowFilteredEntries:(BOOL)show;
// 内部：派生重算调度/判定上下文（定义在实现后段，先声明）。
- (void)scheduleDerivedRecomputePublishInfos:(BOOL)publishInfos
                                  completion:(nullable void (^)(void))completion;
- (NSDictionary *)candidateContext;
- (void)applyBlacklistCooldownToRecord:(NSMutableDictionary *)record;
- (void)markBlacklistCooldownForRecord:(NSMutableDictionary *)record
                               message:(NSString *)message;
- (nullable NSString *)blacklistMessageInPayload:(NSDictionary *)payload;
/// 上次好目录备份（拉黑/空响应不许覆盖，搜索与更新判定
/// 继续用它；run72 无此备份，聚合缓存已被提示页覆盖）。
- (NSURL *)goodPayloadCacheURLForRecord:(NSDictionary *)record;
- (nullable NSDictionary *)goodCachedPayloadForRecord:(NSDictionary *)record;
- (nullable NSDictionary *)goodCachedPayloadForRecord:(NSDictionary *)record
                                fallbackName:(nullable NSString *)fallbackName;
- (nullable NSString *)blacklistMessageInText:(NSString *)text;
- (void)refreshRecord:(NSDictionary *)record force:(BOOL)force
    bypassStoreThrottle:(BOOL)bypassStoreThrottle
             completion:(nullable void (^)(void))completion;
- (void)setUDID:(NSString *)udid forRecord:(NSDictionary *)record
    bypassStoreThrottle:(BOOL)bypassStoreThrottle;
- (NSSet<NSString *> *)ignoredKeys;
- (NSDictionary *)skippedVersions;
- (NSDictionary *)ignoredAt;
- (NSDictionary *)skippedAt;
- (nullable NSDictionary *)updateCandidateForEntry:(NSDictionary *)entry
                                           context:(NSDictionary *)context;
- (nullable LCNPAppModel *)installedAppForEntry:(NSDictionary *)entry
                                        context:(NSDictionary *)context
                                      candidate:(nullable NSDictionary *)candidate
                              candidateComputed:(BOOL)candidateComputed;
- (NSString *)updateCandidateKeyForEntry:(NSDictionary *)entry;
- (NSDictionary *)manualBindingsSnapshot;
- (nullable NSDictionary *)candidateForVisibleUpdateEntry:(NSDictionary *)entry;
- (nullable NSDictionary *)visibleUpdateEntryForBundleID:(NSString *)bundleID
                                                  version:(nullable NSString *)version
                                                updateKey:(nullable NSString *)updateKey
                                               folderName:(nullable NSString *)folderName;
/// 商店忽略/跳过入口：与源页同一可见候选快照定位条目，
/// 找不到不动作；completion 回 nil 表示已生效。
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
/// 最近更新行（与商店同一记录/去重/排序口径）：源页更新页同步显示。
- (NSArray<NSDictionary *> *)recentUpdateRows;
/// 进度选 job 统一规则：商店/源页/桌面共用（见实现注释）。
- (NSInteger)progressRankForJob:(NSDictionary *)job;
- (BOOL)job:(NSDictionary *)job beatsJob:(NSDictionary *)other;
- (BOOL)job:(NSDictionary *)job
    matchesVisibleCandidate:(NSDictionary *)candidate
                      entry:(NSDictionary *)entry;
- (NSInteger)enqueueBatchEntries:(NSArray<NSDictionary *> *)entries
                   requireTarget:(BOOL)requireTarget
                     skipSummary:(NSString *_Nullable *_Nullable)skipSummary;
- (NSInteger)enqueueBatchEntries:(NSArray<NSDictionary *> *)entries
                   requireTarget:(BOOL)requireTarget;
- (BOOL)clearDispatchingIfJobID:(NSString *)jobID;
- (void)clearDispatching;
- (void)pumpDispatchQueue;
/// 派发代次令牌：开工发新令牌，暂停/取消/判失败作废，
/// 改包后台回调凭令牌核对是否仍是当前轮。
- (NSUInteger)beginDispatchGenerationForJobID:(NSString *)jobID;
- (void)invalidateDispatchGenerationForJobID:(NSString *)jobID;
- (BOOL)dispatchGeneration:(NSUInteger)generation
          isCurrentForJobID:(NSString *)jobID;
/// 暂停派发/等待（不打失败）：deferred 移出队列、waiting
/// 停占用放行后面，状态记 pausedDispatch 可催派发/取消。
- (void)pauseDispatchForJob:(NSDictionary *)job;
/// 催派发/恢复等待：pausedDispatch 回队列前排或恢复对账。
- (void)resumeDispatchForJob:(NSDictionary *)job;
/// 恢复门：把不在队列/占用中的 deferred 收回派发队列，
/// 派发位空就泵（有孤儿 waiting 也不堵 deferred）。
- (void)recoverDeferredDispatches;
- (void)noteJobDeleted:(NSString *)jobID;
- (nullable LCNPAppModel *)boundInstalledForEntry:(NSDictionary *)entry
                                           context:(NSDictionary *)context;
@end

@implementation LCNPSBStore {
    NSURLSession *_fetchSession;
    NSMutableDictionary<NSString *, NSMutableData *> *_fetchData;
    NSMutableDictionary<NSString *, NSMutableArray<NSString *> *> *_fetchCandidates;
    NSMutableDictionary<NSString *, NSMutableArray *> *_fetchCompletions;
    dispatch_queue_t _workQueue;
    BOOL _loaded;
    BOOL _cacheLoaded;
    NSMutableArray *_loadCompletions;
    BOOL _installedScanning;
    NSMutableArray *_installedCompletions;
    // 已装索引新鲜度：派发前靠它决定是否先重扫，防空/过期
    // 索引把防降级/baseline/fromVersion 判错。
    NSTimeInterval _installedScannedAt;
    NSTimeInterval _installedScanStartedAt;
    NSMutableArray *_rebuildCompletions;
    NSMutableDictionary<NSString *, NSNumber *> *_fetchForce;
    NSDate *_lastAutoRefresh;
    BOOL _dispatching;
    NSMutableArray<NSString *> *_dispatchQueue;
    NSTimer *_dispatchTimer;
    // 手动导入同包选项框轻量盯守：2 秒对账可能错过弹窗
    // 出现又被点终止，终止后还一直显示等待确认/覆盖安装。
    NSTimer *_manualPromptWatcherTimer;
    NSMutableDictionary<NSString *, NSDictionary *> *_dispatchPayloads;
    NSTimeInterval _lastDispatchInstalledRefreshAt;
    NSDictionary *_updateSummaryCache;
    // 更新汇总/源信息发布（derived）：主线程只调度与赋值，
    // 全目录计算在 _workQueue 用捕获的不可变输入做；代次
    // 防旧结果覆盖新输入，多触发合并成一轮。
    NSDictionary *_updateCandidatesByKey;
    /// 图标身份传播的显示层已装索引：groupKey → LCNPAppModel。
    /// 后台派生计算建好整体替换，应用页每格只查表。
    NSDictionary *_displayPropagatedInstalled;
    /// 确证别名身份索引：groupKey → LCNPAppModel。别名唯一+
    /// 同图标跨条目佐证时才进，更新候选可认、派发覆盖认准
    /// 这份已装；后台派生计算建好整体替换，主线程只查表。
    NSDictionary *_confirmedInstalledByGroupKey;
    /// 精确别名配对成员限制：groupKey → memberID。
    NSDictionary *_confirmedMemberByGroupKey;
    /// 后台派生算好的候选/显示已装索引（groupKey → 值），
    /// 与 _derivedCatalog 对应时主线程每格只查表不重算。
    NSDictionary *_candidateByGroupKey;
    NSDictionary *_displayInstalledByGroupKey;
    /// 后台派生算好的更新页行与角标数：主线程只读缓存，
    /// 绝不现扫目录组行（run #79 打开页面就卡）。
    NSArray *_visibleUpdateRowsCache;
    NSInteger _badgeUpdateCountCache;
    NSDictionary *_bindingsByLooseCache;
    NSDictionary *_bindingsByLooseCacheSource;
    NSArray *_derivedCatalog;
    NSUInteger _installedGeneration;
    NSMutableDictionary *_cardStateCache;
    NSString *_cardStateCacheVersion;
    NSString *_sortedCatalogComputingKey;
    void (^_bulkRefreshEarlyFinish)(void);
    NSUInteger _bulkRefreshGeneration;
    NSUInteger _derivedGeneration;
    BOOL _derivedDirty;
    BOOL _derivedRunning;
    BOOL _derivedScheduled;
    BOOL _derivedPublishPending;
    NSMutableArray *_derivedCompletions;
    NSDictionary *_recordCountsCache;
    NSArray *_sortedCatalogCache;
    NSString *_sortedCatalogKey;
    NSSet *_ignoredKeysCache;
    NSDictionary *_skippedCache;
    NSDictionary *_ignoredAtCache;
    NSDictionary *_skippedAtCache;
    NSDictionary *_bindingsCache;
    NSDictionary *_aliasesCache;
    NSString *_udidCache;
    BOOL _udidCacheLoaded;
    NSMutableDictionary<NSString *, NSNumber *> *_fetchUsedUDID;
    NSMutableSet<NSString *> *_unlockingRecordIDs;
    NSMutableDictionary<NSString *, NSURLSessionDataTask *> *_fetchTasks;
    NSMutableDictionary<NSString *, NSNumber *> *_fetchGenerations;
    NSMutableSet<NSString *> *_fetchOversized;
    NSString *_dispatchingJobID;
    NSString *_dispatchPreparingJobID;
    // 派发代次：每轮 dispatchJob 发一个全局递增令牌记在
    // jobID 下，改包后台回调凭令牌认自己那轮；暂停/取消/
    // 看门狗判失败时递增作废，旧回调不得再派发。只在主线程动。
    NSMutableDictionary<NSString *, NSNumber *> *_dispatchGenerations;
    NSUInteger _dispatchGenerationCounter;
    NSUInteger _rebuildToken;
    NSMutableArray *_refreshQueue;
    NSInteger _activeRefreshes;
    NSMutableDictionary *_progressPostedAt;
    NSInteger _bulkRefreshDepth;
    // 整批刷新合并：更新页/商店页同时下拉只跑一轮，后来者
    // 挂等同一轮首批结果，不重复拉源/重扫。
    BOOL _bulkRefreshInFlight;
    BOOL _bulkRefreshForce;
    NSMutableArray *_bulkRefreshWaiters;
    // 整批刷新期间增量重建节流：先到的源先上列表。
    BOOL _incrementalRebuildScheduled;
    NSTimeInterval _lastIncrementalRebuildAt;
    // 桌面占位图标已请求加载的 iconURL：失败也不反复重试拉图。
    NSMutableSet<NSString *> *_desktopIconLoadRequested;
}

/// 商店全部更新批量入队：visibleUpdates 一次进
/// enqueueBatchEntries（跳锁定、已有任务去重），不再逐行
/// 连点单行切换动作（逐行会把排队/下载中的行点成优先/
/// 暂停，且每行等一次入队回调转圈）。批量在源管理串行
/// 队列跑，候选复用派生缓存，主线程不扫目录不现算；
/// 目录没建好先等加载/已装扫描/重建完再批量。
- (void)enqueueAllVisibleUpdatesWithCompletion:
    (void (^)(NSInteger, NSString *))completion {
    void (^finish)(NSInteger, NSString *) =
        ^(NSInteger queued, NSString *errorMessage) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion != nil) completion(queued, errorMessage);
        });
    };
    __weak typeof(self) weakSelf = self;
    void (^runBatch)(void) = ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf == nil) {
            finish(0, @"源管理未就绪");
            return;
        }
        NSArray<NSDictionary *> *updates = [strongSelf visibleUpdates];
        dispatch_async(strongSelf->_workQueue, ^{
            // 跳过原因不吞：锁定/已在进行/已装完/没认准等
            // 汇总回传 completion，调用方提示用户。
            NSString *skipSummary = nil;
            NSInteger queued = [strongSelf
                enqueueBatchEntries:updates requireTarget:YES
                        skipSummary:&skipSummary];
            LCNPSBPostChanged();
            finish(queued, skipSummary);
        });
    };
    if ([self visibleUpdates].count > 0) {
        runBatch();
        return;
    }
    [self loadIfNeededWithCompletion:^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf == nil) {
            finish(0, @"源管理未就绪");
            return;
        }
        [strongSelf refreshInstalledWithCompletion:^{
            [strongSelf rebuildCatalogWithCompletion:^{
                runBatch();
            }];
        }];
    }];
}

/// 可见更新候选：只认派生发布的那一份候选快照（与商店
/// infos 同一轮原子发布）。输入已变、后台重算中也继续用
/// 上一轮快照，算完整轮换新——商店行/源页行/按钮/动作
/// 永远同一份判定，不许一边现算新候选、一边还显示旧行。
/// 快照里没有就是本轮无可见更新，返回 nil 不现算兜底
/// （现算会把忽略/跳过/去重落选的条目又算成更新）。
- (NSDictionary *)candidateForVisibleUpdateEntry:(NSDictionary *)entry {
    NSDictionary *cached = _updateCandidatesByKey[
        [self updateCandidateKeyForEntry:entry]];
    if (cached != nil) return cached;
    if (entry[@"groupKey"] != nil) {
        return _candidateByGroupKey[entry[@"groupKey"]];
    }
    return nil;
}

/// 进度选 job 统一规则（商店/源页/桌面同一口径）：
/// 安装中（等待确认/待发送/已暂停派发）> 下载中 > 准备中
/// > 排队中 > 已暂停 > 失败；同档比版本高、build 高、
/// 创建晚。桌面快照按此序发布，桌面同档先到先得即赢家；
/// 源页/商店 installState 用同一比较选 job，不再各排各的
/// （旧口径源页下载/准备同档、桌面下载优先，平局还各选
/// 一份，进度圈与点按对象会对不上）。
- (NSInteger)progressRankForJob:(NSDictionary *)job {
    NSString *state = LCNPSBString(job[@"state"]) ?: @"";
    NSString *dispatch = LCNPSBString(job[@"dispatchState"]) ?: @"";
    if ([state isEqualToString:@"completed"] &&
        ([dispatch isEqualToString:@"waitingResult"] ||
         [dispatch isEqualToString:@"deferred"] ||
         [dispatch isEqualToString:@"pausedDispatch"])) {
        return 0;
    }
    if ([state isEqualToString:@"downloading"]) return 1;
    if ([state isEqualToString:@"preparing"]) return 2;
    if ([state isEqualToString:@"queued"]) return 3;
    if ([state isEqualToString:@"paused"]) return 4;
    if ([state isEqualToString:@"failed"] ||
        ([state isEqualToString:@"completed"] &&
         [dispatch isEqualToString:@"failed"])) {
        return 5;
    }
    return 6;
}
- (BOOL)job:(NSDictionary *)job beatsJob:(NSDictionary *)other {
    if (other == nil) return YES;
    NSInteger rank = [self progressRankForJob:job];
    NSInteger otherRank = [self progressRankForJob:other];
    if (rank != otherRank) return rank < otherRank;
    NSComparisonResult byVersion = LCNPCompareVersions(
        LCNPSBString(job[@"version"]), LCNPSBString(other[@"version"]));
    if (byVersion != NSOrderedSame) {
        return byVersion == NSOrderedDescending;
    }
    NSComparisonResult byBuild = LCNPCompareVersions(
        LCNPSBString(job[@"build"]), LCNPSBString(other[@"build"]));
    if (byBuild != NSOrderedSame) {
        return byBuild == NSOrderedDescending;
    }
    return [job[@"createdAt"] doubleValue] >
        [other[@"createdAt"] doubleValue];
}

/// 任务是否属于这个可见更新候选：核 targetBundle +
/// targetFolder，同包名多份不串。带 target 的任务包名/
/// 文件夹任一对不上就不认；不带 target 的旧任务只在该
/// 包名已装只有一份时才按包名/别名/同名同版本认领，
/// 多份时文件夹不明宁可不认，防暂停/续传/状态串到别份。
/// 按钮、全部更新、全部暂停、活动摘要共用这一口径。
- (BOOL)job:(NSDictionary *)job
    matchesVisibleCandidate:(NSDictionary *)candidate
                      entry:(NSDictionary *)entry {
    LCNPAppModel *installed = candidate[@"installed"];
    if (installed == nil || installed.bundleId.length == 0) return NO;
    NSString *bundleID = installed.bundleId;
    NSString *folderName = installed.folderName ?: @"";
    NSUInteger copies = [_installedByBundleID[bundleID] count];
    NSString *targetBundle =
        LCNPSBString(job[@"targetBundleIdentifier"]);
    NSString *targetFolder = LCNPSBString(job[@"targetFolderName"]);
    // 名称核对：同包名不同应用（抖多/果多）任务没带文件夹时
    // 靠名称别名消歧，名称完全对不上不认领防状态串行。
    // 带文件夹精确对上时文件夹即身份，名称可不同（改名包）。
    BOOL nameMatches = YES;
    NSString *jobName = LCNPSBString(job[@"appName"]);
    if (jobName.length > 0 && targetFolder.length == 0) {
        NSSet<NSString *> *jobKeys =
            [NSSet setWithArray:LCNPSBLooseNameAliasKeys(jobName)];
        NSMutableSet<NSString *> *wantKeys = [NSMutableSet set];
        [wantKeys addObjectsFromArray:
            LCNPSBLooseNameAliasKeys(installed.displayName)];
        for (NSDictionary *member in [self membersForEntry:entry]) {
            [wantKeys addObjectsFromArray:
                LCNPSBLooseNameAliasKeys(member[@"app"][@"name"])];
        }
        nameMatches = [jobKeys intersectsSet:wantKeys];
    }
    if (targetBundle.length > 0) {
        if (![targetBundle isEqualToString:bundleID] &&
            ![targetBundle isEqualToString:
                installed.originalBundleId ?: @""]) {
            return NO;
        }
        if (targetFolder.length > 0) {
            return [targetFolder isEqualToString:folderName];
        }
        return copies <= 1 && nameMatches;
    }
    NSString *jobBundle = LCNPSBString(job[@"bundleIdentifier"]);
    NSString *realBundle = LCNPSBString(job[@"realBundleIdentifier"]);
    BOOL bundleMatches = [jobBundle isEqualToString:bundleID] ||
        [realBundle isEqualToString:bundleID];
    if (!bundleMatches) {
        for (NSDictionary *member in [self membersForEntry:entry]) {
            NSString *memberBundle =
                member[@"app"][@"bundleIdentifier"];
            if (memberBundle.length == 0) continue;
            NSString *memberReal =
                [self realBundleIDForSourceBundleID:memberBundle];
            if ([memberReal isEqualToString:bundleID] &&
                ([jobBundle isEqualToString:memberBundle] ||
                 [realBundle isEqualToString:memberBundle])) {
                bundleMatches = YES;
                break;
            }
        }
    }
    if (targetFolder.length > 0) {
        return [targetFolder isEqualToString:folderName] &&
            bundleMatches;
    }
    if (bundleMatches) return copies <= 1 && nameMatches;
    // 占位包名旧任务兜底：同名 + 版本正是候选最新版 +
    // 该包名只有一份已装，才认领。
    NSString *wantVersion = candidate[@"latest"][@"version"];
    return copies <= 1 && entry[@"nameKey"] != nil &&
        [LCNPSBNormalizedName(job[@"appName"])
            isEqualToString:entry[@"nameKey"]] &&
        wantVersion.length > 0 &&
        [job[@"version"] isEqualToString:wantVersion];
}

/// 可见更新活动摘要：只读可见行缓存、候选表与任务已发布
/// 快照，主线程调用不扫目录、不等引擎队列。同一任务被
/// 多行命中只数一次。
- (NSDictionary *)visibleUpdateActivitySummary {
    NSInteger active = 0;
    NSInteger paused = 0;
    NSMutableSet<NSString *> *seenJobIDs = [NSMutableSet set];
    NSArray<NSDictionary *> *jobs =
        [[LCNPSBDownloadEngine sharedEngine] jobsSnapshot];
    if (jobs.count == 0) return @{@"active": @0, @"paused": @0};
    for (NSDictionary *entry in [self visibleUpdates]) {
        // 只查同一份候选快照（candidateForVisibleUpdateEntry），
        // 与行/按钮/商店同一判定，不现算、不另查一张表。
        NSDictionary *candidate =
            [self candidateForVisibleUpdateEntry:entry];
        if (candidate == nil) continue;
        for (NSDictionary *job in jobs) {
            NSString *jobID = LCNPSBString(job[@"id"]) ?: @"";
            if ([seenJobIDs containsObject:jobID]) continue;
            if (![self job:job matchesVisibleCandidate:candidate
                                              entry:entry]) {
                continue;
            }
            [seenJobIDs addObject:jobID];
            NSString *state = job[@"state"];
            NSString *dispatch = job[@"dispatchState"];
            if ([state isEqualToString:@"queued"] ||
                [state isEqualToString:@"preparing"] ||
                [state isEqualToString:@"downloading"] ||
                ([state isEqualToString:@"completed"] &&
                 ([dispatch isEqualToString:@"deferred"] ||
                  [dispatch isEqualToString:@"waitingResult"]))) {
                active++;
            } else if ([state isEqualToString:@"paused"] ||
                       ([state isEqualToString:@"completed"] &&
                        [dispatch isEqualToString:@"pausedDispatch"])) {
                paused++;
            }
        }
    }
    return @{@"active": @(active), @"paused": @(paused)};
}

/// 全部暂停：排在 _workQueue 串行执行，全部更新批量入队
/// 也在同一队列，暂停块排在入队块之后就不会漏掉刚入队
/// 的任务（防竞态）。下载类走引擎原子批量暂停；待发送/
/// 等待确认类回主线程处理派发队列（该队列是主线程状态），
/// 处理前按当前状态复核，期间已装完的不误标失败。
- (void)pauseAllVisibleUpdatesWithCompletion:(nullable void (^)(NSInteger paused, NSString *_Nullable errorMessage))completion {
    void (^finish)(NSInteger, NSString *) =
        ^(NSInteger paused, NSString *errorMessage) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion != nil) completion(paused, errorMessage);
        });
    };
    __weak typeof(self) weakSelf = self;
    dispatch_async(_workQueue, ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf == nil) {
            finish(0, @"源管理未就绪");
            return;
        }
        NSMutableArray<NSString *> *downloadIDs =
            [NSMutableArray array];
        NSMutableArray<NSString *> *dispatchIDs =
            [NSMutableArray array];
        NSMutableSet<NSString *> *seenJobIDs = [NSMutableSet set];
        NSInteger skipped = 0;
        NSArray<NSDictionary *> *jobs =
            [[LCNPSBDownloadEngine sharedEngine] jobsSnapshot];
        for (NSDictionary *entry in [strongSelf visibleUpdates]) {
            NSDictionary *candidate =
                [strongSelf candidateForVisibleUpdateEntry:entry];
            if (candidate == nil) {
                skipped++;
                continue;
            }
            for (NSDictionary *job in jobs) {
                NSString *jobID = LCNPSBString(job[@"id"]) ?: @"";
                if (jobID.length == 0 ||
                    [seenJobIDs containsObject:jobID]) {
                    continue;
                }
                if (![strongSelf job:job
                    matchesVisibleCandidate:candidate entry:entry]) {
                    continue;
                }
                NSString *state = job[@"state"];
                NSString *dispatch = job[@"dispatchState"];
                if ([state isEqualToString:@"queued"] ||
                    [state isEqualToString:@"preparing"] ||
                    [state isEqualToString:@"downloading"]) {
                    [seenJobIDs addObject:jobID];
                    [downloadIDs addObject:jobID];
                } else if ([state isEqualToString:@"completed"] &&
                           ([dispatch isEqualToString:@"deferred"] ||
                            [dispatch isEqualToString:@"waitingResult"])) {
                    [seenJobIDs addObject:jobID];
                    [dispatchIDs addObject:jobID];
                }
            }
        }
        LCNPSBDownloadEngine *engine =
            [LCNPSBDownloadEngine sharedEngine];
        NSArray<NSString *> *pausedDownloadIDs =
            [engine pauseJobsWithIDs:downloadIDs];
        // 识别后状态已变、没被引擎暂停的下载类（多半刚下完
        // 进待发送/等待确认），一并回主线程按当前状态复核。
        NSMutableArray<NSString *> *recheckIDs =
            [dispatchIDs mutableCopy];
        for (NSString *jobID in downloadIDs) {
            if (![pausedDownloadIDs containsObject:jobID]) {
                [recheckIDs addObject:jobID];
            }
        }
        NSInteger pausedDownload = (NSInteger)pausedDownloadIDs.count;
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) mainSelf = weakSelf;
            if (mainSelf == nil) {
                finish(pausedDownload, @"源管理未就绪");
                return;
            }
            NSInteger pausedDispatch = 0;
            NSInteger skippedDispatch = 0;
            for (NSString *jobID in recheckIDs) {
                NSDictionary *current = [engine jobWithID:jobID];
                NSString *state = current[@"state"];
                NSString *dispatch = current[@"dispatchState"];
                if ([state isEqualToString:@"paused"] ||
                    [dispatch isEqualToString:@"pausedDispatch"]) {
                    // 期间已被单行暂停：结果已是暂停，计数。
                    pausedDispatch++;
                    continue;
                }
                if (![state isEqualToString:@"completed"] ||
                    (![dispatch isEqualToString:@"deferred"] &&
                     ![dispatch isEqualToString:@"waitingResult"])) {
                    skippedDispatch++;
                    continue;
                }
                // 暂停不打失败：记 pausedDispatch，待发送移出
                // 队列、等待确认停占用放行后面更新；点按可催
                // 派发/恢复等待。宿主已接住的安装
                // 停不了，这里停的只是等待与后续派发。
                [mainSelf pauseDispatchForJob:current];
                pausedDispatch++;
            }
            if (pausedDispatch > 0) {
                [mainSelf pumpDispatchQueue];
            }
            LCNPSBPostChanged();
            NSInteger totalSkipped = skipped + skippedDispatch;
            finish(pausedDownload + pausedDispatch,
                   totalSkipped > 0
                       ? [NSString stringWithFormat:
                             @"有 %ld 个更新已完成或状态已变，未暂停",
                             (long)totalSkipped]
                       : nil);
        });
    });
}


+ (instancetype)sharedStore {
    static LCNPSBStore *store = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ store = [[LCNPSBStore alloc] init]; });
    return store;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _records = [NSMutableArray array];
        _payloads = [NSMutableDictionary dictionary];
        _metadata = [NSMutableDictionary dictionary];
        _refreshing = [NSMutableSet set];
        _refreshProgress = [NSMutableDictionary dictionary];
        _refreshFinishedAt = [NSMutableDictionary dictionary];
        _catalog = @[];
        _sourceEntries = [NSMutableDictionary dictionary];
        _installedByBundleID = [NSMutableDictionary dictionary];
        _installedByNameKey = [NSMutableDictionary dictionary];
        _installedByLooseNameKey = [NSMutableDictionary dictionary];
        _installedByBundlePrefix = [NSMutableDictionary dictionary];
        _cardStateCache = [NSMutableDictionary dictionary];
        _fetchData = [NSMutableDictionary dictionary];
        _fetchCandidates = [NSMutableDictionary dictionary];
        _fetchCompletions = [NSMutableDictionary dictionary];
        _fetchUsedUDID = [NSMutableDictionary dictionary];
        _unlockingRecordIDs = [NSMutableSet set];
        _fetchTasks = [NSMutableDictionary dictionary];
        _fetchGenerations = [NSMutableDictionary dictionary];
        _fetchOversized = [NSMutableSet set];
        _loadCompletions = [NSMutableArray array];
        _installedCompletions = [NSMutableArray array];
        _rebuildCompletions = [NSMutableArray array];
        _derivedCompletions = [NSMutableArray array];
        _updateCandidatesByKey = @{};
        _displayPropagatedInstalled = @{};
        _confirmedInstalledByGroupKey = @{};
        _confirmedMemberByGroupKey = @{};
        _bulkRefreshWaiters = [NSMutableArray array];
        _fetchForce = [NSMutableDictionary dictionary];
        _dispatchQueue = [NSMutableArray array];
        _dispatchPayloads = [NSMutableDictionary dictionary];
        _dispatchGenerations = [NSMutableDictionary dictionary];
        _refreshQueue = [NSMutableArray array];
        _progressPostedAt = [NSMutableDictionary dictionary];
        _desktopIconLoadRequested = [NSMutableSet set];
        _workQueue = dispatch_queue_create("LCNPSourceBox.store", DISPATCH_QUEUE_SERIAL);
        NSURLSessionConfiguration *configuration =
            [NSURLSessionConfiguration defaultSessionConfiguration];
        configuration.HTTPMaximumConnectionsPerHost = 8;
        configuration.timeoutIntervalForRequest = 20.0;
        // 下拉刷新要快：没网直接失败报部分失败，不挂着等连通。
        configuration.waitsForConnectivity = NO;
        _fetchSession = [NSURLSession sessionWithConfiguration:configuration
                                                      delegate:self delegateQueue:nil];
        __weak typeof(self) weakSelf = self;
        [LCNPSBDownloadEngine sharedEngine].onJobCompleted = ^(NSDictionary *job) {
            [weakSelf queueDispatchForJob:job];
        };
        [[NSNotificationCenter defaultCenter] addObserver:self
            selector:@selector(handleDidBecomeActive)
                name:UIApplicationDidBecomeActiveNotification object:nil];
        [[NSNotificationCenter defaultCenter] addObserver:self
            selector:@selector(handleDidEnterBackground)
                name:UIApplicationDidEnterBackgroundNotification object:nil];
        // 重启恢复：排队中的下载任务重新泵队列续下，等待
        // 确认/真排队的待发送任务恢复对账与续派，不等用户
        // 切页或回前台才动。onJobCompleted 已先挂好，泵出
        // 的本地/已完成任务派发回调不丢。
        [[LCNPSBDownloadEngine sharedEngine] pumpQueue];
        [self checkPendingDispatches];
    }
    return self;
}

- (void)handleDidBecomeActive {
    [[LCNPSBDownloadEngine sharedEngine] handleWillEnterForeground];
    [self refreshInstalled];
    [self checkPendingDispatches];
    [self autoRefreshIfNeeded];
}

- (void)handleDidEnterBackground {
    [[LCNPSBDownloadEngine sharedEngine] handleDidEnterBackground];
}

- (NSUserDefaults *)defaults { return [LCNPEnv pluginDefaults]; }
- (NSString *)defaultsKey:(NSString *)key {
    return [LCNPDefaultsPrefix stringByAppendingString:key];
}

- (id)storedObjectForKey:(NSString *)key {
    return [[self defaults] objectForKey:[self defaultsKey:key]];
}
- (void)storeObject:(id)object forKey:(NSString *)key {
    NSUserDefaults *defaults = [self defaults];
    if (object == nil) [defaults removeObjectForKey:[self defaultsKey:key]];
    else [defaults setObject:object forKey:[self defaultsKey:key]];
}

#pragma mark 源列表与 LC 同步

- (NSArray<NSString *> *)hostSourceURLs {
    NSMutableArray<NSString *> *urls = [NSMutableArray array];
    for (NSUserDefaults *store in [self hostSourceStores]) {
        id value = [store objectForKey:@"LCAltStoreSourceURLs"];
        NSArray *items = nil;
        if ([value isKindOfClass:[NSArray class]]) items = value;
        else if ([value isKindOfClass:[NSString class]]) items = @[value];
        for (id item in items ?: @[]) {
            NSString *url = LCNPSBString(item);
            if (url.length > 0 && ![urls containsObject:url]) [urls addObject:url];
        }
    }
    return urls;
}

- (NSArray<NSUserDefaults *> *)hostSourceStores {
    NSMutableArray<NSUserDefaults *> *stores = [NSMutableArray array];
    @try {
        [stores addObject:[NSUserDefaults standardUserDefaults]];
        id appGroup = LCNPCallObjectClassMethod(@"LCUtils", @"appGroupUserDefault");
        if ([appGroup isKindOfClass:[NSUserDefaults class]] &&
            ![stores containsObject:appGroup]) [stores addObject:appGroup];
        NSString *groupID = LCNPStringFromObject(
            LCNPCallObjectClassMethod(@"LCSharedUtils", @"appGroupID"));
        if (groupID.length > 0) {
            NSUserDefaults *suite = [[NSUserDefaults alloc] initWithSuiteName:groupID];
            if (suite != nil && ![stores containsObject:suite]) [stores addObject:suite];
        }
        if (![stores containsObject:[self defaults]]) [stores addObject:[self defaults]];
    } @catch (NSException *exception) {
    }
    return stores;
}

- (void)writeHostSourceURLs {
    // 新版 LC 若把源列表改成 Data/JSON 等未知类型，只读不写，
    // 免把原生界面加的源冲掉。
    for (NSUserDefaults *store in [self hostSourceStores]) {
        id value = [store objectForKey:@"LCAltStoreSourceURLs"];
        if (value != nil && ![value isKindOfClass:[NSArray class]] &&
            ![value isKindOfClass:[NSString class]]) {
            return;
        }
    }
    // 增量同步，不全量覆盖：只把插件新加的源加进宿主列表、插件删掉
    // 的源从宿主列表移除；LC 原生界面里加/删的源不被插件覆盖/复活。
    // 停用只是插件内状态，宿主列表保留该源。读写同一组 defaults 域，
    // 删除时各域一起清，不留旧域把删掉的源复活。
    NSMutableArray<NSString *> *desired = [NSMutableArray array];
    @synchronized (self) {
        for (NSDictionary *record in _records) {
            if (LCNPSBBool(record[@"isLocalFile"], NO)) continue;
            NSString *url = LCNPSBString(record[@"urlString"]);
            if (url.length > 0 && ![desired containsObject:url]) [desired addObject:url];
        }
    }
    id storedSynced = [self storedObjectForKey:LCNPSBHostSyncedKey];
    NSArray<NSString *> *lastSynced =
        [storedSynced isKindOfClass:[NSArray class]] ? storedSynced : @[];
    NSMutableArray<NSString *> *merged =
        [[self hostSourceURLs] mutableCopy];
    for (NSString *url in lastSynced) {
        if (![desired containsObject:url]) [merged removeObject:url];
    }
    for (NSString *url in desired) {
        if (![lastSynced containsObject:url] && ![merged containsObject:url]) {
            [merged addObject:url];
        }
    }
    @try {
        for (NSUserDefaults *store in [self hostSourceStores]) {
            [store setObject:merged forKey:@"LCAltStoreSourceURLs"];
        }
    } @catch (NSException *exception) {
    }
    [self storeObject:desired forKey:LCNPSBHostSyncedKey];
}

- (void)saveRecords {
    NSMutableArray *plain = [NSMutableArray array];
    @synchronized (self) {
        for (NSDictionary *record in _records) [plain addObject:[record copy]];
    }
    [self storeObject:plain forKey:LCNPSBRecordsKey];
    [self writeHostSourceURLs];
}

/// 源 record 工厂：新建源字典只此一处构造（本地源额外
/// 字段由调用方补），字段增减不漏改某条添加路径。
- (NSMutableDictionary *)newSourceRecordWithURLString:(NSString *)urlString
                                          isLocalFile:(BOOL)isLocalFile {
    return [@{
        @"id": [NSUUID UUID].UUIDString,
        @"urlString": urlString ?: @"",
        @"isLocalFile": @(isLocalFile),
        @"enabled": @YES,
        @"addedAt": @([NSDate date].timeIntervalSince1970),
    } mutableCopy];
}

- (NSMutableDictionary *)recordWithID:(NSString *)recordID {
    @synchronized (self) {
        for (NSMutableDictionary *record in _records) {
            if ([record[@"id"] isEqualToString:recordID]) return record;
        }
    }
    return nil;
}

- (NSMutableDictionary *)recordWithNormalizedURL:(NSString *)urlString {
    NSString *key = LCNPSBNormalizedSourceURLKey(urlString);
    if (key.length == 0) return nil;
    for (NSMutableDictionary *record in _records) {
        if ([LCNPSBNormalizedSourceURLKey(record[@"urlString"])
                isEqualToString:key]) {
            return record;
        }
    }
    return nil;
}

// 现行默认源与已被替换的旧默认源都算：旧源的已删记录要能挡住
// 宿主同步加回，手动重新添加旧源也要能清掉已删记录。
- (BOOL)isDefaultSourceURL:(NSString *)urlString {
    NSString *key = LCNPSBNormalizedSourceURLKey(urlString);
    if (key.length == 0) return NO;
    for (NSString *url in LCNPSBDefaultSourceURLs()) {
        if ([LCNPSBNormalizedSourceURLKey(url) isEqualToString:key]) {
            return YES;
        }
    }
    for (NSString *url in LCNPSBLegacyDefaultSourceURLs()) {
        if ([LCNPSBNormalizedSourceURLKey(url) isEqualToString:key]) {
            return YES;
        }
    }
    return NO;
}

- (NSMutableSet<NSString *> *)removedDefaultSourceKeys {
    NSMutableSet<NSString *> *keys = [NSMutableSet set];
    id stored = [self storedObjectForKey:LCNPSBRemovedDefaultSourcesKey];
    if ([stored isKindOfClass:[NSArray class]]) {
        for (id item in stored) {
            NSString *key = LCNPSBNormalizedSourceURLKey(LCNPSBString(item));
            if (key.length > 0) [keys addObject:key];
        }
    }
    return keys;
}

- (BOOL)isRemovedDefaultSourceURL:(NSString *)urlString {
    if (![self isDefaultSourceURL:urlString]) return NO;
    return [[self removedDefaultSourceKeys]
        containsObject:LCNPSBNormalizedSourceURLKey(urlString)];
}

- (void)rememberRemovedDefaultSourceURL:(NSString *)urlString {
    if (![self isDefaultSourceURL:urlString]) return;
    NSMutableSet<NSString *> *keys = [self removedDefaultSourceKeys];
    [keys addObject:LCNPSBNormalizedSourceURLKey(urlString)];
    [self storeObject:[keys allObjects]
               forKey:LCNPSBRemovedDefaultSourcesKey];
}

- (void)clearRemovedDefaultSourceURL:(NSString *)urlString {
    if (![self isDefaultSourceURL:urlString]) return;
    NSMutableSet<NSString *> *keys = [self removedDefaultSourceKeys];
    if (![keys containsObject:LCNPSBNormalizedSourceURLKey(urlString)]) {
        return;
    }
    [keys removeObject:LCNPSBNormalizedSourceURLKey(urlString)];
    [self storeObject:[keys allObjects]
               forKey:LCNPSBRemovedDefaultSourcesKey];
}

// 默认源只补齐一次：已有同链接不重复加，用户删过的默认源
// 不加回；补齐后置标记，之后增删全听用户的。
// v2 迁移：旧 GuoDuo/DouDuo 默认源从列表移除、记入已删名单
// （宿主同步残留也不加回），OneDuo 官方源补到旧源原位置；
// 两个旧源都被用户删过说明不要这一家，OneDuo 也不补。
- (BOOL)seedDefaultSourcesIfNeeded {
    if (LCNPSBBool([self storedObjectForKey:LCNPSBDefaultSourcesSeededKey],
                   NO)) {
        return NO;
    }
    NSMutableSet<NSString *> *removed = [self removedDefaultSourceKeys];
    BOOL changed = NO;
    NSUInteger legacyIndex = NSNotFound;
    BOOL legacyAllRemoved = YES;
    for (NSString *url in LCNPSBLegacyDefaultSourceURLs()) {
        NSString *key = LCNPSBNormalizedSourceURLKey(url);
        if (![removed containsObject:key]) legacyAllRemoved = NO;
        [removed addObject:key];
        NSMutableDictionary *record = [self recordWithNormalizedURL:url];
        if (record != nil) {
            @synchronized (self) {
                NSUInteger index = [_records indexOfObject:record];
                if (index != NSNotFound &&
                    (legacyIndex == NSNotFound || index < legacyIndex)) {
                    legacyIndex = index;
                }
                [_records removeObject:record];
                NSMutableDictionary *metaCopy = [_metadata mutableCopy];
                [metaCopy removeObjectForKey:record[@"id"]];
                _metadata = metaCopy;
            }
            changed = YES;
        }
    }
    [self storeObject:[removed allObjects]
               forKey:LCNPSBRemovedDefaultSourcesKey];
    for (NSString *url in LCNPSBDefaultSourceURLs()) {
        if ([removed containsObject:LCNPSBNormalizedSourceURLKey(url)]) {
            continue;
        }
        if (legacyAllRemoved &&
            [url isEqualToString:@"https://dl.oneduo.app/source.json"]) {
            continue;
        }
        if ([self recordWithNormalizedURL:url] != nil) continue;
        NSMutableDictionary *record =
            [self newSourceRecordWithURLString:url isLocalFile:NO];
        [self applySavedActivationToRecord:record];
        [self applyBlacklistCooldownToRecord:record];
        @synchronized (self) {
            if (legacyIndex != NSNotFound &&
                legacyIndex <= _records.count) {
                [_records insertObject:record atIndex:legacyIndex];
                legacyIndex++;
            } else {
                [_records addObject:record];
            }
        }
        changed = YES;
    }
    if (changed && _metadata != nil) {
        [self storeObject:[_metadata copy] forKey:LCNPSBMetadataKey];
    }
    [self storeObject:@YES forKey:LCNPSBDefaultSourcesSeededKey];
    return changed;
}

- (void)loadIfNeeded {
    [self loadIfNeededWithCompletion:nil];
}

- (void)loadIfNeededWithCompletion:(void (^)(void))completion {
    if (_cacheLoaded) {
        if (completion != nil) completion();
        return;
    }
    if (completion != nil) [_loadCompletions addObject:[completion copy]];
    if (_loaded) return;
    _loaded = YES;
    @try {
        id storedRecords = [self storedObjectForKey:LCNPSBRecordsKey];
        if ([storedRecords isKindOfClass:[NSArray class]]) {
            for (id item in storedRecords) {
                if ([item isKindOfClass:[NSDictionary class]]) {
                    @synchronized (self) { [_records addObject:[item mutableCopy]]; }
                }
            }
        }
        id storedMetadata = [self storedObjectForKey:LCNPSBMetadataKey];
        if ([storedMetadata isKindOfClass:[NSDictionary class]]) {
            _metadata = [storedMetadata mutableCopy];
        }
        // 已激活登记：旧记录带解锁码的先登记；删过又加回的按登记恢复
        // UDID/解锁码/商店标记，首刷就带 UDID 读取已激活状态，不用再激活。
        BOOL changed = NO;
        for (NSMutableDictionary *record in _records) {
            NSString *code = LCNPSBString(record[@"unlockCode"]);
            NSString *udid = LCNPSBString(record[@"udid"]) ?:
                LCNPSBString([self storedObjectForKey:LCNPSBUDIDKey]);
            if (code.length > 0 && udid.length > 0) {
                if (LCNPSBString(record[@"udid"]).length == 0) {
                    record[@"udid"] = udid;
                }
                [self rememberActivationForRecord:record udid:udid code:code];
            }
            [self applyBlacklistCooldownToRecord:record];
            if ([self applySavedActivationToRecord:record]) {
                [record removeObjectForKey:@"etag"];
                [record removeObjectForKey:@"lastModified"];
                record[@"lastFetchedAt"] = @0;
                changed = YES;
            }
        }
        // 插件在 LC 宿主内：LC 已添加的源直接进列表，不让大哥再导入一遍。
        // 用户删过的默认源例外：宿主列表残留也不自动加回。
        for (NSString *url in [self hostSourceURLs]) {
            if ([self isRemovedDefaultSourceURL:url]) continue;
            if ([self recordWithNormalizedURL:url] == nil) {
                NSMutableDictionary *record =
            [self newSourceRecordWithURLString:url isLocalFile:NO];
                [self applySavedActivationToRecord:record];
                [self applyBlacklistCooldownToRecord:record];
                @synchronized (self) { [_records addObject:record]; }
                changed = YES;
            }
        }
        // 默认源首次补齐（已有不重复、删过不加回），之后不再自动增删。
        if ([self seedDefaultSourcesIfNeeded]) changed = YES;
        if (changed) [self saveRecords];
    } @catch (NSException *exception) {
    }
    [self refreshInstalled];
    // 后台读缓存只用调度时快照（record 逐份 copy + metadata
    // 整表 copy），不回读 _records/_payloads/_metadata 本体。
    NSMutableArray<NSDictionary *> *loadRecordSnapshots =
        [NSMutableArray array];
    NSDictionary *loadMetadataSnapshots = nil;
    @synchronized (self) {
        for (NSDictionary *record in _records) {
            [loadRecordSnapshots addObject:[record copy]];
        }
        loadMetadataSnapshots = [_metadata copy];
    }
    dispatch_async(_workQueue, ^{
        for (NSDictionary *record in loadRecordSnapshots) {
            NSData *data = [self cachedPayloadDataForRecord:record];
            if (data.length > 0) {
                NSString *fallbackName = [self sourceNameForRecord:record
                    payload:nil
                    metadata:loadMetadataSnapshots[record[@"id"]]];
                NSDictionary *payload = [self parseSourceData:data
                                                 fallbackName:fallbackName
                                                        error:NULL];
                if (payload != nil) {
                    // 缓存已是拉黑提示页但有好目录备份：目录用
                    // 备份参与搜索/更新判定，只标记冷却。备份也
                    // 没有（run72 已覆盖且无备份）就只能等解除
                    // 拉黑后刷新，聚合条目暂时回不来。
                    NSString *blacklist =
                        [self blacklistMessageInPayload:payload];
                    if (blacklist.length > 0) {
                        NSDictionary *good =
                            [self goodCachedPayloadForRecord:record
                                                fallbackName:fallbackName];
                        if (good != nil) payload = good;
                    } else if ([payload[@"apps"] count] > 0 &&
                               [self goodCachedPayloadForRecord:record
                                                   fallbackName:fallbackName] == nil) {
                        // 旧好缓存补一份备份，之后拉黑覆盖不了。
                        [data writeToURL:
                            [self goodPayloadCacheURLForRecord:record]
                              atomically:YES];
                    }
                    [self setPayload:payload forRecordID:record[@"id"]];
                    // 旧版本缓存里已是拉黑提示页：启动即进冷却，
                    // 不等再拉一次才发现（那一次正是要避免的）。
                    if (blacklist.length > 0) {
                        dispatch_async(dispatch_get_main_queue(), ^{
                            NSMutableDictionary *target =
                                [self recordWithID:record[@"id"]];
                            if (target != nil) {
                                [self markBlacklistCooldownForRecord:target
                                                             message:blacklist];
                            }
                        });
                    }
                }
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_cacheLoaded = YES;
            [self rebuildCatalog];
            [self autoRefreshIfNeeded];
            NSArray *completions = [self->_loadCompletions copy];
            [self->_loadCompletions removeAllObjects];
            for (void (^done)(void) in completions) done();
        });
    });
}

- (NSURL *)payloadCacheURLForRecord:(NSDictionary *)record {
    NSURL *directory = LCNPSBSubdirectory(@"SourceCache");
    return [directory URLByAppendingPathComponent:
        [NSString stringWithFormat:@"%@.json", record[@"id"] ?: @"unknown"]];
}

- (NSData *)cachedPayloadDataForRecord:(NSDictionary *)record {
    return [NSData dataWithContentsOfURL:[self payloadCacheURLForRecord:record]];
}

- (NSURL *)goodPayloadCacheURLForRecord:(NSDictionary *)record {
    NSURL *directory = LCNPSBSubdirectory(@"SourceCache");
    return [directory URLByAppendingPathComponent:
        [NSString stringWithFormat:@"%@.good.json",
            record[@"id"] ?: @"unknown"]];
}

- (NSDictionary *)goodCachedPayloadForRecord:(NSDictionary *)record {
    return [self goodCachedPayloadForRecord:record
        fallbackName:[self sourceNameForRecord:record]];
}

/// 快照版：fallback 名由调用方调度时取好，后台不回读本体。
- (NSDictionary *)goodCachedPayloadForRecord:(NSDictionary *)record
                                fallbackName:(NSString *)fallbackName {
    NSData *data = [NSData dataWithContentsOfURL:
        [self goodPayloadCacheURLForRecord:record]];
    if (data.length == 0) return nil;
    NSDictionary *payload = [self parseSourceData:data
        fallbackName:fallbackName error:NULL];
    if (payload == nil ||
        [self blacklistMessageInPayload:payload].length > 0 ||
        [payload[@"apps"] count] == 0) {
        return nil;
    }
    return payload;
}

#pragma mark 源解析

- (NSString *)cleanStoreSourceName:(NSString *)name {
    NSString *result = name ?: @"未命名源";
    NSArray<NSString *> *suffixes = @[
        @"官方源-解锁更多好玩的app", @"官方源", @"自签源", @"-解锁更多好玩的app",
    ];
    for (NSString *suffix in suffixes) {
        if ([result hasSuffix:suffix] && result.length > suffix.length) {
            result = [result substringToIndex:result.length - suffix.length];
            break;
        }
    }
    if ([result isEqualToString:@"聚合"]) return result;
    return LCNPSBTrim(result).length > 0 ? LCNPSBTrim(result) : name;
}

- (NSString *)cleanStoreAppName:(NSString *)name
                        version:(NSString **)version {
    NSString *result = name ?: @"";
    // 91/聚合类商店名尾巴：丨版本号、|日期、🆕 等只清尾巴，地区后缀保留。
    static NSRegularExpression *regex = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        regex = [NSRegularExpression
            regularExpressionWithPattern:@"[丨|]\\s*(?:🆕\\s*)?v?(\\d+\\.\\d+(?:\\.\\d+){0,3})\\s*$"
                                 options:0 error:NULL];
    });
    NSTextCheckingResult *match = [regex firstMatchInString:result options:0
                                                       range:NSMakeRange(0, result.length)];
    if (match != nil) {
        if (version != NULL && match.numberOfRanges > 1) {
            *version = [result substringWithRange:[match rangeAtIndex:1]];
        }
        result = [result substringToIndex:match.range.location];
    }
    result = [result stringByReplacingOccurrencesOfString:@"🆕" withString:@""];
    return LCNPSBTrim(result).length > 0 ? LCNPSBTrim(result) : name;
}

- (NSDictionary *)parseVersion:(NSDictionary *)raw {
    NSString *version = LCNPSBString(raw[@"version"]);
    NSString *downloadURL = LCNPSBString(raw[@"downloadURL"]) ?:
                            LCNPSBString(raw[@"downloadUrl"]);
    if (version.length == 0 || downloadURL == nil) return nil;
    NSMutableDictionary *result = [@{
        @"version": version,
        @"downloadURL": downloadURL,
    } mutableCopy];
    NSString *build = LCNPSBString(raw[@"buildVersion"]);
    NSString *date = LCNPSBString(raw[@"date"]);
    NSNumber *size = LCNPSBNumber(raw[@"size"]);
    NSString *notes = LCNPSBString(raw[@"localizedDescription"]) ?:
                      LCNPSBString(raw[@"versionDescription"]);
    NSString *minOS = LCNPSBString(raw[@"minOSVersion"]);
    if (build.length > 0) result[@"buildVersion"] = build;
    if (date.length > 0) result[@"date"] = date;
    if (size != nil) result[@"size"] = size;
    if (notes.length > 0) result[@"localizedDescription"] = notes;
    if (minOS.length > 0) result[@"minOSVersion"] = minOS;
    result[@"locked"] = @(LCNPSBBool(raw[@"locked"], NO));
    return result;
}

- (NSDictionary *)parseApp:(NSDictionary *)raw {
    if (![raw isKindOfClass:[NSDictionary class]]) return nil;
    NSString *rawBundleID = LCNPSBString(raw[@"bundleIdentifier"]) ?:
                            LCNPSBString(raw[@"bundleID"]) ?:
                            LCNPSBString(raw[@"bundleId"]);
    NSString *appName = LCNPSBString(raw[@"name"]);
    NSString *iconURL = LCNPSBString(raw[@"iconURL"]) ?: LCNPSBString(raw[@"iconUrl"]);
    NSString *lockValue = LCNPSBString(raw[@"lock"]);
    BOOL locked = [lockValue isEqualToString:@"1"] ||
                  [lockValue.lowercaseString isEqualToString:@"true"];
    BOOL isStoreApp = NO;
    NSString *bundleID = rawBundleID;
    if (bundleID.length > 0) {
        isStoreApp = lockValue != nil;
    } else if (appName.length > 0) {
        NSString *seed = [NSString stringWithFormat:@"%@|%@|%@|%@",
            appName, iconURL ?: @"", LCNPSBString(raw[@"version"]) ?: @"",
            LCNPSBNumber(raw[@"size"]) ?: @0];
        bundleID = LCNPSBHashID(@"sb.store.", seed);
        isStoreApp = YES;
    } else {
        return nil;
    }
    NSMutableArray *versions = [NSMutableArray array];
    id rawVersions = raw[@"versions"];
    if ([rawVersions isKindOfClass:[NSArray class]]) {
        for (id item in rawVersions) {
            if ([item isKindOfClass:[NSDictionary class]]) {
                NSDictionary *version = [self parseVersion:item];
                if (version != nil) [versions addObject:version];
            }
        }
    } else if ([rawVersions isKindOfClass:[NSDictionary class]]) {
        NSDictionary *version = [self parseVersion:rawVersions];
        if (version != nil) [versions addObject:version];
    }
    if (versions.count == 0) {
        NSString *legacyVersion = LCNPSBString(raw[@"version"]);
        NSString *legacyURL = LCNPSBString(raw[@"downloadURL"]) ?:
                              LCNPSBString(raw[@"downloadUrl"]);
        if (legacyVersion.length > 0 && legacyURL.length > 0) {
            NSMutableDictionary *version = [@{
                @"version": legacyVersion, @"downloadURL": legacyURL, @"locked": @NO,
            } mutableCopy];
            NSString *build = LCNPSBString(raw[@"buildVersion"]);
            NSString *date = LCNPSBString(raw[@"versionDate"]) ?: LCNPSBString(raw[@"date"]);
            NSNumber *size = LCNPSBNumber(raw[@"size"]);
            NSString *notes = LCNPSBString(raw[@"versionDescription"]);
            NSString *minOS = LCNPSBString(raw[@"minOSVersion"]);
            if (build.length > 0) version[@"buildVersion"] = build;
            if (date.length > 0) version[@"date"] = date;
            if (size != nil) version[@"size"] = size;
            if (notes.length > 0) version[@"localizedDescription"] = notes;
            if (minOS.length > 0) version[@"minOSVersion"] = minOS;
            [versions addObject:version];
        } else if (legacyVersion.length > 0 && (locked || lockValue != nil)) {
            NSMutableDictionary *version = [@{
                @"version": legacyVersion, @"downloadURL": @"", @"locked": @YES,
            } mutableCopy];
            NSNumber *size = LCNPSBNumber(raw[@"size"]);
            if (size != nil) version[@"size"] = size;
            [versions addObject:version];
            locked = YES;
        }
    }
    NSDictionary *latest = versions.firstObject;
    if (latest != nil && [self isValidDownloadURL:latest[@"downloadURL"]]) {
        locked = NO;
    }
    NSString *displayName = appName ?: bundleID;
    if (isStoreApp && appName.length > 0) {
        NSString *recoveredVersion = nil;
        displayName = [self cleanStoreAppName:appName version:&recoveredVersion];
        if (versions.count == 0 && locked && recoveredVersion.length > 0) {
            [versions addObject:@{@"version": recoveredVersion,
                                   @"downloadURL": @"", @"locked": @YES}];
        }
    }
    NSMutableArray<NSString *> *screenshots = [NSMutableArray array];
    id rawScreenshots = raw[@"screenshotURLs"] ?: raw[@"screenshots"];
    if ([rawScreenshots isKindOfClass:[NSArray class]]) {
        for (id item in rawScreenshots) {
            NSString *url = LCNPSBString(item);
            if (url.length == 0 && [item isKindOfClass:[NSDictionary class]]) {
                url = LCNPSBString(item[@"imageURL"]) ?: LCNPSBString(item[@"url"]);
            }
            if (url.length > 0) [screenshots addObject:url];
        }
    } else if (LCNPSBString(rawScreenshots).length > 0) {
        [screenshots addObject:LCNPSBString(rawScreenshots)];
    }
    NSMutableDictionary *result = [@{
        @"name": displayName,
        @"bundleIdentifier": bundleID,
        @"versions": versions,
        @"screenshotURLs": screenshots,
        @"locked": @(locked),
        @"isStoreApp": @(isStoreApp),
    } mutableCopy];
    NSString *developer = LCNPSBString(raw[@"developerName"]);
    NSString *subtitle = LCNPSBString(raw[@"subtitle"]);
    NSString *description = LCNPSBString(raw[@"localizedDescription"]) ?:
                            LCNPSBString(raw[@"versionDescription"]);
    NSString *tint = LCNPSBString(raw[@"tintColor"]);
    NSString *category = LCNPSBString(raw[@"category"]);
    if (category.length == 0 && [raw[@"categories"] isKindOfClass:[NSArray class]]) {
        category = LCNPSBString([raw[@"categories"] firstObject]);
    }
    if (developer.length > 0) result[@"developerName"] = developer;
    if (subtitle.length > 0) result[@"subtitle"] = subtitle;
    if (description.length > 0) result[@"localizedDescription"] = description;
    if (iconURL.length > 0) result[@"iconURL"] = iconURL;
    if (tint.length > 0) result[@"tintColor"] = tint;
    if (category.length > 0) result[@"category"] = category;
    // 解锁/购买地址字段拼写各后端不一（照三合一变体表）：
    // 只认 unlockURL/payURL 时，变体源的解锁地址被丢、兑换
    // 退回源地址、购买按钮也拿不到链接。
    NSString *appUnlock = nil;
    for (NSString *key in @[@"unlockURL", @"unlockUrl", @"unlock_url",
                            @"unlockLink", @"redeemURL", @"redeem_url",
                            @"activationURL", @"activation_url"]) {
        appUnlock = LCNPSBString(raw[key]);
        if (appUnlock.length > 0) break;
    }
    if (appUnlock.length > 0) result[@"unlockURL"] = appUnlock;
    NSString *appPay = nil;
    for (NSString *key in @[@"payURL", @"payUrl", @"pay_url",
                            @"buyURL", @"buyUrl", @"buy_url",
                            @"purchaseURL", @"purchase_url"]) {
        appPay = LCNPSBString(raw[key]);
        if (appPay.length > 0) break;
    }
    if (appPay.length > 0) result[@"payURL"] = appPay;
    return result;
}

- (BOOL)isValidDownloadURL:(NSString *)raw {
    NSURL *url = [NSURL URLWithString:LCNPSBTrim(raw ?: @"")];
    NSString *scheme = url.scheme.lowercaseString;
    return url.host.length > 0 &&
        ([scheme isEqualToString:@"https"] || [scheme isEqualToString:@"http"]);
}

- (NSDictionary *)parseSourceDictionary:(NSDictionary *)raw fallbackName:(NSString *)fallbackName {
    NSMutableArray *apps = [NSMutableArray array];
    NSMutableDictionary<NSString *, NSNumber *> *seen = [NSMutableDictionary dictionary];
    NSInteger skipped = 0;
    id rawApps = raw[@"apps"];
    if ([rawApps isKindOfClass:[NSArray class]]) {
        for (id item in rawApps) {
            NSDictionary *app = [self parseApp:item];
            if (app == nil) { skipped++; continue; }
            NSMutableDictionary *mutableApp = [app mutableCopy];
            NSString *bundleID = mutableApp[@"bundleIdentifier"];
            NSInteger count = [seen[bundleID] integerValue];
            seen[bundleID] = @(count + 1);
            if (count > 0) {
                mutableApp[@"bundleIdentifier"] =
                    [NSString stringWithFormat:@"%@.%ld", bundleID, (long)(count + 1)];
            }
            [apps addObject:mutableApp];
        }
    }
    NSString *identifier = LCNPSBString(raw[@"identifier"]);
    NSString *name = LCNPSBString(raw[@"name"]) ?: identifier ?: fallbackName ?: @"未命名源";
    NSString *unlockURL = nil;
    for (NSString *key in @[@"unlockURL", @"unlockUrl", @"unlock_url",
                            @"unlockLink", @"redeemURL", @"redeem_url",
                            @"activationURL", @"activation_url"]) {
        unlockURL = LCNPSBString(raw[key]);
        if (unlockURL.length > 0) break;
    }
    NSString *payURL = nil;
    for (NSString *key in @[@"payURL", @"payUrl", @"pay_url",
                            @"buyURL", @"buyUrl", @"buy_url",
                            @"purchaseURL", @"purchase_url"]) {
        payURL = LCNPSBString(raw[key]);
        if (payURL.length > 0) break;
    }
    // 源级没给、应用级给了：继承第一个应用的解锁/购买地址，
    // 不然解锁页拿不到模板、购买按钮不出现或打开错地址。
    if (unlockURL.length == 0 || payURL.length == 0) {
        for (NSDictionary *app in apps) {
            if (unlockURL.length == 0) {
                unlockURL = LCNPSBString(app[@"unlockURL"]);
            }
            if (payURL.length == 0) payURL = LCNPSBString(app[@"payURL"]);
            if (unlockURL.length > 0 && payURL.length > 0) break;
        }
    }
    BOOL isStore = unlockURL.length > 0 || payURL.length > 0;
    if (!isStore) {
        for (NSDictionary *app in apps) {
            if (LCNPSBBool(app[@"isStoreApp"], NO)) { isStore = YES; break; }
        }
    }
    if (isStore) name = [self cleanStoreSourceName:name];
    NSMutableDictionary *result = [@{
        @"name": name,
        @"apps": apps,
        @"skippedApps": @(skipped),
        @"isStore": @(isStore),
    } mutableCopy];
    NSString *subtitle = LCNPSBString(raw[@"subtitle"]);
    NSString *description = LCNPSBString(raw[@"description"]);
    NSString *iconURL = LCNPSBString(raw[@"iconURL"]) ?:
                        LCNPSBString(raw[@"iconUrl"]) ?:
                        LCNPSBString(raw[@"sourceicon"]);
    NSString *tint = LCNPSBString(raw[@"tintColor"]);
    NSString *message = LCNPSBString(raw[@"message"]);
    if (identifier.length > 0) result[@"identifier"] = identifier;
    if (subtitle.length > 0) result[@"subtitle"] = subtitle;
    if (description.length > 0) result[@"description"] = description;
    if (iconURL.length > 0) result[@"iconURL"] = iconURL;
    // 源自带封面图（AltSource headerImage）：源页横幅优先用它，
    // 这是他默认那张的来源，不是插件内置图。
    NSString *headerImage = LCNPSBString(raw[@"headerImage"]) ?:
                            LCNPSBString(raw[@"headerImageURL"]) ?:
                            LCNPSBString(raw[@"header_image"]);
    if (headerImage.length > 0) result[@"headerImage"] = headerImage;
    if (tint.length > 0) result[@"tintColor"] = tint;
    if (message.length > 0) result[@"message"] = message;
    if (unlockURL.length > 0) result[@"unlockURL"] = unlockURL;
    if (payURL.length > 0) result[@"payURL"] = payURL;
    NSString *website = LCNPSBString(raw[@"website"]) ?:
                        LCNPSBString(raw[@"homepage"]) ?:
                        LCNPSBString(raw[@"webSite"]);
    if (website.length > 0) result[@"website"] = website;
    return result;
}

- (NSDictionary *)parseSourceData:(NSData *)data
                     fallbackName:(NSString *)fallbackName
                            error:(NSString **)errorMessage {
    @try {
        NSData *bytes = data;
        if (bytes.length >= 3) {
            const unsigned char *head = bytes.bytes;
            if (head[0] == 0xEF && head[1] == 0xBB && head[2] == 0xBF) {
                bytes = [bytes subdataWithRange:NSMakeRange(3, bytes.length - 3)];
            }
        }
        if (bytes.length == 0) {
            if (errorMessage != NULL) *errorMessage = @"源返回了空内容";
            return nil;
        }
        NSString *head = [[NSString alloc]
            initWithData:[bytes subdataWithRange:NSMakeRange(0, MIN(bytes.length, 4096))]
                encoding:NSUTF8StringEncoding] ?: @"";
        NSString *trimmedHead = LCNPSBTrim(head);
        if ([trimmedHead hasPrefix:@"<"]) {
            if (errorMessage != NULL) {
                *errorMessage = @"该地址返回的是网页，不是源数据。请填写 AltSource 的 JSON 地址（通常以 .json 结尾）";
            }
            return nil;
        }
        id json = [NSJSONSerialization JSONObjectWithData:bytes options:0 error:NULL];
        if ([json isKindOfClass:[NSArray class]]) {
            NSDictionary *payload = [self parseSourceDictionary:
                @{@"name": fallbackName ?: @"未命名源", @"apps": json}
                fallbackName:fallbackName];
            if ([payload[@"apps"] count] == 0) {
                if (errorMessage != NULL) *errorMessage = @"源里没有可识别的应用条目";
                return nil;
            }
            return payload;
        }
        if ([json isKindOfClass:[NSDictionary class]]) {
            NSDictionary *payload = [self parseSourceDictionary:json fallbackName:fallbackName];
            if ([payload[@"apps"] count] > 0) return payload;
            id wrapped = json[@"source"];
            if ([wrapped isKindOfClass:[NSDictionary class]]) {
                payload = [self parseSourceDictionary:wrapped fallbackName:fallbackName];
                if ([payload[@"apps"] count] > 0) return payload;
            }
            if (errorMessage != NULL) *errorMessage = @"源里没有可识别的应用条目";
            return nil;
        }
        NSString *full = [[NSString alloc] initWithData:bytes encoding:NSUTF8StringEncoding] ?: @"";
        if ([full containsString:@"Package:"] && [full containsString:@"Filename:"]) {
            if (errorMessage != NULL) {
                *errorMessage = @"这是 Cydia/Sileo 源格式，只支持 AltStore/SideStore 的 JSON 源";
            }
        } else if (errorMessage != NULL) {
            *errorMessage = @"该地址不是 AltSource 源格式";
        }
        return nil;
    } @catch (NSException *exception) {
        if (errorMessage != NULL) *errorMessage = @"源数据解析失败";
        return nil;
    }
}

#pragma mark 垃圾过滤与目录

- (NSString *)junkReasonForApp:(NSDictionary *)app {
    NSString *name = LCNPSBTrim(app[@"name"] ?: @"");
    if (name.length == 0) return @"占位条目";
    NSString *lower = name.lowercaseString;
    static NSSet *placeholders = nil;
    static NSArray *certTokens = nil, *blockerTokens = nil, *promoTokens = nil;
    static dispatch_once_t junkOnce;
    dispatch_once(&junkOnce, ^{
        placeholders = [NSSet setWithArray:
            @[@"test", @"demo", @"示例", @"样本", @"未命名", @"unknown", @"null", @"暂无"]];
        certTokens = @[@"p12", @"个人证书", @"企业证书", @"证书购买",
            @"购买证书", @"出售证书", @"证书出售", @"卖证书",
            @"证书批发", @"批发证书", @"证书零售", @"共享证书",
            @"独享证书", @"证书定制", @"定制证书", @"证书卡密",
            @"卡密证书", @"二次认证", @"爱锋助手"];
        blockerTokens = @[@"拦截", @"屏蔽", @"去广告", @"无广告", @"过滤", @"净化"];
        promoTokens = @[@"推广", @"加群", @"进群", @"联系客服", @"客服微信",
            @"微信客服", @"加微信", @"qq群", @"扫码进群", @"兼职",
            @"刷单", @"日赚", @"月入", @"免费领取", @"领取红包",
            @"博彩", @"赌博", @"代理加盟", @"招代理", @"加vx",
            @"点下载", @"点击下载"];
    });
    // 强身份：真实包名 + 有未锁定的有效下载链接。这类正规应用
    // 不因名称里带「测试/推广/广告」等词被误杀（如网络测试工具、
    // 广告拦截类应用）；名称词过滤只对身份弱的条目生效。
    NSString *bundleID = app[@"bundleIdentifier"] ?: @"";
    BOOL hasDownloadable = NO;
    for (NSDictionary *version in app[@"versions"] ?: @[]) {
        if (!LCNPSBBool(version[@"locked"], NO) &&
            [self isValidDownloadURL:version[@"downloadURL"]]) {
            hasDownloadable = YES;
            break;
        }
    }
    BOOL strongIdentity = bundleID.length > 0 &&
        ![bundleID hasPrefix:@"sb.store."] && hasDownloadable;
    if ([placeholders containsObject:lower]) return @"占位条目";
    if (!strongIdentity &&
        ([lower containsString:@"测试"] || [lower containsString:@"占位"] ||
         [lower containsString:@"placeholder"])) return @"占位条目";
    NSString *haystack = [[NSString stringWithFormat:@"%@ %@",
        name, app[@"subtitle"] ?: @""] lowercaseString];
    BOOL realIdentity = !LCNPSBBool(app[@"isStoreApp"], NO) &&
        ![bundleID hasPrefix:@"sb.store."] &&
        [[self latestVersionForApp:app][@"size"] longLongValue] > 0;
    if (!realIdentity) {
        for (NSString *token in certTokens) {
            if ([haystack containsString:token]) return @"证书贩卖";
        }
        if ([haystack containsString:@"已破解"]) {
            for (NSString *token in @[@"认证", @"证书", @"爱锋", @"签名", @"助手", @"p12"]) {
                if ([haystack containsString:token]) return @"证书贩卖";
            }
        }
    }
    BOOL blockerContext = NO;
    for (NSString *token in blockerTokens) {
        if ([haystack containsString:token]) blockerContext = YES;
    }
    // 推广词要结合其他垃圾信号才过滤：占位/商店身份、无可下载
    // 链接或大小为 0。强身份条目（真实包名+可下载）一律放行。
    NSDictionary *firstVersion = [self latestVersionForApp:app];
    BOOL weakSignals = LCNPSBBool(app[@"isStoreApp"], NO) ||
        bundleID.length == 0 || [bundleID hasPrefix:@"sb.store."] ||
        !hasDownloadable ||
        (firstVersion[@"size"] != nil &&
         [firstVersion[@"size"] longLongValue] == 0);
    if (!strongIdentity && weakSignals) {
        for (NSString *token in promoTokens) {
            if ([haystack containsString:token]) return @"推广广告";
        }
        if (!blockerContext && [haystack containsString:@"广告"]) {
            return @"推广广告";
        }
        if ([haystack containsString:@"公告"] &&
            ([haystack containsString:@"【"] || [haystack containsString:@"["] ||
             [haystack containsString:@"下载"] || [haystack containsString:@"客服"])) {
            return @"推广广告";
        }
    }
    NSDictionary *latest = [self latestVersionForApp:app];
    if (latest == nil || LCNPSBTrim(latest[@"version"] ?: @"").length == 0) {
        return @"无版本";
    }
    if (LCNPSBBool(app[@"isStoreApp"], NO) &&
        ([latest[@"version"] isEqualToString:@"114514"] ||
         [latest[@"version"] isEqualToString:@"114.514"])) return @"占位条目";
    // 有任一可下载版本就不算残缺：首个版本锁定/无链接/大小 0
    // 不能把整条过滤掉，已装应用的更新更不能被挡。
    NSDictionary *downloadable = [self downloadableVersionForApp:app];
    if (downloadable != nil) return nil;
    BOOL awaitingUnlock = LCNPSBBool(app[@"locked"], NO);
    for (NSDictionary *version in app[@"versions"] ?: @[]) {
        if (LCNPSBBool(version[@"locked"], NO)) awaitingUnlock = YES;
    }
    if (!awaitingUnlock) return @"无下载链接";
    if (latest[@"size"] != nil && [latest[@"size"] longLongValue] == 0) {
        return @"大小为 0";
    }
    return nil;
}

- (NSDictionary *)entryForApp:(NSDictionary *)app
                       record:(NSDictionary *)record
                      payload:(NSDictionary *)payload
                   sourceName:(NSString *)sourceName
                   sourceRank:(NSInteger)sourceRank
                    flatIndex:(NSInteger)flatIndex {
    // 后台重建专用：record/payload/sourceName 全是调度时
    // 捕获的不可变快照，不回读 _payloads/_metadata 本体。
    NSMutableDictionary *entry = [@{
        @"app": app,
        @"sourceID": record[@"id"] ?: @"",
        @"sourceName": sourceName,
        @"sourceRank": @(sourceRank),
        @"flatIndex": @(flatIndex),
        @"searchText": [[NSString stringWithFormat:@"%@ %@ %@ %@ %@ %@",
            app[@"name"] ?: @"", app[@"bundleIdentifier"] ?: @"",
            app[@"developerName"] ?: @"", app[@"subtitle"] ?: @"",
            app[@"localizedDescription"] ?: @"",
            [LCNPSBLooseNameAliasKeys(app[@"name"])
                componentsJoinedByString:@" "]]
            lowercaseString],
        @"nameKey": LCNPSBNormalizedName(app[@"name"]),
        @"alternates": @[],
    } mutableCopy];
    NSString *tint = LCNPSBString(payload[@"tintColor"]);
    if (tint.length > 0) entry[@"sourceTint"] = tint;
    NSString *junk = [self junkReasonForApp:app];
    if (junk.length > 0) entry[@"junkReason"] = junk;
    NSDictionary *latest = [self latestVersionForApp:app];
    NSDate *date = LCNPSBParseDate(latest[@"date"]);
    if (date != nil) entry[@"latestDate"] = @([date timeIntervalSince1970]);
    NSString *bundleID = app[@"bundleIdentifier"] ?: @"";
    NSString *groupKey = nil;
    if (bundleID.length > 0 && ![bundleID hasPrefix:@"sb.store."]) {
        // 有真实包名就按包名成组，哪怕是商店源（带 lock 字段时
        // isStoreApp 也为真）。旧逻辑商店源一律按名称+主版本成组，
        // 同名同主版本的不同应用会撞组、多选批量互相串。
        groupKey = [@"bid:" stringByAppendingString:bundleID];
    } else {
        // 占位身份（无真实包名）：名称+主版本之外再带开发者与
        // 图标主机/文件名区分同名不同应用；同一应用跨源开发者/
        // 图标通常一致，仍能合并。两者都缺时退回名称+主版本。
        NSString *version = latest[@"version"] ?: @"";
        NSMutableString *major = [NSMutableString string];
        for (NSUInteger i = 0; i < version.length; i++) {
            unichar c = [version characterAtIndex:i];
            if (c < '0' || c > '9') break;
            [major appendFormat:@"%C", c];
        }
        NSString *developerKey =
            LCNPSBNormalizedName(app[@"developerName"] ?: @"");
        NSURL *iconURL = [NSURL URLWithString:app[@"iconURL"] ?: @""];
        NSString *iconKey = @"";
        if (iconURL.host.length > 0) {
            iconKey = [NSString stringWithFormat:@"%@/%@",
                iconURL.host.lowercaseString,
                iconURL.lastPathComponent.lowercaseString ?: @""];
        }
        groupKey = [NSString stringWithFormat:@"name:%@|%@|%@|%@",
            entry[@"nameKey"], major, developerKey, iconKey];
    }
    entry[@"groupKey"] = groupKey;
    entry[@"id"] = [NSString stringWithFormat:@"%@|%@", bundleID, record[@"id"] ?: @""];
    return entry;
}

- (void)rebuildCatalog {
    [self rebuildCatalogWithCompletion:nil];
}

- (void)rebuildCatalogWithCompletion:(void (^)(void))completion {
    if (completion != nil) [_rebuildCompletions addObject:[completion copy]];
    // 多源先后刷完只合并重建一次，避免目录反复全量重算卡界面。
    // 被新一轮合并掉时完成回调不丢，等真正重建完一起回调。
    NSUInteger token = ++_rebuildToken;
    // 有人等结果（下拉刷新收尾）就立刻重建，不再白等 0.35 秒防抖；
    // 无人等的中间重建才防抖合并。
    NSTimeInterval delay = completion != nil ? 0 : 0.35;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (token != self->_rebuildToken) return;
        [self rebuildCatalogNow];
    });
}
- (void)rebuildCatalogNow {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self rebuildCatalogNow];
        });
        return;
    }
    // 主线程调度时捕获不可变快照：record 逐份 copy（本体
    // 主线程持续原地改），payloads/metadata 整表 copy
    // （值整体替换不原地改）。后台只用快照，不回读本体。
    NSMutableArray<NSDictionary *> *recordSnapshots =
        [NSMutableArray array];
    @synchronized (self) {
        for (NSDictionary *record in _records) {
            [recordSnapshots addObject:[record copy]];
        }
    }
    NSDictionary *payloadSnapshots = nil;
    NSDictionary *metadataSnapshots = nil;
    @synchronized (self) {
        payloadSnapshots = [_payloads copy];
        metadataSnapshots = [_metadata copy];
    }
    NSInteger sortModeSnapshot = [self sortMode];
    BOOL sortAscendingSnapshot = [self sortAscending];
    BOOL showFilteredSnapshot = [self showFilteredEntries];
    dispatch_async(_workQueue, ^{
        NSMutableArray<NSDictionary *> *flat = [NSMutableArray array];
        NSMutableDictionary<NSString *, NSMutableArray<NSDictionary *> *> *bySource =
            [NSMutableDictionary dictionary];
        NSMutableDictionary *counts = [NSMutableDictionary dictionary];
        NSInteger flatIndex = 0;
        NSArray<NSDictionary *> *records = recordSnapshots;
        NSDictionary *payloads = payloadSnapshots;
        for (NSUInteger rank = 0; rank < records.count; rank++) {
            NSDictionary *record = records[rank];
            if (!LCNPSBBool(record[@"enabled"], YES)) continue;
            NSDictionary *payload = payloads[record[@"id"]];
            NSMutableArray<NSDictionary *> *entries = [NSMutableArray array];
            // 重复刷屏：同一源同名同版本出现多次，后面的标已过滤。
            NSMutableDictionary<NSString *, NSNumber *> *duplicateCounts =
                [NSMutableDictionary dictionary];
            NSString *sourceName = [self sourceNameForRecord:record
                payload:payload metadata:metadataSnapshots[record[@"id"]]];
            for (NSDictionary *app in payload[@"apps"] ?: @[]) {
                NSMutableDictionary *entry = [[self entryForApp:app record:record
                    payload:payload sourceName:sourceName
                    sourceRank:(NSInteger)rank
                    flatIndex:flatIndex++] mutableCopy];
                NSString *duplicateKey = [NSString stringWithFormat:@"%@|%@",
                    entry[@"nameKey"],
                    [self latestVersionForApp:app][@"version"] ?: @""];
                NSInteger duplicateCount = [duplicateCounts[duplicateKey] integerValue];
                duplicateCounts[duplicateKey] = @(duplicateCount + 1);
                if (duplicateCount >= 3 && entry[@"junkReason"] == nil) {
                    entry[@"junkReason"] = @"重复刷屏";
                }
                [entries addObject:entry];
                [flat addObject:entry];
            }
            bySource[record[@"id"]] = entries;
            NSInteger locked = 0, filtered = 0, downloadable = 0;
            for (NSDictionary *entry in entries) {
                if (entry[@"junkReason"] != nil) { filtered++; continue; }
                NSDictionary *app = entry[@"app"];
                NSDictionary *downloadableVersion =
                    [self downloadableVersionForApp:app];
                if (downloadableVersion == nil) locked++;
                if (LCNPSBBool(app[@"isStoreApp"], NO) &&
                    downloadableVersion != nil) downloadable++;
            }
            counts[record[@"id"]] = @{@"locked": @(locked),
                @"filtered": @(filtered), @"downloadable": @(downloadable)};
        }
        NSMutableDictionary<NSString *, NSMutableArray<NSDictionary *> *> *groups =
            [NSMutableDictionary dictionary];
        NSMutableArray<NSString *> *groupOrder = [NSMutableArray array];
        for (NSDictionary *entry in flat) {
            // 垃圾条目也进目录：已装应用的更新不能被垃圾过滤挡在
            // 更新页外。应用页入口（catalogEntries）再按
            // showFiltered 过滤，更新汇总走 _catalog 不受影响。
            NSString *key = entry[@"groupKey"];
            if (groups[key] == nil) {
                groups[key] = [NSMutableArray array];
                [groupOrder addObject:key];
            }
            [groups[key] addObject:entry];
        }
        NSMutableArray<NSDictionary *> *catalog = [NSMutableArray array];
        for (NSString *key in groupOrder) {
            NSArray<NSDictionary *> *members = groups[key];
            // 主条目优先非垃圾成员，免得一组里一个垃圾成员把
            // 整组在应用页藏掉。
            NSDictionary *primaryMember = members.firstObject;
            for (NSDictionary *member in members) {
                if (member[@"junkReason"] == nil) {
                    primaryMember = member;
                    break;
                }
            }
            NSMutableDictionary *primary = [primaryMember mutableCopy];
            if (members.count > 1) {
                NSMutableArray *alternates = [members mutableCopy];
                [alternates removeObject:primaryMember];
                primary[@"alternates"] = alternates;
                // 搜索文本合并全部成员的名称/包名/开发者/副标题，
                // 不只主成员，合并条目按任一源的信息都能搜到。
                NSMutableArray<NSString *> *searchParts = [NSMutableArray array];
                for (NSDictionary *member in members) {
                    if ([member[@"searchText"] length] > 0) {
                        [searchParts addObject:member[@"searchText"]];
                    }
                }
                primary[@"searchText"] =
                    [searchParts componentsJoinedByString:@" "];
            }
            [catalog addObject:primary];
        }
        // 应用页排序同轮后台预计算：点进应用页只读缓存。
        // 排序口径用调度时快照，后台不回读 defaults/本体。
        NSInteger sortMode = sortModeSnapshot;
        BOOL sortAscending = sortAscendingSnapshot;
        BOOL showFiltered = showFilteredSnapshot;
        NSArray<NSDictionary *> *sortedCatalog =
            [self visibleSortedCatalog:catalog
                              sortMode:sortMode
                             ascending:sortAscending
                          showFiltered:showFiltered];
        NSString *sortedKey = [NSString stringWithFormat:@"%p|%ld|%d|%d",
            catalog, (long)sortMode, sortAscending, showFiltered];
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_catalog = catalog;
            self->_sourceEntries = bySource;
            self->_recordCountsCache = counts;
            self->_sortedCatalogCache = sortedCatalog;
            self->_sortedCatalogKey = sortedKey;
            LCNPSBPostChanged();
            // 更新汇总+源信息发布去 _workQueue 算，主线程只
            // 赋值+发通知；重建 completion 等派生结果落定
            // 再回调，刷新收尾读到的就是这一轮统一结果。
            NSArray *completions = [self->_rebuildCompletions copy];
            [self->_rebuildCompletions removeAllObjects];
            [self scheduleDerivedRecomputePublishInfos:YES
                                            completion:^{
                for (void (^done)(void) in completions) done();
            }];
        });
    });
}

- (NSString *)updateCandidateKeyForEntry:(NSDictionary *)entry {
    return [NSString stringWithFormat:@"%@|%@",
        entry[@"id"] ?: @"", entry[@"preferredMemberID"] ?: @""];
}

/// 条目有没有可能对应已装应用（与 installedAppForMember 的
/// 认领条件同口径的廉价预筛）：真实包名有已装拷贝，或商店/
/// 占位条目有同名已装。都不沾边的条目 candidate 与已装必
/// 为 nil，汇总直接跳过——垃圾条目与绝大多数未装条目不再
/// 逐条算版本/比对，全目录只剩真正可能匹配的那一小撮。
- (BOOL)entryMayMatchInstalled:(NSDictionary *)entry
                       context:(NSDictionary *)context {
    // 确证别名通道已认准的条目（果多/GuoDuo 这类包名与
    // nameKey 都对不上、靠别名+同图标佐证）不能被预筛挡掉。
    if (entry[@"groupKey"] != nil &&
        context[@"confirmedByGroupKey"][entry[@"groupKey"]] != nil) {
        return YES;
    }
    // 手动绑定条目同理：包名/名字都对不上也要进候选计算。
    if ([self boundInstalledForEntry:entry context:context] != nil) {
        return YES;
    }
    for (NSDictionary *member in [self membersForEntry:entry]) {
        NSDictionary *app = member[@"app"];
        NSString *bundleID = app[@"bundleIdentifier"] ?: @"";
        if (bundleID.length > 0 && ![bundleID hasPrefix:@"sb.store."]) {
            NSString *real = [self realBundleIDForSourceBundleID:bundleID
                                                         aliases:context[@"aliases"]];
            if ([context[@"byBundle"][real] count] > 0) return YES;
        }
        if ((LCNPSBBool(app[@"isStoreApp"], NO) ||
             [bundleID hasPrefix:@"sb.store."]) &&
            [context[@"byName"][member[@"nameKey"]] count] > 0) {
            return YES;
        }
    }
    return NO;
}

/// 全目录派生计算（_workQueue，输入全是调度时捕获的不可变
/// 快照）：一遍算更新汇总、一遍拼源信息，candidate 只算
/// 一次两处共用。判定口径与旧源信息发布 +
/// updateSummary 完全一致，只改在哪算、何时算。
- (NSDictionary *)computeDerivedWithCatalog:(NSArray<NSDictionary *> *)catalog
                                    context:(NSDictionary *)context
                                    ignored:(NSSet *)ignored
                                    skipped:(NSDictionary *)skipped
                                  ignoredAt:(NSDictionary *)ignoredAt
                                  skippedAt:(NSDictionary *)skippedAt {
    NSMutableDictionary *byKey = [NSMutableDictionary dictionary];
    NSMutableDictionary *candidateByKey = [NSMutableDictionary dictionary];
    NSMutableArray *order = [NSMutableArray array];
    NSMutableDictionary *upToDateByKey = [NSMutableDictionary dictionary];
    NSMutableDictionary *upToDateScoreByKey =
        [NSMutableDictionary dictionary];
    NSMutableArray *upToDateOrder = [NSMutableArray array];
    NSMutableArray *ignoredList = [NSMutableArray array];
    NSMutableSet *ignoredKeysSeen = [NSMutableSet set];

    // 第一遍：认领已装 + 建图标种子 + 确证别名索引。
    // 果多断点：源包名与已装对不上且非商店占位时
    // installedAppForMember 直接 nil；占位时 nameKey 带
    // 「| 2.0」后缀与已装名对不上同名桶为空。严格候选
    // 两条路都断，只剩宽松别名（果多/GuoDuo）认得出。
    // 确证通道：别名命中的已装唯一 + 本条目图标与另一
    // 条目（已被认出同一已装）图标身份相同且主版本相近，
    // 才视为确证同一应用进更新候选；只有名字像、没图标
    // 佐证仍不报。别名撞多份/同图标多已装身份不确证。
    NSMutableDictionary *recognizedByGroupKey =
        [NSMutableDictionary dictionary];
    NSMutableDictionary *aliasUniqueByGroupKey =
        [NSMutableDictionary dictionary];
    // 别名印证索引：已装身份 → {sources, groupKeys, majors}。
    // 多源同别名同主版本互相印证即可确证，不再强制同图标
    // （各源 iconURL 主机/文件名常不同，果多真机就卡在这）。
    NSMutableDictionary *aliasEvidenceByIdentity =
        [NSMutableDictionary dictionary];
    NSMutableDictionary *seedByIconKey = [NSMutableDictionary dictionary];
    NSMutableSet *ambiguousIconKeys = [NSMutableSet set];
    for (NSDictionary *entry in catalog) {
        LCNPAppModel *strict = nil;
        LCNPAppModel *loose = nil;
        NSMutableDictionary *aliasCopies =
            [NSMutableDictionary dictionary];
        for (NSDictionary *member in [self membersForEntry:entry]) {
            BOOL exact = NO;
            LCNPAppModel *app = [self installedAppForMember:member
                                              exactIdentity:&exact
                                                    context:context];
            if (app != nil && (strict == nil ||
                LCNPVersionIsNewer(app.versionString,
                                   strict.versionString))) {
                strict = app;
            }
            LCNPAppModel *looseApp =
                [self prefixMatchedInstalledForMember:member
                                              context:context] ?:
                [self looseNameInstalledForMember:member
                                          context:context];
            if (looseApp != nil && (loose == nil ||
                LCNPVersionIsNewer(looseApp.versionString,
                                   loose.versionString))) {
                loose = looseApp;
            }
            for (NSString *key in
                     LCNPSBLooseNameAliasKeys(member[@"app"][@"name"])) {
                for (LCNPAppModel *copy in
                         context[@"byLooseName"][key] ?: @[]) {
                    // 同包名多份拷贝（不同文件夹）只算一个已装
                    // 身份：旧口径按包名+文件夹数唯一，装过两份
                    // 果多就 aliasCopies=2、确证整条断掉。留版本
                    // 最高那份作判定基准，覆盖目标仍认准它。
                    NSString *identity = copy.bundleId.length > 0
                        ? copy.bundleId
                        : [NSString stringWithFormat:@"folder:%@",
                               copy.folderName ?: @""];
                    LCNPAppModel *existing = aliasCopies[identity];
                    if (existing == nil ||
                        LCNPVersionIsNewer(copy.versionString,
                                           existing.versionString)) {
                        aliasCopies[identity] = copy;
                    }
                }
            }
        }
        // 手动绑定优先于一切自动识别：显示已装、图标种子、
        // 更新候选都认用户绑的那份，不被包名/别名认错的带偏。
        LCNPAppModel *installed =
            [self boundInstalledForEntry:entry context:context] ?:
            (strict ?: loose);
        if (entry[@"groupKey"] != nil) {
            if (installed != nil) {
                recognizedByGroupKey[entry[@"groupKey"]] = installed;
            }
            if (aliasCopies.count == 1) {
                LCNPAppModel *aliasInstalled =
                    aliasCopies.allValues.firstObject;
                aliasUniqueByGroupKey[entry[@"groupKey"]] = aliasInstalled;
                NSString *aliasIdentity = [NSString stringWithFormat:
                    @"%@|%@", aliasInstalled.bundleId ?: @"",
                    aliasInstalled.folderName ?: @""];
                NSMutableDictionary *evidence =
                    aliasEvidenceByIdentity[aliasIdentity];
                if (evidence == nil) {
                    evidence = [@{@"sources": [NSMutableSet set],
                                  @"groupKeys": [NSMutableSet set],
                                  @"majors": [NSMutableSet set]}
                                mutableCopy];
                    aliasEvidenceByIdentity[aliasIdentity] = evidence;
                }
                [evidence[@"groupKeys"] addObject:entry[@"groupKey"]];
                for (NSDictionary *member in
                         [self membersForEntry:entry]) {
                    if (member[@"sourceID"] != nil) {
                        [evidence[@"sources"] addObject:member[@"sourceID"]];
                    }
                    NSDictionary *memberLatest =
                        [self downloadableVersionForApp:member[@"app"]] ?:
                        [self latestVersionForApp:member[@"app"]];
                    NSInteger memberMajor =
                        [self majorVersionOf:memberLatest[@"version"]];
                    if (memberMajor >= 0) {
                        [evidence[@"majors"] addObject:@(memberMajor)];
                    }
                }
            }
        }
        if (installed == nil) continue;
        NSString *identity = [NSString stringWithFormat:@"%@|%@",
            installed.bundleId ?: @"", installed.folderName ?: @""];
        NSInteger installedMajor =
            [self majorVersionOf:installed.versionString];
        for (NSDictionary *member in [self membersForEntry:entry]) {
            NSDictionary *app = member[@"app"];
            NSDictionary *latest = [self latestVersionForApp:app];
            long long size = [latest[@"size"] longLongValue];
            if (size > 0 && size < 1024) continue;
            NSInteger memberMajor = [self majorVersionOf:latest[@"version"]];
            for (NSString *iconKey in LCNPSBIconIdentityKeys(app)) {
                if ([ambiguousIconKeys containsObject:iconKey]) continue;
                NSMutableDictionary *seed = seedByIconKey[iconKey];
                if (seed == nil) {
                    seed = [@{@"identity": identity,
                              @"installed": installed,
                              @"installedMajor": @(installedMajor),
                              @"majors": [NSMutableSet set],
                              @"groupKeys": [NSMutableSet set]}
                            mutableCopy];
                    seedByIconKey[iconKey] = seed;
                } else if (![seed[@"identity"] isEqualToString:identity]) {
                    [ambiguousIconKeys addObject:iconKey];
                    [seedByIconKey removeObjectForKey:iconKey];
                    continue;
                }
                if (memberMajor >= 0) {
                    [seed[@"majors"] addObject:@(memberMajor)];
                }
                if (entry[@"groupKey"] != nil) {
                    [seed[@"groupKeys"] addObject:entry[@"groupKey"]];
                }
            }
        }
    }
    // 按成员精确别名配对（果多 run #73 仍漏的深查结论）：
    // 旧确证先要求整组全部成员别名并集命中的已装恰好一份，
    // 组里混进别名成员（同组 alternates 名称不同）或同包
    // 多拷贝都会把唯一性污染掉，单源精确别名根本走不到。
    // 现逐成员判：该成员别名交集里有一把是成员/已装某一边
    // 的原宽松键（果多↔果多、果多↔GuoDuo、Swift C001APK
    // 同名），且精确命中的已装按包名去重后恰好一个身份，
    // 即配对成功；有个果/红果短剧这类只是含「果」字、
    // 别名键不同，不进果多桶，不污染。纯拼音同音（交集
    // 只有拼音键、两边原名都不是它）不算精确。
    NSMutableDictionary *exactPairByGroupKey =
        [NSMutableDictionary dictionary];
    for (NSDictionary *entry in catalog) {
        NSString *groupKey = entry[@"groupKey"];
        if (groupKey == nil) continue;
        NSDictionary *bestPair = nil;
        NSDictionary *bestPairVersion = nil;
        BOOL bestPairLocked = YES;
        for (NSDictionary *member in [self membersForEntry:entry]) {
            NSString *memberName = member[@"app"][@"name"];
            NSString *memberBase = LCNPSBLooseNameKey(memberName);
            NSMutableDictionary *exactCopies =
                [NSMutableDictionary dictionary];
            for (NSString *key in
                     LCNPSBLooseNameAliasKeys(memberName)) {
                for (LCNPAppModel *copy in
                         context[@"byLooseName"][key] ?: @[]) {
                    NSString *installedBase =
                        LCNPSBLooseNameKey(copy.displayName);
                    if (![key isEqualToString:memberBase] &&
                        ![key isEqualToString:installedBase]) {
                        continue;
                    }
                    NSString *identity = copy.bundleId.length > 0
                        ? copy.bundleId
                        : [NSString stringWithFormat:@"folder:%@",
                               copy.folderName ?: @""];
                    LCNPAppModel *existing = exactCopies[identity];
                    if (existing == nil ||
                        LCNPVersionIsNewer(copy.versionString,
                                           existing.versionString)) {
                        exactCopies[identity] = copy;
                    }
                }
            }
            if (exactCopies.count != 1) continue;
            LCNPAppModel *installed =
                exactCopies.allValues.firstObject;
            NSDictionary *downloadable =
                [self downloadableVersionForApp:member[@"app"]];
            NSDictionary *latestAll =
                [self latestVersionForApp:member[@"app"]];
            // 可下载版不比已装新、但锁定最新版更新：按锁定
            // 新版配对（需解锁更新），不被旧可下载版挡掉。
            NSDictionary *latest = downloadable;
            if (latest == nil ||
                ![self version:latest isNewerThanInstalled:installed]) {
                latest = latestAll;
            }
            if (latest == nil ||
                ![self version:latest isNewerThanInstalled:installed]) {
                continue;
            }
            NSInteger memberMajor =
                [self majorVersionOf:latest[@"version"]];
            NSInteger installedMajor =
                [self majorVersionOf:installed.versionString];
            if (memberMajor < 0 || installedMajor < 0 ||
                memberMajor - installedMajor < 0 ||
                memberMajor - installedMajor > 2) {
                continue;
            }
            BOOL locked = latest != downloadable;
            BOOL better = bestPair == nil ||
                (bestPairLocked && !locked) ||
                (bestPairLocked == locked &&
                 [self compareVersionEntry:latest
                                   toEntry:bestPairVersion] ==
                     NSOrderedDescending);
            if (better) {
                bestPair = @{@"installed": installed,
                             @"memberID": member[@"id"] ?: @"",
                             @"locked": @(locked)};
                bestPairVersion = latest;
                bestPairLocked = locked;
            }
        }
        if (bestPair != nil) exactPairByGroupKey[groupKey] = bestPair;
    }
    NSMutableDictionary *confirmedByGroupKey =
        [NSMutableDictionary dictionary];
    NSMutableDictionary *confirmedMemberByGroupKey =
        [NSMutableDictionary dictionary];
    for (NSDictionary *entry in catalog) {
        NSString *groupKey = entry[@"groupKey"];
        NSDictionary *exactPair =
            groupKey != nil ? exactPairByGroupKey[groupKey] : nil;
        LCNPAppModel *aliasInstalled =
            groupKey != nil ? aliasUniqueByGroupKey[groupKey] : nil;
        if (aliasInstalled == nil) {
            aliasInstalled = exactPair[@"installed"];
        }
        if (aliasInstalled == nil) continue;
        NSString *identity = [NSString stringWithFormat:@"%@|%@",
            aliasInstalled.bundleId ?: @"",
            aliasInstalled.folderName ?: @""];
        BOOL corroborated = NO;
        for (NSDictionary *member in [self membersForEntry:entry]) {
            if (corroborated) break;
            NSDictionary *app = member[@"app"];
            NSDictionary *latest = [self latestVersionForApp:app];
            NSInteger memberMajor = [self majorVersionOf:latest[@"version"]];
            if (memberMajor < 0) continue;
            for (NSString *iconKey in LCNPSBIconIdentityKeys(app)) {
                NSDictionary *seed = seedByIconKey[iconKey];
                if (seed == nil ||
                    ![seed[@"identity"] isEqualToString:identity]) {
                    continue;
                }
                // 佐证必须来自另一条目：自己认出自己不算数。
                BOOL otherEntry = NO;
                for (NSString *seedKey in seed[@"groupKeys"]) {
                    if (![seedKey isEqualToString:groupKey]) {
                        otherEntry = YES;
                        break;
                    }
                }
                if (!otherEntry) continue;
                BOOL majorClose = NO;
                for (NSNumber *seedMajor in seed[@"majors"]) {
                    if (labs(memberMajor - seedMajor.integerValue) < 2) {
                        majorClose = YES;
                        break;
                    }
                }
                if (!majorClose) continue;
                corroborated = YES;
                break;
            }
        }
        if (!corroborated) {
            // 通用放宽：别名唯一命中已装 + 至少两个不同源
            // 同别名条目互相印证 + 本条目有可下载版确实高于
            // 已装 + 主版本跳变不超过 2（如已装 1.3、源上
            // 多源 2.0）即可确证。单源单条目只有名字像仍
            // 不报；别名对应多份已装在 aliasUnique 已挡掉。
            NSDictionary *evidence = aliasEvidenceByIdentity[identity];
            NSInteger installedMajor =
                [self majorVersionOf:aliasInstalled.versionString];
            // 单源精确别名也可确证：聚合被拉黑后只剩单源，
            // 双源印证凑不齐，抖多/果多/Swift C001APK 全漏。
            // 精确=别名交集里有一把是某一边的原宽松键（果多
            // ↔GuoDuo、Swift C001APK 同名），纯拼音同音撞车
            // （交集只有拼音键、两边原名都不是它）不算；
            // 或本条目已被宽松/前缀认领到同一已装。底线不变：
            // 别名多份已装已挡、主版本跳变>2 不报、必须有
            // 可下载版确实高于已装。
            BOOL exactAlias = NO;
            LCNPAppModel *exactPairInstalled = exactPair[@"installed"];
            if (exactPairInstalled != nil &&
                [exactPairInstalled.bundleId
                    isEqualToString:aliasInstalled.bundleId] &&
                [exactPairInstalled.folderName
                    isEqualToString:aliasInstalled.folderName]) {
                exactAlias = YES;
            }
            LCNPAppModel *recognized = recognizedByGroupKey[groupKey];
            if (recognized != nil &&
                [recognized.bundleId isEqualToString:aliasInstalled.bundleId] &&
                [recognized.folderName isEqualToString:aliasInstalled.folderName]) {
                exactAlias = YES;
            }
            if (!exactAlias) {
                NSString *installedBase =
                    LCNPSBLooseNameKey(aliasInstalled.displayName);
                NSSet *installedKeys = [NSSet setWithArray:
                    LCNPSBLooseNameAliasKeys(aliasInstalled.displayName)];
                for (NSDictionary *member in
                         [self membersForEntry:entry]) {
                    NSString *memberName = member[@"app"][@"name"];
                    NSString *memberBase = LCNPSBLooseNameKey(memberName);
                    for (NSString *key in
                             LCNPSBLooseNameAliasKeys(memberName)) {
                        if ([installedKeys containsObject:key] &&
                            ([key isEqualToString:memberBase] ||
                             [key isEqualToString:installedBase])) {
                            exactAlias = YES;
                            break;
                        }
                    }
                    if (exactAlias) break;
                }
            }
            if ([evidence[@"sources"] count] >= 2 || exactAlias) {
                for (NSDictionary *member in
                         [self membersForEntry:entry]) {
                    NSDictionary *downloadable =
                        [self downloadableVersionForApp:member[@"app"]];
                    // 精确别名且最新版锁定：也确证，更新页显示
                    // 需解锁更新，不再整条消失装已是最新。
                    // 非精确（双源印证）仍只认可下载版。
                    NSDictionary *version = downloadable;
                    if (exactAlias &&
                        (version == nil ||
                         ![self version:version
                             isNewerThanInstalled:aliasInstalled])) {
                        version =
                            [self latestVersionForApp:member[@"app"]];
                    }
                    if (version == nil) continue;
                    NSInteger memberMajor =
                        [self majorVersionOf:version[@"version"]];
                    if (memberMajor < 0 || installedMajor < 0) continue;
                    if (memberMajor - installedMajor < 0 ||
                        memberMajor - installedMajor > 2) continue;
                    // evidence 只在整组别名唯一时才建：精确配对
                    // 路径下 evidence 可能为空/不含本主版本，
                    // 再拿它当门槛会把刚配上的果多又挡掉。
                    if (!exactAlias &&
                        ![evidence[@"majors"]
                            containsObject:@(memberMajor)]) continue;
                    if (![self version:version
                            isNewerThanInstalled:aliasInstalled]) continue;
                    corroborated = YES;
                    break;
                }
            }
        }
        if (corroborated) {
            confirmedByGroupKey[groupKey] = aliasInstalled;
            // 精确配对只认配对成员：同组其它成员不借确证
            // 身份生成候选，防 alternates 串应用覆盖。
            if (exactPair != nil &&
                aliasUniqueByGroupKey[groupKey] == nil &&
                [exactPair[@"memberID"] length] > 0) {
                confirmedMemberByGroupKey[groupKey] =
                    exactPair[@"memberID"];
            }
        }
    }
    NSMutableDictionary *candidateByGroupKey =
        [NSMutableDictionary dictionary];
    // 同一已装多组候选的全部 groupKey：去重只留赢家进更新页，
    // 但落选组按钮也要显示「更新/需解锁」指向同一候选，
    // 不许回落「打开」（绑定组落选时尤其明显）。
    NSMutableDictionary *candidateGroupsByKey =
        [NSMutableDictionary dictionary];
    NSMutableDictionary *effectiveContext = [context mutableCopy];
    effectiveContext[@"confirmedByGroupKey"] =
        [confirmedByGroupKey copy];
    effectiveContext[@"confirmedMemberByGroupKey"] =
        [confirmedMemberByGroupKey copy];
    context = effectiveContext;
    for (NSDictionary *entry in catalog) {
        if (![self entryMayMatchInstalled:entry context:context]) continue;
        NSDictionary *candidate = [self updateCandidateForEntry:entry
                                                        context:context];
        // 候选表不在这里逐条存：被忽略/跳过、去重落选的
        // 条目若也进表，应用页按钮显示「更新」而更新页没有，
        // 两边口径就分叉（真机已现）。表在汇总定稿后只填
        // 可见更新赢家，按钮⇔更新页同一份结果。
        LCNPAppModel *installed = candidate[@"installed"] ?:
            [self installedAppForEntry:entry context:context
                             candidate:candidate candidateComputed:YES];
        if (installed == nil) continue;
        // 去重键必须带文件夹：抖多/果多这类改版应用常共用
        // 同一包名、装在不同文件夹，只按包名去重会互相顶掉
        // （run #79 果多进更新页、抖多消失）。同包同文件夹
        // 才是同一份已装，才合并一行。
        NSString *key = installed.bundleId.length > 0
            ? [NSString stringWithFormat:@"%@|%@",
                   installed.bundleId, installed.folderName ?: @""]
            : entry[@"groupKey"];
        // 绑定组本身版本不新（绑的 1.3.2 组）也要记下：
        // 新版组（2.0）候选定稿后回填本组按钮显示「更新」。
        if (entry[@"groupKey"] != nil &&
            [self bindingForEntry:entry context:context] != nil) {
            NSMutableSet *groups = candidateGroupsByKey[key];
            if (groups == nil) {
                groups = [NSMutableSet set];
                candidateGroupsByKey[key] = groups;
            }
            [groups addObject:entry[@"groupKey"]];
        }
        if (candidate == nil) {
            // 已是最新行必须钉住已装那份的身份（包名+文件夹+
            // 版本），卡片再按文件夹回查当前已装取图标/版本。
            // 旧口径只存源条目，卡片图标/名称/版本全取源
            // best 成员：源包名与已装不一致、同包名多份时
            // 显示的是另一份/源上旧版，装完也不跟已装同步。
            // 同一已装多组条目只留最贴合的一组（成员认到同一
            // 文件夹拷贝、包名/名称/版本对得上优先，手动绑定
            // 最高），不再先到先得被错组占行。
            NSDictionary *matchedMember = nil;
            NSInteger matchedScore = -1;
            for (NSDictionary *member in [self membersForEntry:entry]) {
                BOOL memberExact = NO;
                LCNPAppModel *memberInstalled =
                    [self installedAppForMember:member
                                  exactIdentity:&memberExact
                                        context:context];
                NSDictionary *memberLatest =
                    [self downloadableVersionForApp:member[@"app"]] ?:
                    [self latestVersionForApp:member[@"app"]];
                NSInteger score = 0;
                if (memberInstalled != nil &&
                    [memberInstalled.bundleId
                        isEqualToString:installed.bundleId ?: @""] &&
                    [memberInstalled.folderName
                        isEqualToString:installed.folderName ?: @""]) {
                    score += 8;
                }
                NSString *memberBundle = [self
                    realBundleIDForSourceBundleID:
                        member[@"app"][@"bundleIdentifier"] ?: @""
                    aliases:context[@"aliases"]];
                if (memberBundle.length > 0 &&
                    [memberBundle isEqualToString:installed.bundleId]) {
                    score += 4;
                }
                if ([LCNPSBLooseNameKey(member[@"app"][@"name"])
                        isEqualToString:
                            LCNPSBLooseNameKey(installed.displayName)]) {
                    score += 2;
                }
                if (memberLatest[@"version"] != nil &&
                    LCNPCompareVersions(memberLatest[@"version"],
                                        installed.versionString) ==
                        NSOrderedSame) {
                    score += 2;
                    if (LCNPSBString(memberLatest[@"buildVersion"]).length > 0 &&
                        [memberLatest[@"buildVersion"]
                            isEqualToString:installed.buildVersion ?: @""]) {
                        score += 1;
                    }
                }
                if (score > matchedScore) {
                    matchedScore = score;
                    matchedMember = member;
                }
            }
            if ([self bindingForEntry:entry context:context] != nil) {
                matchedScore += 16;
            }
            NSMutableDictionary *annotated = [entry mutableCopy];
            annotated[@"preferredMemberID"] =
                matchedMember[@"id"] ?: @"";
            annotated[@"upToDateInstalled"] = @{
                @"bundleId": installed.bundleId ?: @"",
                @"folderName": installed.folderName ?: @"",
                @"version": installed.versionString ?: @"",
                @"buildVersion": installed.buildVersion ?: @"",
                @"name": installed.displayName ?: @"",
            };
            NSString *upKey = key.length > 0 ? key :
                [NSString stringWithFormat:@"folder:%@",
                    installed.folderName ?: @""];
            if (upToDateByKey[upKey] == nil) {
                [upToDateOrder addObject:upKey];
                upToDateByKey[upKey] = annotated;
                upToDateScoreByKey[upKey] = @(matchedScore);
            } else if (matchedScore >
                       [upToDateScoreByKey[upKey] integerValue]) {
                upToDateByKey[upKey] = annotated;
                upToDateScoreByKey[upKey] = @(matchedScore);
            }
            continue;
        }
        NSDictionary *latest = candidate[@"latest"];
        NSMutableDictionary *preferred = [entry mutableCopy];
        preferred[@"preferredMemberID"] = candidate[@"member"][@"id"] ?: @"";
        // 手动绑定是用户刚确证要认的更新，旧忽略/跳过记录
        // 不许再把绑定候选吞掉（绑了还不进更新页、按钮回落
        // 「打开」，run #75 真机）。
        // 忽略/跳过按已装身份（包名|文件夹）+ groupKey 双记：
        // 同一已装多组条目只忽略赢家组时，落选组下一轮会顶上
        // 来继续报更新（商店/源页一起复活）。身份键命中即整份
        // 已装的更新都忽略/跳过，换组/换源不复活；手动绑定
        // 仍优先（用户确证要认，旧记录不吞绑定候选）。
        NSString *identityKey = [@"update:" stringByAppendingString:key];
        BOOL ignoredByIdentity = [ignored containsObject:identityKey] ||
            [ignored containsObject:entry[@"groupKey"]];
        BOOL skippedByIdentity =
            [skipped[identityKey] isEqualToString:latest[@"version"]] ||
            [skipped[entry[@"groupKey"]]
                isEqualToString:latest[@"version"]];
        // 手动绑定只豁免绑定之前的旧忽略/跳过（用户绑了就是
        // 要认这条更新）；绑定之后用户又长按忽略/跳过是最新
        // 明确指令，必须生效，旧口径一律豁免导致点了没反应、
        // 行一直留在可用更新（红果真机）。
        double boundAt = [candidate[@"boundAt"] doubleValue];
        double ignoreAt = MAX([ignoredAt[identityKey] doubleValue],
            [ignoredAt[entry[@"groupKey"]] doubleValue]);
        double skipAt = MAX([skippedAt[identityKey] doubleValue],
            [skippedAt[entry[@"groupKey"]] doubleValue]);
        BOOL manualExempts = [candidate[@"manualBinding"] boolValue] &&
            boundAt > MAX(ignoreAt, skipAt);
        BOOL isIgnored = !manualExempts &&
            (ignoredByIdentity || skippedByIdentity);
        if (isIgnored) {
            preferred[@"ignoreReason"] = ignoredByIdentity
                ? @"已忽略" : @"已跳过此版本";
            // 钉住已装身份：已忽略条目不在候选表里，恢复时
            // 靠它算身份键清记录，不现算候选。
            LCNPAppModel *ignoredInstalled = candidate[@"installed"];
            if (ignoredInstalled.bundleId.length > 0) {
                preferred[@"ignoredInstalled"] = @{
                    @"bundleId": ignoredInstalled.bundleId ?: @"",
                    @"folderName": ignoredInstalled.folderName ?: @"",
                };
            }
            if (![ignoredKeysSeen containsObject:key]) {
                [ignoredKeysSeen addObject:key];
                [ignoredList addObject:preferred];
            }
            continue;
        }
        if (entry[@"groupKey"] != nil) {
            NSMutableSet *groups = candidateGroupsByKey[key];
            if (groups == nil) {
                groups = [NSMutableSet set];
                candidateGroupsByKey[key] = groups;
            }
            [groups addObject:entry[@"groupKey"]];
        }
        NSDictionary *existingCandidate = candidateByKey[key];
        if (existingCandidate == nil) {
            byKey[key] = preferred;
            candidateByKey[key] = candidate;
            [order addObject:key];
            continue;
        }
        // 同一已安装应用多组条目只留一份：同包精确匹配优先；
        // 确证身份取最高版一次更到位，非确证取最小新版防虚高。
        BOOL exact = [candidate[@"exactIdentity"] boolValue];
        BOOL existingExact = [existingCandidate[@"exactIdentity"] boolValue];
        BOOL locked = [candidate[@"locked"] boolValue];
        BOOL existingLocked =
            [existingCandidate[@"locked"] boolValue];
        BOOL manual = [candidate[@"manualBinding"] boolValue];
        BOOL existingManual =
            [existingCandidate[@"manualBinding"] boolValue];
        BOOL replace = NO;
        // 可下载赢家优先于锁定：果多 2.0 可下载、91Sign
        // GuoDuo 7.4.7 锁定，旧口径只比版本让锁定高版赢，
        // 更新页/商店认锁定条目、可下载更新反被压掉。
        // 手动绑定候选优先于自动认领，同理防认错组赢。
        if (locked != existingLocked) replace = !locked;
        else if (manual != existingManual) replace = manual;
        else if (exact != existingExact) replace = exact;
        else {
            NSComparisonResult byVersion =
                [self compareVersionEntry:latest
                                  toEntry:existingCandidate[@"latest"]];
            if (exact && byVersion == NSOrderedDescending) replace = YES;
            else if (!exact && byVersion == NSOrderedAscending) replace = YES;
            else if (byVersion == NSOrderedSame &&
                     [candidate[@"member"][@"sourceRank"] integerValue] <
                         [existingCandidate[@"member"][@"sourceRank"] integerValue]) {
                replace = YES;
            }
        }
        if (replace) {
            byKey[key] = preferred;
            candidateByKey[key] = candidate;
        }
    }
    // 绑定硬保证（后台扫，主线程不扫）：绑定组候选若被预筛/
    // 去重/忽略漏掉，这里逐组现算补进赢家表并回填全部绑定
    // 组，按钮查表、更新页行、角标同一份。果多绑旧版组、
    // 新版组出更新靠这条兜底，不再靠主线程现算。
    if ([context[@"bindings"] count] > 0) {
        for (NSDictionary *entry in catalog) {
            if ([self boundInstalledForEntry:entry context:context] == nil) {
                continue;
            }
            NSDictionary *candidate =
                [self updateCandidateForEntry:entry context:context];
            LCNPAppModel *installed = candidate[@"installed"];
            if (candidate == nil || installed.bundleId.length == 0) {
                continue;
            }
            NSString *key = [NSString stringWithFormat:@"%@|%@",
                installed.bundleId, installed.folderName ?: @""];
            // 绑定硬保证不许把绑定后明确忽略/跳过的行又加回
            // 可用更新：主循环已判忽略的在这里直接跳过（已进
            // 已忽略列表），没进列表的补进，保证恢复入口在。
            NSString *identityKey =
                [@"update:" stringByAppendingString:key];
            NSDictionary *latest = candidate[@"latest"];
            BOOL ignoredHit = [ignored containsObject:identityKey] ||
                [ignored containsObject:entry[@"groupKey"]];
            BOOL skippedHit =
                [skipped[identityKey] isEqualToString:latest[@"version"]] ||
                [skipped[entry[@"groupKey"]]
                    isEqualToString:latest[@"version"]];
            double boundAt = [candidate[@"boundAt"] doubleValue];
            double recordAt = MAX(
                MAX([ignoredAt[identityKey] doubleValue],
                    [ignoredAt[entry[@"groupKey"]] doubleValue]),
                MAX([skippedAt[identityKey] doubleValue],
                    [skippedAt[entry[@"groupKey"]] doubleValue]));
            if ((ignoredHit || skippedHit) && boundAt <= recordAt) {
                if (![ignoredKeysSeen containsObject:key] &&
                    candidateByKey[key] == nil) {
                    NSMutableDictionary *preferred = [entry mutableCopy];
                    preferred[@"preferredMemberID"] =
                        candidate[@"member"][@"id"] ?: @"";
                    preferred[@"ignoreReason"] = ignoredHit
                        ? @"已忽略" : @"已跳过此版本";
                    preferred[@"ignoredInstalled"] = @{
                        @"bundleId": installed.bundleId ?: @"",
                        @"folderName": installed.folderName ?: @"",
                    };
                    [ignoredKeysSeen addObject:key];
                    [ignoredList addObject:preferred];
                }
                continue;
            }
            if (entry[@"groupKey"] != nil) {
                NSMutableSet *groups = candidateGroupsByKey[key];
                if (groups == nil) {
                    groups = [NSMutableSet set];
                    candidateGroupsByKey[key] = groups;
                }
                [groups addObject:entry[@"groupKey"]];
            }
            NSDictionary *existing = candidateByKey[key];
            BOOL replace = existing == nil ||
                ([existing[@"locked"] boolValue] &&
                 ![candidate[@"locked"] boolValue]) ||
                (![existing[@"manualBinding"] boolValue] &&
                 [candidate[@"manualBinding"] boolValue] &&
                 [existing[@"locked"] boolValue] ==
                     [candidate[@"locked"] boolValue]);
            if (!replace) continue;
            NSMutableDictionary *preferred = [entry mutableCopy];
            preferred[@"preferredMemberID"] =
                candidate[@"member"][@"id"] ?: @"";
            if (byKey[key] == nil) [order addObject:key];
            byKey[key] = preferred;
            candidateByKey[key] = candidate;
            [ignoredKeysSeen removeObject:key];
        }
    }
    NSMutableArray *updates = [NSMutableArray array];
    NSMutableDictionary *candidatesByUpdateKey = [NSMutableDictionary dictionary];
    for (NSString *key in order) {
        NSDictionary *preferred = byKey[key];
        [updates addObject:preferred];
        candidatesByUpdateKey[[self updateCandidateKeyForEntry:preferred]] =
            candidateByKey[key];
        if (preferred[@"groupKey"] != nil) {
            candidateByGroupKey[preferred[@"groupKey"]] =
                candidateByKey[key];
        }
        for (NSString *groupKey in candidateGroupsByKey[key] ?: @[]) {
            if (candidateByGroupKey[groupKey] == nil) {
                candidateByGroupKey[groupKey] = candidateByKey[key];
            }
        }
    }
    // 已在更新/已忽略里的应用不再同时出现在已是最新。
    NSMutableSet *busyKeys = [NSMutableSet setWithArray:order];
    [busyKeys unionSet:ignoredKeysSeen];
    NSMutableArray *filteredUpToDate = [NSMutableArray array];
    for (NSString *key in upToDateOrder) {
        if (![busyKeys containsObject:key]) {
            [filteredUpToDate addObject:upToDateByKey[key]];
        }
    }
    NSDictionary *summary = @{@"updates": [updates copy],
                              @"upToDate": [filteredUpToDate copy],
                              @"ignored": [ignoredList copy]};
    // 源信息发布：全目录最佳成员一遍（商店页要全部源版本），
    // 可见更新候选直接复用上面算好的，不再逐条重算。
    NSMutableDictionary *infos = [NSMutableDictionary dictionary];
    for (NSDictionary *entry in catalog) {
        NSDictionary *best = [self bestEntryForEntry:entry];
        NSDictionary *app = best[@"app"];
        NSDictionary *latest = [self downloadableVersionForApp:app] ?:
            [self latestVersionForApp:app];
        NSString *bundleID = app[@"bundleIdentifier"];
        if (bundleID.length == 0 || [bundleID hasPrefix:@"sb.store."] ||
            latest == nil) continue;
        NSMutableDictionary *info = [@{
            @"name": app[@"name"] ?: @"",
            @"version": latest[@"version"] ?: @"",
            @"downloadURL": latest[@"downloadURL"] ?: @"",
            @"sourceName": best[@"sourceName"] ?: @"",
            @"sourceTint": app[@"tintColor"] ?: best[@"sourceTint"] ?: @"",
        } mutableCopy];
        if (app[@"iconURL"] != nil) info[@"iconURL"] = app[@"iconURL"];
        if (latest[@"localizedDescription"] != nil) {
            info[@"description"] = latest[@"localizedDescription"];
        }
        if (latest[@"date"] != nil) info[@"date"] = latest[@"date"];
        NSDictionary *existing = infos[bundleID];
        if (existing == nil ||
            LCNPVersionIsNewer(info[@"version"], existing[@"version"])) {
            infos[bundleID] = info;
        }
    }
    // 统一口径：商店 App 更新只认更新页同一批可见更新候选。
    // 商店源占位包名也按已安装应用的真实包名发布，商店页才检测得到；
    // 被忽略/跳过或版本系对不上的不标候选，商店页不会误报。
    NSInteger candidateOrder = 0;
    for (NSString *key in order) {
        NSDictionary *candidate = candidateByKey[key];
        LCNPAppModel *installed = candidate[@"installed"];
        NSDictionary *member = candidate[@"member"];
        NSDictionary *app = member[@"app"];
        NSDictionary *latest = candidate[@"latest"];
        NSString *bundleID = installed.bundleId;
        if (candidate == nil || bundleID.length == 0 || latest == nil) continue;
        NSMutableDictionary *info = [@{
            @"name": installed.displayName ?: app[@"name"] ?: @"",
            @"version": latest[@"version"] ?: @"",
            @"downloadURL": latest[@"downloadURL"] ?: @"",
            @"sourceName": member[@"sourceName"] ?: @"",
            @"sourceTint": app[@"tintColor"] ?: member[@"sourceTint"] ?: @"",
            @"isUpdateCandidate": @YES,
            @"locked": @([candidate[@"locked"] boolValue]),
            @"buildVersion": latest[@"buildVersion"] ?: @"",
            @"installedVersion": installed.versionString ?: @"",
            @"installedBuildVersion": installed.buildVersion ?: @"",
            @"folderName": installed.folderName ?: @"",
            @"bundleId": bundleID,
            @"updateKey": key,
            @"order": @(candidateOrder++),
        } mutableCopy];
        if (app[@"iconURL"] != nil) info[@"iconURL"] = app[@"iconURL"];
        NSString *description = latest[@"localizedDescription"] ?:
            app[@"localizedDescription"] ?: app[@"subtitle"];
        if (description.length > 0) info[@"description"] = description;
        if (latest[@"date"] != nil) info[@"date"] = latest[@"date"];
        // 候选按「包名+文件夹」发布：抖多/果多/有个果这类
        // 改版应用共用同一包名、装在不同文件夹，更新页去重
        // 已改包名+文件夹各一行，商店信息若仍只按包名存，
        // 后写的候选把先写的覆盖掉，商店只剩一个（run #80
        // 更新页 5 个、商店不同步）。包名键只留第一份兼容
        // 旧读取方（简介回填），商店组行认 updateKey 键。
        infos[key] = info;
        if (![infos[bundleID][@"isUpdateCandidate"] boolValue]) {
            infos[bundleID] = info;
        }
    }
    // 图标身份已装传播（显示层）：种子/认领已在第一遍建好，
    // 这里只把身份传给未认领的同图标条目。防误认口径同前：
    // 同图标多已装身份不传播、主版本差 ≥2 不传播、占位
    // 残包图标不作身份。
    NSMutableDictionary *propagated = [NSMutableDictionary dictionary];
    for (NSDictionary *entry in catalog) {
        if (entry[@"groupKey"] == nil ||
            recognizedByGroupKey[entry[@"groupKey"]] != nil) {
            continue;
        }
        LCNPAppModel *hit = nil;
        for (NSDictionary *member in [self membersForEntry:entry]) {
            if (hit != nil) break;
            NSDictionary *app = member[@"app"];
            NSDictionary *latest = [self latestVersionForApp:app];
            long long size = [latest[@"size"] longLongValue];
            if (size > 0 && size < 1024) continue;
            NSInteger memberMajor = [self majorVersionOf:latest[@"version"]];
            if (memberMajor < 0) continue;
            for (NSString *iconKey in LCNPSBIconIdentityKeys(app)) {
                NSDictionary *seed = seedByIconKey[iconKey];
                if (seed == nil) continue;
                NSInteger installedMajor =
                    [seed[@"installedMajor"] integerValue];
                if (installedMajor >= 0 &&
                    labs(memberMajor - installedMajor) >= 2) {
                    continue;
                }
                BOOL majorClose = NO;
                for (NSNumber *seedMajor in seed[@"majors"]) {
                    if (labs(memberMajor - seedMajor.integerValue) < 2) {
                        majorClose = YES;
                        break;
                    }
                }
                if (!majorClose) continue;
                hit = seed[@"installed"];
                break;
            }
        }
        if (hit != nil) propagated[entry[@"groupKey"]] = hit;
    }
    NSMutableDictionary *displayInstalled =
        [recognizedByGroupKey mutableCopy];
    [displayInstalled addEntriesFromDictionary:propagated];
    NSInteger badgeCount = 0;
    for (NSString *key in order) {
        if (![candidateByKey[key][@"locked"] boolValue]) badgeCount++;
    }
    return @{@"summary": summary,
             @"visibleRows": [updates copy],
             @"badgeCount": @(badgeCount),
             @"candidatesByKey": [candidatesByUpdateKey copy],
             @"candidateByGroupKey": [candidateByGroupKey copy],
             @"displayInstalled": [displayInstalled copy],
             @"catalog": catalog ?: @[],
             @"propagated": [propagated copy],
             @"confirmed": [confirmedByGroupKey copy],
             @"confirmedMembers": [confirmedMemberByGroupKey copy],
             @"infos": [infos copy]};
}

/// 调度一轮派生重算（主线程）：多触发同轮合并、计算中又来
/// 新触发只记代次算完再算一轮，旧结果绝不覆盖新输入。
/// completion 在最新一轮结果已赋值/发布后才回调，刷新收尾
/// 读到的就是这一轮结果。publishInfos=NO 时只更新汇总，
/// 不动商店源信息（目录还没建起来时防清掉旧信息）。
- (void)scheduleDerivedRecomputePublishInfos:(BOOL)publishInfos
                                  completion:(void (^)(void))completion {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self scheduleDerivedRecomputePublishInfos:publishInfos
                                           completion:completion];
        });
        return;
    }
    _derivedGeneration++;
    _derivedDirty = YES;
    if (publishInfos) _derivedPublishPending = YES;
    if (completion != nil) [_derivedCompletions addObject:[completion copy]];
    if (_derivedRunning || _derivedScheduled) return;
    _derivedScheduled = YES;
    dispatch_async(dispatch_get_main_queue(), ^{
        self->_derivedScheduled = NO;
        [self startDerivedRecomputeIfNeeded];
    });
}
- (void)startDerivedRecomputeIfNeeded {
    if (_derivedRunning) return;
    if (!_derivedDirty) {
        NSArray *completions = [_derivedCompletions copy];
        [_derivedCompletions removeAllObjects];
        for (void (^done)(void) in completions) done();
        return;
    }
    // 主线程只捕获指针快照（目录/索引/忽略/跳过都是整体
    // 替换的不可变结构），全目录计算去 _workQueue。
    NSArray<NSDictionary *> *catalog = _catalog ?: @[];
    NSDictionary *context = [self candidateContext];
    NSSet *ignored = [self ignoredKeys];
    NSDictionary *skipped = [self skippedVersions];
    NSDictionary *ignoredAt = [self ignoredAt];
    NSDictionary *skippedAt = [self skippedAt];
    BOOL publishInfos = _derivedPublishPending;
    // 目录还没从缓存建起来时不覆盖旧信息；真没源/全停用时清掉，
    // 免得商店页拿着过期更新一直报。
    BOOL publishGuarded = catalog.count == 0 && _records.count > 0 &&
        _payloads.count == 0;
    NSUInteger generation = _derivedGeneration;
    _derivedDirty = NO;
    _derivedPublishPending = NO;
    _derivedRunning = YES;
    dispatch_async(_workQueue, ^{
        NSDictionary *result = nil;
        @try {
            result = [self computeDerivedWithCatalog:catalog
                                             context:context
                                             ignored:ignored
                                             skipped:skipped
                                           ignoredAt:ignoredAt
                                           skippedAt:skippedAt];
        } @catch (NSException *exception) {
            result = nil;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_derivedRunning = NO;
            if (generation != self->_derivedGeneration ||
                self->_derivedDirty) {
                // 计算期间输入又变了：丢弃这轮，用最新输入重算，
                // completion 继续等最新结果，不拿旧的交差。
                // 发布意图不能跟着丢：下一轮若只要求更新汇总，
                // 商店信息会停在旧轮、与更新页分叉。
                if (publishInfos) self->_derivedPublishPending = YES;
                [self startDerivedRecomputeIfNeeded];
                return;
            }
            if (result != nil) {
                self->_updateSummaryCache = result[@"summary"];
                self->_updateCandidatesByKey = result[@"candidatesByKey"];
                self->_displayPropagatedInstalled =
                    result[@"propagated"] ?: @{};
                self->_confirmedInstalledByGroupKey =
                    result[@"confirmed"] ?: @{};
                self->_confirmedMemberByGroupKey =
                    result[@"confirmedMembers"] ?: @{};
                self->_candidateByGroupKey =
                    result[@"candidateByGroupKey"] ?: @{};
                self->_displayInstalledByGroupKey =
                    result[@"displayInstalled"] ?: @{};
                self->_derivedCatalog = result[@"catalog"];
                self->_visibleUpdateRowsCache =
                    result[@"visibleRows"] ?: @[];
                self->_badgeUpdateCountCache =
                    [result[@"badgeCount"] integerValue];
            } else if (self->_updateSummaryCache == nil) {
                self->_updateSummaryCache = @{@"updates": @[],
                                              @"upToDate": @[],
                                              @"ignored": @[]};
            }
            // 同一轮结果原子发布：汇总/候选表换新时商店信息
            // 必须同轮换，按钮⇔更新页⇔商店同一判定。旧口径
            // publishInfos=NO 的轮次只换汇总不发商店，商店
            // 停在上一轮版本/来源。目录为空且源还在加载时
            // 仍守卫不清旧信息。
            if (result != nil && !publishGuarded &&
                (publishInfos || catalog.count > 0)) {
                LCNPStoreSourceAppInfos(result[@"infos"]);
                [[NSNotificationCenter defaultCenter]
                    postNotificationName:@"LCNPSourceVersionsUpdated"
                                  object:nil];
            }
            LCNPSBPostChanged();
            NSArray *completions = [self->_derivedCompletions copy];
            [self->_derivedCompletions removeAllObjects];
            for (void (^done)(void) in completions) done();
        });
    });
}
- (NSArray<NSDictionary *> *)membersForEntry:(NSDictionary *)entry {
    NSMutableArray *members = [NSMutableArray arrayWithObject:entry];
    [members addObjectsFromArray:entry[@"alternates"] ?: @[]];
    return members;
}

- (NSDictionary *)bestEntryForEntry:(NSDictionary *)entry {
    // 更新列表选定的同包同源成员优先，卡片/详情/下载都用同一份。
    NSString *preferredID = entry[@"preferredMemberID"];
    NSArray<NSDictionary *> *members = [self membersForEntry:entry];
    if (preferredID.length > 0) {
        for (NSDictionary *member in members) {
            if ([member[@"id"] isEqualToString:preferredID]) return member;
        }
    }
    // 口径：可下载成员里取版本最高；没有可下载时取版本最高
    // （锁定新版仍显示需解锁）；同版本再优先真实包名、源顺序靠前。
    // 旧逻辑真实包名优先于版本号，旧版可下载成员会压过新版。
    // 每成员的可下载/最新版只算一次：旧实现每轮比较把 best
    // 的版本重算一遍，成员越多越浪费（主线程每格都调）。
    NSMutableArray *downloadableByMember = [NSMutableArray array];
    NSMutableArray *latestByMember = [NSMutableArray array];
    for (NSDictionary *member in members) {
        NSDictionary *downloadable =
            [self downloadableVersionForApp:member[@"app"]];
        [downloadableByMember addObject:downloadable ?: [NSNull null]];
        NSDictionary *latest = downloadable ?:
            [self latestVersionForApp:member[@"app"]];
        [latestByMember addObject:latest ?: [NSNull null]];
    }
    NSUInteger bestIndex = 0;
    for (NSUInteger i = 0; i < members.count; i++) {
        NSDictionary *member = members[i];
        NSDictionary *best = members[bestIndex];
        BOOL memberDownloadable =
            downloadableByMember[i] != [NSNull null];
        BOOL bestDownloadable =
            downloadableByMember[bestIndex] != [NSNull null];
        if (memberDownloadable != bestDownloadable) {
            if (memberDownloadable) bestIndex = i;
            continue;
        }
        NSDictionary *memberLatest =
            latestByMember[i] == [NSNull null] ? nil : latestByMember[i];
        NSDictionary *bestLatest = latestByMember[bestIndex] == [NSNull null]
            ? nil : latestByMember[bestIndex];
        NSComparisonResult byVersion =
            [self compareVersionEntry:memberLatest toEntry:bestLatest];
        if (byVersion == NSOrderedDescending) { bestIndex = i; continue; }
        if (byVersion == NSOrderedAscending) continue;
        // 商店源带 lock 字段时 isStoreApp 也为真，真实包名只看包名本身。
        NSString *memberBundle = member[@"app"][@"bundleIdentifier"] ?: @"";
        NSString *bestBundle = best[@"app"][@"bundleIdentifier"] ?: @"";
        BOOL memberReal = memberBundle.length > 0 &&
            ![memberBundle hasPrefix:@"sb.store."];
        BOOL bestReal = bestBundle.length > 0 &&
            ![bestBundle hasPrefix:@"sb.store."];
        if (memberReal != bestReal) {
            if (memberReal) bestIndex = i;
            continue;
        }
        if ([member[@"sourceRank"] integerValue] < [best[@"sourceRank"] integerValue]) {
            bestIndex = i;
        }
    }
    return members.count > 0 ? members[bestIndex] : entry;
}

- (NSArray<NSDictionary *> *)sortedEntries:(NSArray<NSDictionary *> *)entries {
    return [self sortedEntries:entries
                      sortMode:[self sortMode]
                     ascending:[self sortAscending]];
}
- (NSArray<NSDictionary *> *)sortedEntries:(NSArray<NSDictionary *> *)entries
                                  sortMode:(NSInteger)mode
                                 ascending:(BOOL)ascending {
    if (entries.count < 2) return entries;
    if (mode == 0 && ascending) return entries;
    // 装饰排序：每条的排序键只算一次（best 成员、日期、显示名、
    // nameKey、flatIndex、id），比较器只读预计算键，不再逐次
    // 查字典链/算 bestEntry。几千条主线程同步重排也在预算内，
    // 切换排序可立刻生效，不必等后台算完再刷新。
    NSMutableArray<NSDictionary *> *decorated =
        [NSMutableArray arrayWithCapacity:entries.count];
    for (NSDictionary *entry in entries) {
        NSDictionary *best = [self bestEntryForEntry:entry];
        [decorated addObject:@{
            @"entry": entry,
            @"flatIndex": entry[@"flatIndex"] ?: @0,
            @"latestDate": @([best[@"latestDate"] doubleValue]),
            @"name": best[@"app"][@"name"] ?: @"",
            @"nameKey": best[@"nameKey"] ?: @"",
            @"id": entry[@"id"] ?: @"",
        }];
    }
    [decorated sortUsingComparator:
        ^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        NSComparisonResult primary = NSOrderedSame;
        if (mode == 0) {
            primary = [a[@"flatIndex"] compare:b[@"flatIndex"]];
        } else if (mode == 1) {
            // 最新发布：按最新版本日期。
            NSTimeInterval da = [a[@"latestDate"] doubleValue];
            NSTimeInterval db = [b[@"latestDate"] doubleValue];
            if (da != db) primary = da < db ? NSOrderedAscending
                                            : NSOrderedDescending;
        } else if (mode == 2) {
            // 名称排序按卡片实际显示的 best 成员名，不按主成员名。
            primary = [a[@"name"] localizedStandardCompare:b[@"name"]];
        }
        if (primary != NSOrderedSame) {
            return ascending ? primary
                : (primary == NSOrderedAscending ? NSOrderedDescending
                                                 : NSOrderedAscending);
        }
        NSComparisonResult byName = [a[@"nameKey"] compare:b[@"nameKey"]];
        if (byName != NSOrderedSame) {
            // 名称模式固定 A-Z，同名次序恒升序（ascending 恒真）。
            if (mode == 2 && !ascending) {
                return byName == NSOrderedAscending ? NSOrderedDescending
                                                    : NSOrderedAscending;
            }
            return byName;
        }
        return [a[@"id"] compare:b[@"id"]];
    }];
    NSMutableArray<NSDictionary *> *sorted =
        [NSMutableArray arrayWithCapacity:decorated.count];
    for (NSDictionary *item in decorated) [sorted addObject:item[@"entry"]];
    return sorted;
}

- (NSArray<NSDictionary *> *)entriesForRecord:(NSDictionary *)record {
    NSArray<NSDictionary *> *entries = _sourceEntries[record[@"id"]] ?: @[];
    BOOL showFiltered = [self showFilteredEntries];
    NSMutableArray *visible = [NSMutableArray array];
    for (NSDictionary *entry in entries) {
        if (entry[@"junkReason"] == nil || showFiltered) [visible addObject:entry];
    }
    return [self sortedEntries:visible];
}

#pragma mark 已安装与状态

- (void)refreshInstalled {
    [self refreshInstalledWithCompletion:nil];
}

- (void)refreshInstalledWithCompletion:(void (^)(void))completion {
    // completion 带请求时刻：扫描进行中才请求的，当前这轮
    // 可能已读过目录、看不到请求之后的变化，扫完必须再扫
    // 一轮才回调，派发前等新鲜名单才靠得住。
    if (completion != nil) {
        [_installedCompletions addObject:@{
            @"block": [completion copy],
            @"requestedAt": @([NSDate date].timeIntervalSince1970),
        }];
    }
    if (_installedScanning) return;
    _installedScanning = YES;
    _installedScanStartedAt = [NSDate date].timeIntervalSince1970;
    NSTimeInterval scanStartedAt = _installedScanStartedAt;
    NSURL *privateURL = [LCNPEnv privateApplicationsURL];
    NSURL *sharedURL = [LCNPEnv sharedApplicationsURL];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSArray<LCNPAppModel *> *apps =
            [LCNPEnv scanAppsWithPrivateApplicationsURL:privateURL
                               sharedApplicationsURL:sharedURL];
        // 同包名/同名多份拷贝全保留：更新比对要挑对的那份，
        // 只留第一份会把官方版和改版互相张冠李戴。
        NSMutableDictionary *byBundle = [NSMutableDictionary dictionary];
        NSMutableDictionary *byName = [NSMutableDictionary dictionary];
        NSMutableDictionary *byLooseName = [NSMutableDictionary dictionary];
        NSMutableDictionary *byBundlePrefix = [NSMutableDictionary dictionary];
        for (LCNPAppModel *app in apps) {
            if (app.isPluginPseudoApp) continue;
            if (app.bundleId.length > 0) {
                NSMutableArray *copies = byBundle[app.bundleId];
                if (copies == nil) {
                    copies = [NSMutableArray array];
                    byBundle[app.bundleId] = copies;
                }
                [copies addObject:app];
            }
            // 签名改包名的拷贝按原包名再挂一份索引：更新候选/
            // 派发按原包名查得到它，不当没装/第二份。
            if (app.originalBundleId.length > 0 &&
                ![app.originalBundleId isEqualToString:app.bundleId]) {
                NSMutableArray *copies = byBundle[app.originalBundleId];
                if (copies == nil) {
                    copies = [NSMutableArray array];
                    byBundle[app.originalBundleId] = copies;
                }
                if (![copies containsObject:app]) [copies addObject:app];
            }
            NSString *key = LCNPSBNormalizedName(app.displayName);
            if (key.length > 0) {
                NSMutableArray *copies = byName[key];
                if (copies == nil) {
                    copies = [NSMutableArray array];
                    byName[key] = copies;
                }
                [copies addObject:app];
            }
            // 包名前缀索引：每个点段前缀（至少 2 段）挂上这份
            // 拷贝，显示层前缀匹配查表 O(1)，不再逐格遍历全部
            // 已装包名。
            if (app.bundleId.length > 0) {
                NSArray<NSString *> *parts =
                    [app.bundleId componentsSeparatedByString:@"."];
                for (NSUInteger cut = 2; cut < parts.count; cut++) {
                    NSString *prefix = [[parts subarrayWithRange:
                        NSMakeRange(0, cut)] componentsJoinedByString:@"."];
                    NSMutableArray *copies = byBundlePrefix[prefix];
                    if (copies == nil) {
                        copies = [NSMutableArray array];
                        byBundlePrefix[prefix] = copies;
                    }
                    [copies addObject:app];
                }
            }
            // 宽松名索引带拼音/英文别名键：桌面中文名与源
            // 英文名（果多/GuoDuo）靠别名在同一桶里互认。
            for (NSString *looseKey in
                     LCNPSBLooseNameAliasKeys(app.displayName)) {
                if (looseKey.length == 0) continue;
                NSMutableArray *copies = byLooseName[looseKey];
                if (copies == nil) {
                    copies = [NSMutableArray array];
                    byLooseName[looseKey] = copies;
                }
                [copies addObject:app];
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_installedScanning = NO;
            self->_installedScannedAt =
                [NSDate date].timeIntervalSince1970;
            self->_installedByBundleID = byBundle;
            self->_installedByNameKey = byName;
            self->_installedByLooseNameKey = byLooseName;
            self->_installedByBundlePrefix = byBundlePrefix;
            self->_installedGeneration++;
            // 已安装名单变了，统一更新候选跟着重发，商店页同步；
            // 目录还没建时只更新汇总，不清商店旧信息。
            [self scheduleDerivedRecomputePublishInfos:
                      self->_catalog.count > 0
                                            completion:nil];
            [self checkPendingDispatches];
            LCNPSBPostChanged();
            NSArray *pending = [self->_installedCompletions copy];
            [self->_installedCompletions removeAllObjects];
            NSMutableArray *rescan = [NSMutableArray array];
            for (NSDictionary *item in pending) {
                if (![item isKindOfClass:[NSDictionary class]]) continue;
                if ([item[@"requestedAt"] doubleValue] > scanStartedAt) {
                    [rescan addObject:item];
                } else {
                    void (^done)(void) = item[@"block"];
                    if (done != nil) done();
                }
            }
            if (rescan.count > 0) {
                // 请求晚于本轮扫描开始：再扫一轮，回调等新名单。
                [self->_installedCompletions addObjectsFromArray:rescan];
                [self refreshInstalledWithCompletion:nil];
            }
        });
    });
}

- (NSDictionary *)aliasesSnapshot {
    if (_aliasesCache == nil) {
        id stored = [self storedObjectForKey:LCNPSBBIDAliasKey];
        _aliasesCache = [stored isKindOfClass:[NSDictionary class]] ? stored : @{};
    }
    return _aliasesCache;
}
- (NSString *)realBundleIDForSourceBundleID:(NSString *)bundleID
                                    aliases:(NSDictionary *)aliases {
    if ([aliases isKindOfClass:[NSDictionary class]] &&
        LCNPSBString(aliases[bundleID]).length > 0) {
        return aliases[bundleID];
    }
    return bundleID ?: @"";
}
- (NSString *)realBundleIDForSourceBundleID:(NSString *)bundleID {
    return [self realBundleIDForSourceBundleID:bundleID
                                       aliases:[self aliasesSnapshot]];
}
/// 更新判定上下文：已装索引+包名别名的指针快照。主线程单条
/// 判定现取现用；全目录汇总在 _workQueue 算时用调度时捕获的
/// 一份，计算中途主线程换索引/别名不影响这一轮（代次会让
/// 下一轮用新输入重算），后台不直接读主线程 ivar 防竞态。
/// 索引字典建好后只整体替换、从不原地改，捕获指针即不可变。
/// 绑定的跨组别名键：新绑定存 looseKeys（绑定时全组成员+
/// 已装名的别名键并集）；旧绑定没存，退回已装名别名键。
/// 占位 groupKey 带主版本（果多 1.3.2 组与 2.0 组是两组），
/// 只认 groupKey 时绑了旧版组、新版组不认，更新永远不出现
/// （run #75 真机）。靠别名键让绑定跨组生效：同名/拼音别名
/// 的组都认同一份已装。
- (NSArray<NSString *> *)looseKeysForBinding:(NSDictionary *)binding {
    NSArray *stored = binding[@"looseKeys"];
    if ([stored isKindOfClass:[NSArray class]] && stored.count > 0) {
        return stored;
    }
    return LCNPSBLooseNameAliasKeys(LCNPSBString(binding[@"name"]));
}
- (NSDictionary *)bindingsByLooseKey:(NSDictionary *)bindings {
    NSMutableDictionary *index = [NSMutableDictionary dictionary];
    for (NSDictionary *binding in bindings.allValues) {
        if (![binding isKindOfClass:[NSDictionary class]]) continue;
        for (NSString *key in [self looseKeysForBinding:binding]) {
            if (key.length > 0 && index[key] == nil) index[key] = binding;
        }
    }
    return index;
}
- (NSDictionary *)candidateContext {
    NSDictionary *bindings = [self manualBindingsSnapshot];
    // 跨组别名索引按绑定表指针缓存：每格判定不再重建。
    if (_bindingsByLooseCacheSource != bindings) {
        _bindingsByLooseCache = [self bindingsByLooseKey:bindings];
        _bindingsByLooseCacheSource = bindings;
    }
    return @{@"byBundle": _installedByBundleID ?: @{},
             @"byName": _installedByNameKey ?: @{},
             @"byLooseName": _installedByLooseNameKey ?: @{},
             @"byBundlePrefix": _installedByBundlePrefix ?: @{},
             @"confirmedByGroupKey":
                 _confirmedInstalledByGroupKey ?: @{},
             @"confirmedMemberByGroupKey":
                 _confirmedMemberByGroupKey ?: @{},
             @"bindings": bindings,
             @"bindingsByLooseKey": _bindingsByLooseCache ?: @{},
             @"aliases": [self aliasesSnapshot]};
}

- (void)recordBundleIDAlias:(NSString *)sourceBundleID real:(NSString *)realBundleID {
    if (sourceBundleID.length == 0 || realBundleID.length == 0 ||
        [sourceBundleID isEqualToString:realBundleID]) return;
    NSMutableDictionary *aliases =
        [[self storedObjectForKey:LCNPSBBIDAliasKey] mutableCopy] ?:
        [NSMutableDictionary dictionary];
    aliases[sourceBundleID] = realBundleID;
    _aliasesCache = [aliases copy];
    [self storeObject:aliases forKey:LCNPSBBIDAliasKey];
}

- (NSInteger)majorVersionOf:(NSString *)version {
    NSString *text = LCNPSBTrim(version ?: @"");
    if ([text hasPrefix:@"v"] || [text hasPrefix:@"V"]) {
        text = [text substringFromIndex:1];
    }
    NSInteger major = 0;
    BOOL any = NO;
    for (NSUInteger i = 0; i < text.length; i++) {
        unichar c = [text characterAtIndex:i];
        if (c < '0' || c > '9') break;
        major = major * 10 + (c - '0');
        any = YES;
    }
    return any ? major : -1;
}

- (BOOL)isNumericBuild:(NSString *)build {
    NSString *text = LCNPSBTrim(build ?: @"");
    if (text.length == 0) return NO;
    for (NSString *part in [text componentsSeparatedByString:@"."]) {
        if (part.length == 0) return NO;
        for (NSUInteger i = 0; i < part.length; i++) {
            unichar c = [part characterAtIndex:i];
            if (c < '0' || c > '9') return NO;
        }
    }
    return YES;
}

/// 两个版本条目谁更新：版本号 > build 号（都纯数字才比）> 日期。
- (NSComparisonResult)compareVersionEntry:(NSDictionary *)a
                                  toEntry:(NSDictionary *)b {
    NSComparisonResult byVersion =
        LCNPCompareVersions(a[@"version"], b[@"version"]);
    if (byVersion != NSOrderedSame) return byVersion;
    NSString *buildA = LCNPSBString(a[@"buildVersion"]) ?: @"";
    NSString *buildB = LCNPSBString(b[@"buildVersion"]) ?: @"";
    if ([self isNumericBuild:buildA] && [self isNumericBuild:buildB]) {
        NSComparisonResult byBuild = LCNPCompareVersions(buildA, buildB);
        if (byBuild != NSOrderedSame) return byBuild;
    }
    NSDate *dateA = LCNPSBParseDate(LCNPSBString(a[@"date"]));
    NSDate *dateB = LCNPSBParseDate(LCNPSBString(b[@"date"]));
    if (dateA != nil && dateB != nil) return [dateA compare:dateB];
    return NSOrderedSame;
}

- (NSDictionary *)latestVersionForApp:(NSDictionary *)app {
    NSDictionary *best = nil;
    for (NSDictionary *version in app[@"versions"] ?: @[]) {
        if (![version isKindOfClass:[NSDictionary class]]) continue;
        if (best == nil ||
            [self compareVersionEntry:version toEntry:best] ==
                NSOrderedDescending) {
            best = version;
        }
    }
    return best;
}

- (NSDictionary *)downloadableVersionForApp:(NSDictionary *)app {
    NSDictionary *best = nil;
    for (NSDictionary *version in app[@"versions"] ?: @[]) {
        if (![version isKindOfClass:[NSDictionary class]]) continue;
        if (LCNPSBBool(version[@"locked"], NO) ||
            ![self isValidDownloadURL:version[@"downloadURL"]]) continue;
        // app 级 locked 只在没有任何可下载版本时才算真锁定：
        // 最新版锁定但旧版可下载时，旧版仍是可更新目标。
        if (best == nil ||
            [self compareVersionEntry:version toEntry:best] ==
                NSOrderedDescending) {
            best = version;
        }
    }
    // app 级 locked 不整条跳过：以版本级 locked 为准，最新版锁定
    // 但旧版可下载时旧版仍是可更新目标，全锁定才返回 nil。
    return best;
}

- (BOOL)version:(NSDictionary *)version
    isNewerThanInstalled:(LCNPAppModel *)installed {
    if (version == nil || installed == nil) return NO;
    NSComparisonResult byVersion =
        LCNPCompareVersions(version[@"version"], installed.versionString);
    if (byVersion != NSOrderedSame) {
        return byVersion == NSOrderedDescending;
    }
    NSString *sourceBuild = LCNPSBString(version[@"buildVersion"]) ?: @"";
    NSString *installedBuild = installed.buildVersion ?: @"";
    if ([self isNumericBuild:sourceBuild] &&
        [self isNumericBuild:installedBuild]) {
        return LCNPCompareVersions(sourceBuild, installedBuild) ==
            NSOrderedDescending;
    }
    return NO;
}

/// 单个源成员对应的已安装应用：真实包名同包精确匹配；商店占位
/// 包名没有真实身份，同名且同版本系（主版本相同或刚升一位）直接
/// 匹配；跨大版本（已装 1.9 源上 3.0）要有确证才放行：同名已装
/// 只有一份、条目带开发者或图标、且源版本确实比已装新。同名多份
/// 分不清时仍按版本系挡，防把另一个同名应用认成更新。
- (LCNPAppModel *)installedAppForMember:(NSDictionary *)member
                         exactIdentity:(BOOL *)exactIdentity
                               context:(NSDictionary *)context {
    if (exactIdentity != NULL) *exactIdentity = NO;
    NSDictionary *app = member[@"app"];
    NSString *bundleID = app[@"bundleIdentifier"] ?: @"";
    NSDictionary *latest = [self downloadableVersionForApp:app] ?:
        [self latestVersionForApp:app];
    if (bundleID.length > 0 && ![bundleID hasPrefix:@"sb.store."]) {
        NSString *real = [self realBundleIDForSourceBundleID:bundleID
                                                     aliases:context[@"aliases"]];
        LCNPAppModel *best = nil;
        for (LCNPAppModel *copy in context[@"byBundle"][real] ?: @[]) {
            if (best == nil || LCNPVersionIsNewer(copy.versionString,
                                                  best.versionString)) {
                best = copy;
            }
        }
        if (best != nil) {
            if (exactIdentity != NULL) *exactIdentity = YES;
            return best;
        }
    }
    if (!LCNPSBBool(app[@"isStoreApp"], NO) &&
        ![bundleID hasPrefix:@"sb.store."]) return nil;
    NSInteger entryMajor = [self majorVersionOf:latest[@"version"]];
    if (entryMajor < 0) return nil;
    NSArray<LCNPAppModel *> *sameName =
        context[@"byName"][member[@"nameKey"]] ?: @[];
    // 跨大版本确证：同名已装唯一 + 条目有开发者/图标身份信息。
    BOOL crossMajorConfirmed = sameName.count == 1 &&
        (LCNPSBString(app[@"developerName"]).length > 0 ||
         LCNPSBString(app[@"iconURL"]).length > 0);
    LCNPAppModel *best = nil;
    for (LCNPAppModel *copy in sameName) {
        NSInteger installedMajor = [self majorVersionOf:copy.versionString];
        if (installedMajor < 0) continue;
        BOOL sameSeries = entryMajor == installedMajor ||
            entryMajor == installedMajor + 1;
        BOOL crossMajor = crossMajorConfirmed &&
            entryMajor > installedMajor + 1 &&
            [self version:latest isNewerThanInstalled:copy];
        if (!sameSeries && !crossMajor) continue;
        // 同名多份（曾装出带后缀包名的第二个）认原应用为更新
        // 目标：包名互为前缀时短的是原包名，否则认最早装的，
        // 覆盖它而不是继续更新第二个副本。
        if (best == nil) { best = copy; continue; }
        BOOL copyIsPrefix = copy.bundleId.length > 0 &&
            [best.bundleId hasPrefix:copy.bundleId] &&
            copy.bundleId.length < best.bundleId.length;
        BOOL bestIsPrefix = best.bundleId.length > 0 &&
            [copy.bundleId hasPrefix:best.bundleId] &&
            best.bundleId.length < copy.bundleId.length;
        NSDate *copyDate = copy.installationDate;
        NSDate *bestDate = best.installationDate;
        if (copyIsPrefix) {
            best = copy;
        } else if (!bestIsPrefix && copyDate != nil && bestDate != nil &&
                   [copyDate compare:bestDate] == NSOrderedAscending) {
            best = copy;
        }
    }
    return best;
}

- (NSDictionary *)updateCandidateForEntry:(NSDictionary *)entry {
    // 单一事实源：派生算过一轮后按钮/详情/入队只查候选表
    // O(1)，绝不逐格现算（run #79 绑定兜底每格建上下文+
    // 扫成员，打开页面就卡）。绑定候选由后台派生保证进表
    // 并回填全部绑定组，查不到即本轮无更新。派生从未算过
    // （冷启动目录未建）才单条现算兜底。
    if (entry[@"groupKey"] != nil && _derivedCatalog != nil &&
        _candidateByGroupKey != nil) {
        return _candidateByGroupKey[entry[@"groupKey"]];
    }
    return [self updateCandidateForEntry:entry
                                 context:[self candidateContext]];
}
/// 版本跳变合理性防线：源主版本比已装高出 5 个以上（如已装
/// WQ Files 0.9.80、某源标 13.7.1）多半是重名应用或源把版本
/// 标错，纯按数字段比较会误报更新。单源不报；至少两个不同源
/// 同包名（别名归一后）同可下载版本互相印证才放行。跳变
/// 不超过 4 个主版本的正常更新不受影响；主版本解析不出
/// （非数字开头）不拦，保持原判定。
- (BOOL)suspiciousVersionJumpForMember:(NSDictionary *)member
                                latest:(NSDictionary *)latest
                             installed:(LCNPAppModel *)installed
                                 entry:(NSDictionary *)entry
                               context:(NSDictionary *)context {
    NSInteger sourceMajor = [self majorVersionOf:latest[@"version"]];
    NSInteger installedMajor =
        [self majorVersionOf:installed.versionString];
    if (sourceMajor < 0 || installedMajor < 0 ||
        sourceMajor - installedMajor < 5) {
        return NO;
    }
    NSString *bundleID = [self realBundleIDForSourceBundleID:
        member[@"app"][@"bundleIdentifier"] ?: @""
        aliases:context[@"aliases"]].lowercaseString;
    if (bundleID.length == 0) return YES;
    NSMutableSet<NSString *> *sources = [NSMutableSet set];
    for (NSDictionary *other in [self membersForEntry:entry]) {
        NSString *otherBundle = [self realBundleIDForSourceBundleID:
            other[@"app"][@"bundleIdentifier"] ?: @""
            aliases:context[@"aliases"]].lowercaseString;
        if (![otherBundle isEqualToString:bundleID]) continue;
        NSDictionary *otherLatest =
            [self downloadableVersionForApp:other[@"app"]];
        if (otherLatest == nil ||
            LCNPCompareVersions(otherLatest[@"version"],
                                latest[@"version"]) != NSOrderedSame) {
            continue;
        }
        NSString *sourceID = LCNPSBString(other[@"sourceID"]);
        if (sourceID.length == 0) sourceID = LCNPSBString(other[@"id"]);
        if (sourceID.length > 0) [sources addObject:sourceID];
    }
    return sources.count < 2;
}

- (NSDictionary *)updateCandidateForEntry:(NSDictionary *)entry
                                  context:(NSDictionary *)context {
    // 手动绑定：用户已确证同一应用，成员身份不再逐个核，
    // 全组成员里取可下载最高版（锁定最新版更新则需解锁候选），
    // 版本比较照现有口径。跳变≥5 防线对手动绑定放行（用户
    // 确证，WQ 那种源标错版本用户绑了就是要它），但候选带
    // suspiciousJump 标，详情页提示版本跳变大。
    LCNPAppModel *bound = [self boundInstalledForEntry:entry
                                               context:context];
    if (bound != nil) {
        double boundAt = [[self bindingForEntry:entry
                                        context:context][@"boundAt"]
            doubleValue];
        NSDictionary *bestBound = nil;
        NSDictionary *bestBoundLocked = nil;
        for (NSDictionary *member in [self membersForEntry:entry]) {
            NSDictionary *app = member[@"app"];
            NSDictionary *downloadable =
                [self downloadableVersionForApp:app];
            NSDictionary *latestAll = [self latestVersionForApp:app];
            NSDictionary *latest = downloadable ?: latestAll;
            if (latest == nil) continue;
            BOOL locked = downloadable == nil;
            if (![self version:latest isNewerThanInstalled:bound]) {
                if (latestAll != nil && latestAll != latest &&
                    [self version:latestAll
                        isNewerThanInstalled:bound]) {
                    latest = latestAll;
                    locked = YES;
                } else {
                    continue;
                }
            }
            NSDictionary *candidate = @{
                @"member": member, @"installed": bound,
                @"latest": latest, @"exactIdentity": @YES,
                @"confirmedAlias": @NO, @"manualBinding": @YES,
                @"boundAt": @(boundAt),
                @"suspiciousJump": @([self
                    suspiciousVersionJumpForMember:member
                                            latest:latest
                                         installed:bound
                                             entry:entry
                                           context:context]),
                @"locked": @(locked),
            };
            if (locked) {
                if (bestBoundLocked == nil ||
                    [self compareVersionEntry:latest
                                      toEntry:bestBoundLocked[@"latest"]] ==
                        NSOrderedDescending) {
                    bestBoundLocked = candidate;
                }
            } else if (bestBound == nil ||
                [self compareVersionEntry:latest
                                  toEntry:bestBound[@"latest"]] ==
                    NSOrderedDescending) {
                bestBound = candidate;
            }
        }
        return bestBound ?: bestBoundLocked;
    }
    NSDictionary *best = nil;
    NSDictionary *bestLocked = nil;
    for (NSDictionary *member in [self membersForEntry:entry]) {
        NSDictionary *app = member[@"app"];
        // 全部版本里找可下载最高版：版本列表不保证排序，最新版
        // 锁定但旧版可下载且比已装新时，旧版也是更新目标。
        // 全锁定但最新版比已装新时生成需解锁候选（locked 标），
        // 更新页至少显示需解锁更新，不装已是最新。同版本新
        // build 也算更新。
        NSDictionary *downloadable = [self downloadableVersionForApp:app];
        NSDictionary *latestAll = [self latestVersionForApp:app];
        NSDictionary *latest = downloadable ?: latestAll;
        if (latest == nil) continue;
        BOOL locked = downloadable == nil;
        BOOL exact = NO;
        LCNPAppModel *installed = [self installedAppForMember:member
                                                exactIdentity:&exact
                                                      context:context];
        BOOL confirmedAlias = NO;
        if (installed == nil && entry[@"groupKey"] != nil) {
            // 确证别名通道：精确配对/别名唯一+佐证已在后台
            // 派生计算里核过（见 computeDerived），这里只查表。
            // 精确配对带成员限制时只认配对成员。视为确证身份：
            // 取最高版、派发覆盖认准这份已装（folderName 随
            // candidate.installed 走）。
            NSString *confirmedMemberID =
                context[@"confirmedMemberByGroupKey"][entry[@"groupKey"]];
            if (confirmedMemberID.length == 0 ||
                [confirmedMemberID isEqualToString:member[@"id"]]) {
                installed =
                    context[@"confirmedByGroupKey"][entry[@"groupKey"]];
            }
            if (installed != nil) {
                exact = YES;
                confirmedAlias = YES;
            }
        }
        // 锁定候选只认确证身份（真实包名/商店同名/确证别名）：
        // installedAppForMember 非商店占位外一律 nil，这里
        // installed 非 nil 即已过身份门槛，不会把未装锁定
        // 条目误报成更新。
        if (installed == nil) continue;
        if (![self version:latest isNewerThanInstalled:installed]) {
            // 可下载旧版不新、锁定最新版更新：转需解锁候选。
            if (latestAll != nil && latestAll != latest &&
                [self version:latestAll
                    isNewerThanInstalled:installed]) {
                latest = latestAll;
                locked = YES;
            } else {
                continue;
            }
        }
        // 可疑大跳变单源不报（见 suspiciousVersionJump）：
        // 只跳过这个成员，同组其它正常版本成员仍可成候选。
        // 候选没了，应用页按钮回落「打开/安装」，更新页与
        // 商店共用同一候选汇总，同步不报。
        if ([self suspiciousVersionJumpForMember:member
                                          latest:latest
                                       installed:installed
                                           entry:entry
                                         context:context]) {
            continue;
        }
        NSDictionary *candidate = @{
            @"member": member, @"installed": installed,
            @"latest": latest, @"exactIdentity": @(exact),
            @"confirmedAlias": @(confirmedAlias),
            @"locked": @(locked),
        };
        if (locked) {
            if (bestLocked == nil ||
                [self compareVersionEntry:latest
                                  toEntry:bestLocked[@"latest"]] ==
                    NSOrderedDescending) {
                bestLocked = candidate;
            }
            continue;
        }
        if (best == nil) { best = candidate; continue; }
        BOOL bestExact = [best[@"exactIdentity"] boolValue];
        if (exact != bestExact) {
            if (exact) best = candidate;
            continue;
        }
        // 身份确证（真实包名匹配）取最高版，一次更到位；
        // 非确证（占位/同名）保留最小新版，防别源虚高版本号
        // 把用户带去装改版，连更两次也比装错强。
        NSComparisonResult byVersion =
            [self compareVersionEntry:latest toEntry:best[@"latest"]];
        BOOL preferHigher = exact;
        if ((preferHigher && byVersion == NSOrderedDescending) ||
            (!preferHigher && byVersion == NSOrderedAscending)) {
            best = candidate;
            continue;
        }
        if (byVersion == NSOrderedSame &&
            [member[@"sourceRank"] integerValue] <
                [best[@"member"][@"sourceRank"] integerValue]) {
            best = candidate;
        }
    }
    // 有可下载更新优先；只有锁定新版时回需解锁候选。
    return best ?: bestLocked;
}

- (LCNPAppModel *)installedAppForEntry:(NSDictionary *)entry {
    NSDictionary *context = [self candidateContext];
    NSDictionary *candidate = [self updateCandidateForEntry:entry
                                                    context:context];
    return [self installedAppForEntry:entry context:context
                            candidate:candidate candidateComputed:YES];
}
/// candidate 已算过就复用：汇总里每条旧实现先算 candidate、
/// 再进 installedAppForEntry 把 candidate 重算一遍。
- (LCNPAppModel *)installedAppForEntry:(NSDictionary *)entry
                               context:(NSDictionary *)context
                             candidate:(NSDictionary *)candidate
                     candidateComputed:(BOOL)candidateComputed {
    LCNPAppModel *bound = [self boundInstalledForEntry:entry
                                               context:context];
    if (bound != nil) return bound;
    if (!candidateComputed) {
        candidate = [self updateCandidateForEntry:entry context:context];
    }
    if (candidate != nil) return candidate[@"installed"];
    LCNPAppModel *nameMatched = nil;
    for (NSDictionary *member in [self membersForEntry:entry]) {
        BOOL exact = NO;
        LCNPAppModel *app = [self installedAppForMember:member
                                          exactIdentity:&exact
                                                context:context];
        if (app == nil) continue;
        if (exact) return app;
        if (nameMatched == nil ||
            LCNPVersionIsNewer(app.versionString, nameMatched.versionString)) {
            nameMatched = app;
        }
    }
    return nameMatched;
}

/// 包名互为前缀且多出部分是 .后缀段（如 com.foo.bar 与
/// com.foo.bar.xxx，改版包常见）：显示层认同一应用。多出
/// 1 段直接认；多出 2 段以上还要宽松同名佐证，防 com.tencent
/// 这类大厂前缀把不同应用认成一个。短包名至少 2 段。
- (LCNPAppModel *)prefixMatchedInstalledForMember:(NSDictionary *)member
                                          context:(NSDictionary *)context {
    NSDictionary *app = member[@"app"];
    NSString *bundleID = app[@"bundleIdentifier"] ?: @"";
    if (bundleID.length == 0 || [bundleID hasPrefix:@"sb.store."]) {
        return nil;
    }
    NSString *real = [self realBundleIDForSourceBundleID:bundleID
                                                 aliases:context[@"aliases"]];
    NSArray<NSString *> *aliasKeys = LCNPSBLooseNameAliasKeys(app[@"name"]);
    NSArray<NSString *> *realParts =
        [real componentsSeparatedByString:@"."];
    if (realParts.count < 2) return nil;
    // 查表不遍历：已装更长（real 是前缀）查前缀索引；已装更短
    // （已装包名是 real 的点段前缀）逐段查 byBundle。候选集
    // 只有真正前缀相关的几份，逐格 O(段数+命中数)。
    NSMutableArray<LCNPAppModel *> *candidates = [NSMutableArray array];
    [candidates addObjectsFromArray:
        context[@"byBundlePrefix"][real] ?: @[]];
    for (NSUInteger cut = 2; cut < realParts.count; cut++) {
        NSString *prefix = [[realParts subarrayWithRange:
            NSMakeRange(0, cut)] componentsJoinedByString:@"."];
        [candidates addObjectsFromArray:
            context[@"byBundle"][prefix] ?: @[]];
    }
    LCNPAppModel *best = nil;
    NSInteger bestExtra = NSIntegerMax;
    for (LCNPAppModel *copy in candidates) {
        NSString *installedID = copy.bundleId ?: @"";
        NSInteger installedParts =
            (NSInteger)[installedID componentsSeparatedByString:@"."].count;
        NSInteger extra = labs(installedParts - (NSInteger)realParts.count);
        if (extra == 0) continue;
        if (extra >= 2) {
            BOOL aliasHit = NO;
            for (NSString *key in
                     LCNPSBLooseNameAliasKeys(copy.displayName)) {
                if ([aliasKeys containsObject:key]) {
                    aliasHit = YES;
                    break;
                }
            }
            if (!aliasHit) continue;
        }
        if (best == nil || extra < bestExtra ||
            (extra == bestExtra &&
             LCNPVersionIsNewer(copy.versionString, best.versionString))) {
            best = copy;
            bestExtra = extra;
        }
    }
    return best;
}

/// 宽松同名已装：去后缀/版本号/括号后与已装名相等才认，
/// 不看主版本同系——已装比源新也算已装（显示打开不显示
/// 安装）。同名多份先比包名接近度（前缀关系/共同段数），
/// 再挑版本最高；不同包名、接近度打平且主版本差 2 以上
/// 无法区分时宁可不认，防打开错应用。
- (LCNPAppModel *)looseNameInstalledForMember:(NSDictionary *)member
                                      context:(NSDictionary *)context {
    NSDictionary *app = member[@"app"];
    // 原宽松键+拼音/英文别名键的桶合并（去重）：GuoDuo 与
    // 果多在 guoduo 桶相遇。别名只进显示层，更新/派发不认。
    NSMutableArray<LCNPAppModel *> *merged = [NSMutableArray array];
    for (NSString *key in LCNPSBLooseNameAliasKeys(app[@"name"])) {
        for (LCNPAppModel *copy in context[@"byLooseName"][key] ?: @[]) {
            if (![merged containsObject:copy]) [merged addObject:copy];
        }
    }
    NSArray<LCNPAppModel *> *copies = merged;
    if (copies.count == 0) return nil;
    if (copies.count == 1) return copies.firstObject;
    NSString *bundleID = app[@"bundleIdentifier"] ?: @"";
    NSString *real = [bundleID hasPrefix:@"sb.store."] ? @""
        : [self realBundleIDForSourceBundleID:bundleID
                                      aliases:context[@"aliases"]];
    NSArray<NSString *> *realParts =
        [real componentsSeparatedByString:@"."];
    LCNPAppModel *best = nil;
    NSInteger bestScore = -1;
    NSInteger secondScore = -1;
    for (LCNPAppModel *copy in copies) {
        NSInteger score = 0;
        if (real.length > 0 && copy.bundleId.length > 0) {
            if ([copy.bundleId hasPrefix:
                    [real stringByAppendingString:@"."]] ||
                [real hasPrefix:
                    [copy.bundleId stringByAppendingString:@"."]]) {
                score = 100;
            } else {
                NSArray<NSString *> *parts =
                    [copy.bundleId componentsSeparatedByString:@"."];
                NSUInteger common = 0;
                while (common < MIN(parts.count, realParts.count) &&
                       [parts[common] isEqualToString:realParts[common]]) {
                    common++;
                }
                score = (NSInteger)common * 10;
            }
        }
        if (best == nil || score > bestScore ||
            (score == bestScore &&
             LCNPVersionIsNewer(copy.versionString, best.versionString))) {
            if (best != nil && score != bestScore) {
                secondScore = MAX(secondScore, bestScore);
            }
            best = copy;
            bestScore = score;
        } else {
            secondScore = MAX(secondScore, score);
        }
    }
    if (best == nil) return nil;
    if (bestScore == secondScore) {
        // 接近度打平：同包名多份挑最高版没问题；不同包名且
        // 主版本差 2 以上分不清是哪一个，不认。
        for (LCNPAppModel *copy in copies) {
            if (copy == best) continue;
            if ([copy.bundleId isEqualToString:best.bundleId]) continue;
            NSInteger diff = labs([self majorVersionOf:copy.versionString] -
                                  [self majorVersionOf:best.versionString]);
            if (diff >= 2) return nil;
        }
    }
    return best;
}

- (LCNPAppModel *)displayInstalledAppForEntry:(NSDictionary *)entry {
    return [self displayInstalledAppForEntry:entry candidate:nil
                           candidateComputed:NO];
}
- (LCNPAppModel *)displayInstalledAppForEntry:(NSDictionary *)entry
                                    candidate:(NSDictionary *)candidate
                            candidateComputed:(BOOL)candidateComputed {
    return [self displayInstalledAppForEntry:entry
                                   candidate:candidate
                           candidateComputed:candidateComputed
                                     context:[self candidateContext]
                          includePropagated:YES];
}
/// context 版供后台派生计算用捕获快照算传播种子；
/// includePropagated=NO 时不查传播索引，防种子自我传播/
/// 拿旧索引当新证据。主线程显示路径查表 O(1)，不遍历。
- (LCNPAppModel *)displayInstalledAppForEntry:(NSDictionary *)entry
                                    candidate:(NSDictionary *)candidate
                            candidateComputed:(BOOL)candidateComputed
                                      context:(NSDictionary *)context
                           includePropagated:(BOOL)includePropagated {
    LCNPAppModel *bound = [self boundInstalledForEntry:entry
                                               context:context];
    if (bound != nil) return bound;
    if (includePropagated && entry[@"groupKey"] != nil &&
        _derivedCatalog == _catalog &&
        _displayInstalledByGroupKey != nil) {
        LCNPAppModel *hit =
            _displayInstalledByGroupKey[entry[@"groupKey"]];
        if (hit != nil) return hit;
        // 派生第一遍已对全目录算过严格+宽松识别，没命中即
        // 未装，不再逐格重跑前缀/别名匹配。
        if (candidateComputed && candidate == nil) return nil;
    }
    LCNPAppModel *strict = [self installedAppForEntry:entry
                                              context:context
                                            candidate:candidate
                                    candidateComputed:candidateComputed];
    if (strict != nil) return strict;
    LCNPAppModel *best = nil;
    for (NSDictionary *member in [self membersForEntry:entry]) {
        LCNPAppModel *app =
            [self prefixMatchedInstalledForMember:member context:context] ?:
            [self looseNameInstalledForMember:member context:context];
        if (app != nil && (best == nil ||
            LCNPVersionIsNewer(app.versionString, best.versionString))) {
            best = app;
        }
    }
    if (best != nil) return best;
    if (includePropagated && entry[@"groupKey"] != nil) {
        return _displayPropagatedInstalled[entry[@"groupKey"]];
    }
    return nil;
}

- (LCNPAppModel *)installedCopyForUpToDateEntry:(NSDictionary *)entry {
    NSDictionary *info = entry[@"upToDateInstalled"];
    if (![info isKindOfClass:[NSDictionary class]]) return nil;
    NSString *folderName = LCNPSBString(info[@"folderName"]);
    NSString *bundleID = LCNPSBString(info[@"bundleId"]);
    NSMutableArray<LCNPAppModel *> *copies = [NSMutableArray array];
    if (bundleID.length > 0) {
        [copies addObjectsFromArray:_installedByBundleID[bundleID] ?: @[]];
    }
    NSString *nameKey = LCNPSBNormalizedName(info[@"name"]);
    if (nameKey.length > 0) {
        for (LCNPAppModel *copy in _installedByNameKey[nameKey] ?: @[]) {
            if (![copies containsObject:copy]) [copies addObject:copy];
        }
    }
    if (folderName.length > 0) {
        for (LCNPAppModel *copy in copies) {
            if ([copy.folderName isEqualToString:folderName]) return copy;
        }
        // 文件夹对不上绝不拿同包名/同名另一份顶替：那份可能
        // 已被删/覆盖成新文件夹，等已装重扫+派生重算换新行。
        return nil;
    }
    return copies.count == 1 ? copies.firstObject : nil;
}

- (NSDictionary *)cardStateForEntry:(NSDictionary *)entry {
    // 版本串任一输入变了整表失效：派生代次、已装名单代次、
    // 任务快照指针（进度发布换新快照）、目录指针。
    // 令牌带已发布汇总/候选表指针：代次在调度时就递增，
    // 计算中建的卡会把旧状态缓存到新代次下，算完不失效
    // 按钮就停在旧判定、与更新页分叉。
    NSString *version = [NSString stringWithFormat:@"%lu|%lu|%p|%p|%p|%p",
        (unsigned long)_derivedGeneration,
        (unsigned long)_installedGeneration,
        [LCNPSBDownloadEngine sharedEngine].jobsSnapshot,
        _catalog, _updateSummaryCache, _candidateByGroupKey];
    if (![_cardStateCacheVersion isEqualToString:version]) {
        [_cardStateCache removeAllObjects];
        _cardStateCacheVersion = version;
    }
    NSDictionary *upToDateInfo = entry[@"upToDateInstalled"];
    NSString *key = [NSString stringWithFormat:@"%@|%@|%@",
        entry[@"groupKey"] ?: entry[@"id"] ?: @"",
        entry[@"preferredMemberID"] ?: @"",
        upToDateInfo[@"folderName"] ?: @""];
    NSDictionary *cached = _cardStateCache[key];
    if (cached != nil) return cached;
    NSDictionary *best = [self bestEntryForEntry:entry];
    NSDictionary *latest =
        [self downloadableVersionForApp:best[@"app"]] ?:
        [self latestVersionForApp:best[@"app"]];
    NSDictionary *state = [self installStateForEntry:entry];
    // 已是最新行只认钉住文件夹的那份已装，不走宽松显示识别
    // （宽松会按包名前缀/同名挑最高版，同包多份串到别份）。
    LCNPAppModel *installed = upToDateInfo != nil
        ? [self installedCopyForUpToDateEntry:entry]
        : [self displayInstalledAppForEntry:entry
            candidate:nil candidateComputed:YES];
    NSMutableDictionary *snapshot = [@{
        @"best": best ?: entry,
        @"state": state ?: @{},
        @"memberCount": @([self membersForEntry:entry].count),
        @"bound": @([self isManuallyBoundEntry:entry]),
        @"upToDate": @(upToDateInfo != nil),
    } mutableCopy];
    if (upToDateInfo != nil) {
        snapshot[@"upToDateInstalledInfo"] = upToDateInfo;
    }
    if (latest != nil) snapshot[@"latest"] = latest;
    if (installed != nil) snapshot[@"installed"] = installed;
    NSDictionary *result = [snapshot copy];
    if (_cardStateCache.count < 4096) _cardStateCache[key] = result;
    return result;
}

- (NSDictionary *)installStateForEntry:(NSDictionary *)entry {
    LCNPSBDownloadEngine *engine = [LCNPSBDownloadEngine sharedEngine];
    // candidate 只算一次：任务认领、更新判定、已装显示共用。
    NSDictionary *candidate = [self updateCandidateForEntry:entry];
    BOOL candidateComputed = YES;
    LCNPAppModel *targetInstalled = candidate[@"installed"];
    // 已是最新行钉住文件夹那份：无更新候选时任务认领也认
    // 准这份，不串到同包名别份。
    NSDictionary *upToDateInfo = entry[@"upToDateInstalled"];
    if (targetInstalled == nil &&
        [upToDateInfo isKindOfClass:[NSDictionary class]]) {
        targetInstalled = [self installedCopyForUpToDateEntry:entry];
    }
    BOOL hasPinned = [upToDateInfo isKindOfClass:[NSDictionary class]];
    NSString *pinnedBundle = hasPinned
        ? LCNPSBString(upToDateInfo[@"bundleId"]) : nil;
    NSString *pinnedFolder = hasPinned
        ? LCNPSBString(upToDateInfo[@"folderName"]) : nil;
    // 成员源包名/真实包名集合：无候选（新装/已装无更新）时
    // 按源包名认领任务用。
    NSMutableSet<NSString *> *memberBundles = [NSMutableSet set];
    for (NSDictionary *member in [self membersForEntry:entry]) {
        NSString *bundleID = member[@"app"][@"bundleIdentifier"];
        if (bundleID.length == 0) continue;
        [memberBundles addObject:bundleID];
        NSString *real = [self realBundleIDForSourceBundleID:bundleID];
        if (real.length > 0) [memberBundles addObject:real];
    }
    NSArray<NSDictionary *> *jobsSnapshot = [engine jobsSnapshot];
    if (targetInstalled == nil && pinnedBundle.length == 0 &&
        jobsSnapshot.count > 0) {
        // 已装无更新（重装/绑定）时 candidate 为 nil，但带
        // target 的在途任务仍要认领；只在确有相关任务时才
        // 查严格已装，不给每格卡片加现算。
        BOOL relevantJob = NO;
        for (NSDictionary *job in jobsSnapshot) {
            if ([memberBundles containsObject:
                    LCNPSBString(job[@"bundleIdentifier"]) ?: @""] ||
                [memberBundles containsObject:
                    LCNPSBString(job[@"realBundleIdentifier"]) ?: @""] ||
                [memberBundles containsObject:
                    LCNPSBString(job[@"targetBundleIdentifier"]) ?: @""]) {
                relevantJob = YES;
                break;
            }
        }
        if (relevantJob) {
            targetInstalled = [self installedAppForEntry:entry
                                                 context:[self candidateContext]
                                               candidate:candidate
                                       candidateComputed:YES];
        }
    }
    // 先扫全部 active 再看 failed：一份旧失败任务不能盖住
    // 另一份正在下载/暂停的任务，行按钮要跟在途任务走。
    // 源刷新出新版本时同 target 在途任务（版本比候选最新
    // 旧、但比已装新）仍认领，行显暂停/下载中可继续，
    // 不因版本对不上就变回「更新」另开一条。
    NSDictionary *bestActive = nil;
    NSDictionary *bestFailed = nil;
    BOOL bestFailedIsInstall = NO;
    for (NSDictionary *job in jobsSnapshot) {
        BOOL matches = NO;
        if (candidate != nil) {
            // 更新行严格核 targetBundle+targetFolder。
            matches = [self job:job matchesVisibleCandidate:candidate
                                                      entry:entry];
        } else if (targetInstalled != nil ||
                   pinnedBundle.length > 0) {
            // 入队 target 优先原包名，这里同口径认领；旧任务
            // 带改名 bundleId 的在下面一并认。
            NSString *wantBundle =
                targetInstalled.originalBundleId.length > 0
                    ? targetInstalled.originalBundleId
                    : (targetInstalled.bundleId.length > 0
                           ? targetInstalled.bundleId : pinnedBundle);
            NSString *wantFolder = targetInstalled.folderName.length > 0
                ? targetInstalled.folderName : pinnedFolder;
            NSString *jobTargetBundle =
                LCNPSBString(job[@"targetBundleIdentifier"]);
            NSString *jobTargetFolder =
                LCNPSBString(job[@"targetFolderName"]);
            if (jobTargetBundle.length > 0) {
                matches = ([jobTargetBundle isEqualToString:wantBundle] ||
                           [jobTargetBundle isEqualToString:
                               targetInstalled.bundleId ?: @""]) &&
                    (jobTargetFolder.length == 0 ||
                     [jobTargetFolder isEqualToString:wantFolder]);
                // 同包多份且任务没带文件夹：认不准是哪份，不串。
                if (matches && jobTargetFolder.length == 0 &&
                    [_installedByBundleID[wantBundle] count] > 1) {
                    matches = NO;
                }
            } else if (jobTargetFolder.length > 0) {
                matches = [jobTargetFolder isEqualToString:wantFolder] &&
                    ([memberBundles containsObject:
                         LCNPSBString(job[@"bundleIdentifier"]) ?: @""] ||
                     [memberBundles containsObject:
                         LCNPSBString(job[@"realBundleIdentifier"]) ?: @""]);
            } else {
                matches = [memberBundles containsObject:
                              LCNPSBString(job[@"bundleIdentifier"]) ?: @""] ||
                    [memberBundles containsObject:
                        LCNPSBString(job[@"realBundleIdentifier"]) ?: @""];
                if (matches &&
                    [_installedByBundleID[wantBundle] count] > 1) {
                    matches = NO;
                }
            }
        } else {
            // 未装新装：带 target 的任务是某份已装的更新，
            // 不认到未装卡上；无 target 按源包名/真实包名认。
            if (LCNPSBString(job[@"targetBundleIdentifier"]).length == 0 &&
                LCNPSBString(job[@"targetFolderName"]).length == 0) {
                matches = [memberBundles containsObject:
                              LCNPSBString(job[@"bundleIdentifier"]) ?: @""] ||
                    [memberBundles containsObject:
                        LCNPSBString(job[@"realBundleIdentifier"]) ?: @""];
            }
        }
        if (!matches) continue;
        NSString *state = job[@"state"];
        NSString *dispatch = job[@"dispatchState"];
        BOOL waiting = [state isEqualToString:@"completed"] &&
            [dispatch isEqualToString:@"waitingResult"];
        // 更新候选下旧任务不再认领，行回更新判定显示更新；
        // 但任务版本已达候选最新版（含同版本/build-only 真
        // 更新）必须认领，待发送点按才能催派发、不另
        // 开重复任务。等待确认/已暂停派发始终认领收尾。
        if (candidate != nil && targetInstalled != nil && !waiting &&
            ![dispatch isEqualToString:@"pausedDispatch"]) {
            NSDictionary *jobVersion = @{
                @"version": LCNPSBString(job[@"version"]) ?: @"",
                @"buildVersion": LCNPSBString(job[@"build"]) ?: @"",
            };
            NSString *latestVersion =
                LCNPSBString(candidate[@"latest"][@"version"]);
            BOOL reachesLatest = latestVersion.length > 0 &&
                LCNPCompareVersions(job[@"version"], latestVersion) !=
                    NSOrderedAscending;
            if (!reachesLatest &&
                ![self version:jobVersion
                    isNewerThanInstalled:targetInstalled]) {
                continue;
            }
        }
        // 选 job 走统一规则 progressRankForJob/job:beatsJob:
        // （商店/源页/桌面同一口径），不再本地另排一套。
        if ([self progressRankForJob:job] <= 4) {
            if ([self job:job beatsJob:bestActive]) {
                bestActive = job;
            }
            continue;
        }
        BOOL installFailed = [state isEqualToString:@"completed"] &&
            [dispatch isEqualToString:@"failed"];
        BOOL downloadFailed = [state isEqualToString:@"failed"];
        if (installFailed || downloadFailed) {
            if ([self job:job beatsJob:bestFailed]) {
                bestFailed = job;
                bestFailedIsInstall = installFailed;
            }
        }
    }
    if (bestActive != nil) {
        NSDictionary *job = bestActive;
        NSString *state = job[@"state"];
        NSString *dispatch = job[@"dispatchState"];
        if ([state isEqualToString:@"completed"] &&
            ([dispatch isEqualToString:@"deferred"] ||
             [dispatch isEqualToString:@"pausedDispatch"])) {
            // 待发送/已暂停派发：下载已完成、还没交宿主
            // （或已暂停等待），全程进度停在下载段终点
            // 90% 等待安装，不先冲 100% 再回头；
            // dispatchState 带出去，点按分催派发/暂停口径。
            return @{@"kind": @"installing",
                     @"message": [dispatch
                         isEqualToString:@"pausedDispatch"]
                         ? @"已暂停安装" : @"等待安装",
                     @"dispatchState": dispatch ?: @"",
                     @"progress": @(LCNPSBOverallWaitingProgress),
                     @"job": job};
        }
        if ([state isEqualToString:@"completed"]) {
            NSTimeInterval since = [job[@"dispatchStartedAt"] doubleValue];
            if (since <= 0) since = [NSDate date].timeIntervalSince1970;
            NSTimeInterval elapsed =
                MAX(0, [NSDate date].timeIntervalSince1970 - since);
            return @{@"kind": @"installing", @"since": @(since),
                     @"dispatchState": dispatch ?: @"",
                     @"progress": @(LCNPSBOverallInstallProgress(elapsed)),
                     @"job": job};
        }
        if ([state isEqualToString:@"preparing"]) {
            return @{@"kind": @"preparing",
                     @"progress": @(LCNPSBOverallDownloadProgress(
                         [engine progressForJob:job])),
                     @"speed": @([engine speedForJob:job]), @"job": job};
        }
        if ([state isEqualToString:@"queued"]) {
            NSMutableDictionary *queued = [@{
                @"kind": @"queued", @"job": job,
                @"progress": @(LCNPSBOverallDownloadProgress(
                    [engine progressForJob:job])),
            } mutableCopy];
            if (job[@"errorMessage"] != nil) {
                queued[@"message"] = job[@"errorMessage"];
            }
            return queued;
        }
        if ([state isEqualToString:@"paused"]) {
            return @{@"kind": @"paused",
                     @"progress": @(LCNPSBOverallDownloadProgress(
                         [engine progressForJob:job])),
                     @"speed": @([engine speedForJob:job]), @"job": job};
        }
        return @{@"kind": @"downloading",
                 @"progress": @(LCNPSBOverallDownloadProgress(
                     [engine progressForJob:job])),
                 @"speed": @([engine speedForJob:job]), @"job": job};
    }
    if (bestFailed != nil) {
        if (bestFailedIsInstall) {
            return @{@"kind": @"installFailed",
                     @"message": bestFailed[@"dispatchMessage"] ?: @"安装失败",
                     @"job": bestFailed};
        }
        return @{@"kind": @"downloadFailed",
                 @"message": bestFailed[@"errorMessage"] ?: @"下载失败",
                 @"job": bestFailed};
    }
    BOOL allLocked = YES;
    for (NSDictionary *member in [self membersForEntry:entry]) {
        // 有任一可下载版本就不算全锁定（最新版锁定旧版可下同理）。
        if ([self downloadableVersionForApp:member[@"app"]] != nil) {
            allLocked = NO;
        }
    }
    if (!candidateComputed) {
        candidate = [self updateCandidateForEntry:entry];
        candidateComputed = YES;
    }
    if (candidate != nil) {
        LCNPAppModel *installed = candidate[@"installed"];
        // 候选是同一已装应用的赢家、会回填到同名各组，
        // 但本条卡片自己版本不比已装新时不许跟着显示
        // 「更新」：已装果多 1.3.2，AltGallery GuoDuo
        // 1.3.2 同版本曾显示更新（run #76 真机）。搜索
        // 按源分卡只看该成员，合并卡看全组成员；本条
        // 可下载新版才「更新」，只有锁定新版才「需解锁」，
        // 都不新回落「打开」。
        NSString *preferredID = entry[@"preferredMemberID"];
        // 更新页行/赢家行：preferredMemberID 正是候选赢家成员，
        // 胶囊直接按候选判定（可下载=更新、锁定=需解锁），
        // 不再逐成员复核把行按钮打回「打开」（run #79 果多
        // 在更新页按钮却是打开）。同版本回填组 preferred 不是
        // 赢家成员，仍走下面逐成员复核显示「打开」。
        if (preferredID.length > 0 &&
            [preferredID isEqualToString:candidate[@"member"][@"id"]]) {
            return @{@"kind": [candidate[@"locked"] boolValue]
                         ? @"locked" : @"updateAvailable",
                     @"installedVersion":
                         installed.versionString ?: @""};
        }
        BOOL entryDownloadableNewer = NO;
        BOOL entryLockedNewer = NO;
        for (NSDictionary *member in [self membersForEntry:entry]) {
            if (preferredID.length > 0 &&
                ![member[@"id"] isEqualToString:preferredID]) {
                continue;
            }
            NSDictionary *downloadable =
                [self downloadableVersionForApp:member[@"app"]];
            NSDictionary *latestAll =
                [self latestVersionForApp:member[@"app"]];
            if (downloadable != nil &&
                [self version:downloadable
                    isNewerThanInstalled:installed]) {
                entryDownloadableNewer = YES;
            }
            if (latestAll != nil && latestAll != downloadable &&
                [self version:latestAll
                    isNewerThanInstalled:installed]) {
                entryLockedNewer = YES;
            }
        }
        if (!entryDownloadableNewer && !entryLockedNewer) {
            return @{@"kind": @"installed",
                     @"installedVersion": installed.versionString ?: @""};
        }
        // 锁定新版候选：按钮显示需解锁，不显示更新误导点按
        // 入队（无可下载链接）；更新页行仍在。本条只有
        // 锁定新版（如 91Sign 卡）同样需解锁，不借别源
        // 可下载赢家显示更新。
        if ([candidate[@"locked"] boolValue] ||
            !entryDownloadableNewer) {
            return @{@"kind": @"locked",
                     @"installedVersion": installed.versionString ?: @""};
        }
        return @{@"kind": @"updateAvailable",
                 @"installedVersion": installed.versionString ?: @""};
    }
    // 已装显示走宽松识别（包名前缀/去后缀同名/已装比源新）；
    // 上面更新候选仍是严格口径，宽松认到的不报更新不覆盖。
    // 已装优先于锁定：装了的显示「打开」，不因源锁定挡住。
    if ([self displayInstalledAppForEntry:entry candidate:candidate
                        candidateComputed:candidateComputed] != nil) {
        return @{@"kind": @"installed"};
    }
    if (allLocked) return @{@"kind": @"locked"};
    return @{@"kind": @"notInstalled"};
}

#pragma mark 更新列表

- (NSSet<NSString *> *)ignoredKeys {
    if (_ignoredKeysCache == nil) {
        id stored = [self storedObjectForKey:LCNPSBIgnoredKey];
        _ignoredKeysCache = [stored isKindOfClass:[NSArray class]]
            ? [NSSet setWithArray:stored] : [NSSet set];
    }
    return _ignoredKeysCache;
}
- (NSDictionary *)skippedVersions {
    if (_skippedCache == nil) {
        id stored = [self storedObjectForKey:LCNPSBSkippedKey];
        _skippedCache = [stored isKindOfClass:[NSDictionary class]] ? stored : @{};
    }
    return _skippedCache;
}
- (NSDictionary *)ignoredAt {
    if (_ignoredAtCache == nil) {
        id stored = [self storedObjectForKey:LCNPSBIgnoredAtKey];
        _ignoredAtCache = [stored isKindOfClass:[NSDictionary class]]
            ? stored : @{};
    }
    return _ignoredAtCache;
}
- (NSDictionary *)skippedAt {
    if (_skippedAtCache == nil) {
        id stored = [self storedObjectForKey:LCNPSBSkippedAtKey];
        _skippedAtCache = [stored isKindOfClass:[NSDictionary class]]
            ? stored : @{};
    }
    return _skippedAtCache;
}
/// 忽略/跳过的身份键：update:<包名>|<文件夹>。与 groupKey
/// 双记双查——商店入口只有 updateKey/文件夹、源页入口是
/// 条目 groupKey，两边落到同一身份键，口径天然一致；同一
/// 已装多组条目也不会忽略一组、另一组顶上来。
- (NSString *)ignoreIdentityKeyForCandidate:(NSDictionary *)candidate {
    LCNPAppModel *installed = candidate[@"installed"];
    if (installed.bundleId.length == 0) return nil;
    return [NSString stringWithFormat:@"update:%@|%@",
        installed.bundleId, installed.folderName ?: @""];
}
/// 条目的忽略身份键：候选快照优先；已忽略条目候选不在
/// 表里，退回派生时钉住的 ignoredInstalled。
- (NSString *)ignoreIdentityKeyForEntry:(NSDictionary *)entry {
    // 可见行身份认派生快照那份候选（与商店行/更新页行同一
    // 已装），现算候选可能认到同包名另一份，身份键记错份
    // 就忽略了个寂寞。快照没有才现算/退回钉住身份。
    NSString *key = [self ignoreIdentityKeyForCandidate:
        [self candidateForVisibleUpdateEntry:entry] ?:
        [self updateCandidateForEntry:entry]];
    if (key.length > 0) return key;
    NSDictionary *pinned = entry[@"ignoredInstalled"];
    NSString *bundleID = LCNPSBString(pinned[@"bundleId"]);
    if (bundleID.length == 0) return nil;
    return [NSString stringWithFormat:@"update:%@|%@",
        bundleID, LCNPSBString(pinned[@"folderName"]) ?: @""];
}
- (BOOL)ignoreEntry:(NSDictionary *)entry {
    NSMutableSet *keys = [[self ignoredKeys] mutableCopy];
    if (entry[@"groupKey"] != nil) [keys addObject:entry[@"groupKey"]];
    NSString *identityKey = [self ignoreIdentityKeyForEntry:entry];
    if (identityKey.length > 0) [keys addObject:identityKey];
    // 一把键都没记上（无 groupKey 又认不到已装身份）不假装
    // 成功：旧口径只要旧记录非空就存盘重算，点了没反应。
    if (entry[@"groupKey"] == nil && identityKey.length == 0) return NO;
    _ignoredKeysCache = [keys copy];
    [self storeObject:[keys allObjects] forKey:LCNPSBIgnoredKey];
    NSMutableDictionary *at = [[self ignoredAt] mutableCopy];
    NSNumber *now = @([NSDate date].timeIntervalSince1970);
    if (entry[@"groupKey"] != nil) at[entry[@"groupKey"]] = now;
    if (identityKey.length > 0) at[identityKey] = now;
    _ignoredAtCache = [at copy];
    [self storeObject:at forKey:LCNPSBIgnoredAtKey];
    [self scheduleDerivedRecomputePublishInfos:YES completion:nil];
    LCNPSBPostChanged();
    return YES;
}
- (BOOL)skipVersionForEntry:(NSDictionary *)entry {
    // 版本与身份都认可见快照候选：现算候选版本/已装与行面
    // 对不上时，跳过记的是另一个版本，行照样留着。
    NSDictionary *candidate = [self candidateForVisibleUpdateEntry:entry] ?:
        [self updateCandidateForEntry:entry];
    NSDictionary *best = candidate[@"member"] ?: [self bestEntryForEntry:entry];
    NSString *version = candidate[@"latest"][@"version"] ?:
        [self latestVersionForApp:best[@"app"]][@"version"];
    if (version.length == 0) return NO;
    NSString *identityKey =
        [self ignoreIdentityKeyForCandidate:candidate] ?:
        [self ignoreIdentityKeyForEntry:entry];
    if (entry[@"groupKey"] == nil && identityKey.length == 0) return NO;
    NSMutableDictionary *skipped = [[self skippedVersions] mutableCopy];
    if (entry[@"groupKey"] != nil) skipped[entry[@"groupKey"]] = version;
    if (identityKey.length > 0) skipped[identityKey] = version;
    _skippedCache = [skipped copy];
    [self storeObject:skipped forKey:LCNPSBSkippedKey];
    NSMutableDictionary *at = [[self skippedAt] mutableCopy];
    NSNumber *now = @([NSDate date].timeIntervalSince1970);
    if (entry[@"groupKey"] != nil) at[entry[@"groupKey"]] = now;
    if (identityKey.length > 0) at[identityKey] = now;
    _skippedAtCache = [at copy];
    [self storeObject:at forKey:LCNPSBSkippedAtKey];
    [self scheduleDerivedRecomputePublishInfos:YES completion:nil];
    LCNPSBPostChanged();
    return YES;
}
- (void)unignoreEntry:(NSDictionary *)entry {
    NSMutableSet *keys = [[self ignoredKeys] mutableCopy];
    if (entry[@"groupKey"] != nil) {
        [keys removeObject:entry[@"groupKey"]];
    }
    NSString *identityKey = [self ignoreIdentityKeyForEntry:entry];
    if (identityKey.length > 0) [keys removeObject:identityKey];
    _ignoredKeysCache = [keys copy];
    [self storeObject:[keys allObjects] forKey:LCNPSBIgnoredKey];
    NSMutableDictionary *skipped = [[self skippedVersions] mutableCopy];
    if (entry[@"groupKey"] != nil) {
        [skipped removeObjectForKey:entry[@"groupKey"]];
    }
    if (identityKey.length > 0) {
        [skipped removeObjectForKey:identityKey];
    }
    _skippedCache = [skipped copy];
    [self storeObject:skipped forKey:LCNPSBSkippedKey];
    NSMutableDictionary *ignoredAt = [[self ignoredAt] mutableCopy];
    NSMutableDictionary *skippedAt = [[self skippedAt] mutableCopy];
    if (entry[@"groupKey"] != nil) {
        [ignoredAt removeObjectForKey:entry[@"groupKey"]];
        [skippedAt removeObjectForKey:entry[@"groupKey"]];
    }
    if (identityKey.length > 0) {
        [ignoredAt removeObjectForKey:identityKey];
        [skippedAt removeObjectForKey:identityKey];
    }
    _ignoredAtCache = [ignoredAt copy];
    _skippedAtCache = [skippedAt copy];
    [self storeObject:ignoredAt forKey:LCNPSBIgnoredAtKey];
    [self storeObject:skippedAt forKey:LCNPSBSkippedAtKey];
    [self scheduleDerivedRecomputePublishInfos:YES completion:nil];
    LCNPSBPostChanged();
}

/// 商店忽略/跳过：与源页同一可见候选快照定位条目（带
/// updateKey/文件夹精确找，认不到不动作、不回落同包名
/// 第一条），再走源页同一 ignore/skip（身份键双记），
/// 商店行与源页更新行同轮一起消失/恢复。
- (void)ignoreOrSkipVisibleUpdateForBundleID:(NSString *)bundleID
                                     version:(NSString *)version
                                   updateKey:(NSString *)updateKey
                                  folderName:(NSString *)folderName
                                        skip:(BOOL)skip
                                  completion:(void (^)(NSString *))completion {
    NSDictionary *entry = [self visibleUpdateEntryForBundleID:bundleID
                                                       version:version
                                                     updateKey:updateKey
                                                    folderName:folderName];
    if (entry == nil) {
        if (completion != nil) {
            completion(@"源里没找到这个更新，请下拉刷新后重试");
        }
        return;
    }
    BOOL done = skip ? [self skipVersionForEntry:entry]
                     : [self ignoreEntry:entry];
    if (completion != nil) {
        completion(done ? nil
            : @"没认准这个更新对应的已装应用，请下拉刷新后重试");
    }
}
- (void)ignoreVisibleUpdateForBundleID:(NSString *)bundleID
                               version:(NSString *)version
                             updateKey:(NSString *)updateKey
                            folderName:(NSString *)folderName
                            completion:(void (^)(NSString *))completion {
    [self ignoreOrSkipVisibleUpdateForBundleID:bundleID version:version
        updateKey:updateKey folderName:folderName skip:NO
        completion:completion];
}
- (void)skipVisibleUpdateForBundleID:(NSString *)bundleID
                             version:(NSString *)version
                           updateKey:(NSString *)updateKey
                          folderName:(NSString *)folderName
                          completion:(void (^)(NSString *))completion {
    [self ignoreOrSkipVisibleUpdateForBundleID:bundleID version:version
        updateKey:updateKey folderName:folderName skip:YES
        completion:completion];
}

#pragma mark 手动绑定已装应用

- (NSDictionary *)manualBindingsSnapshot {
    if (_bindingsCache == nil) {
        id stored = [self storedObjectForKey:LCNPSBBindingsKey];
        _bindingsCache = [stored isKindOfClass:[NSDictionary class]]
            ? stored : @{};
    }
    return _bindingsCache;
}

/// 按绑定解析已装：先认准 folderName 那份拷贝；文件夹不在了
/// 但同包名还在（删了重装文件夹名会变）认同包名最高版；
/// 同包名也没有（真被删）返回 nil，调用方回退自动匹配，
/// 绑定记录保留，用户重装回来自动认回。
/// 条目对应的绑定：先认 groupKey 直绑；没有再按成员别名键
/// 跨组认（绑旧版组、新版组同名/拼音别名命中同一绑定）。
- (NSDictionary *)bindingForEntry:(NSDictionary *)entry
                          context:(NSDictionary *)context {
    NSString *groupKey = entry[@"groupKey"];
    NSDictionary *binding = groupKey.length > 0
        ? context[@"bindings"][groupKey] : nil;
    if ([binding isKindOfClass:[NSDictionary class]]) return binding;
    NSDictionary *byLoose = context[@"bindingsByLooseKey"];
    if (byLoose.count == 0) return nil;
    for (NSDictionary *member in [self membersForEntry:entry]) {
        for (NSString *key in
                 LCNPSBLooseNameAliasKeys(member[@"app"][@"name"])) {
            NSDictionary *hit = byLoose[key];
            if ([hit isKindOfClass:[NSDictionary class]]) return hit;
        }
    }
    return nil;
}
- (LCNPAppModel *)boundInstalledForEntry:(NSDictionary *)entry
                                 context:(NSDictionary *)context {
    NSDictionary *binding = [self bindingForEntry:entry context:context];
    if (binding == nil) return nil;
    NSString *bundleID = LCNPSBString(binding[@"bundleId"]);
    if (bundleID.length == 0) return nil;
    NSString *folderName = LCNPSBString(binding[@"folderName"]);
    LCNPAppModel *best = nil;
    for (LCNPAppModel *copy in context[@"byBundle"][bundleID] ?: @[]) {
        if (folderName.length > 0 &&
            [copy.folderName isEqualToString:folderName]) {
            return copy;
        }
        if (best == nil ||
            LCNPVersionIsNewer(copy.versionString, best.versionString)) {
            best = copy;
        }
    }
    return best;
}
- (LCNPAppModel *)boundInstalledForEntry:(NSDictionary *)entry {
    return [self boundInstalledForEntry:entry
                                context:[self candidateContext]];
}
- (BOOL)isManuallyBoundEntry:(NSDictionary *)entry {
    return [self bindingForEntry:entry
                          context:[self candidateContext]] != nil;
}
- (void)bindEntry:(NSDictionary *)entry
      toInstalled:(LCNPAppModel *)installed {
    NSString *groupKey = entry[@"groupKey"];
    if (groupKey.length == 0 || installed.bundleId.length == 0) return;
    NSMutableDictionary *bindings =
        [[self manualBindingsSnapshot] mutableCopy];
    // 存别名键并集：占位 groupKey 带主版本，绑旧版组要能
    // 认到新版组（果多 1.3.2 组绑、2.0 组出更新）。
    NSMutableSet<NSString *> *looseKeys = [NSMutableSet set];
    for (NSDictionary *member in [self membersForEntry:entry]) {
        [looseKeys addObjectsFromArray:
            LCNPSBLooseNameAliasKeys(member[@"app"][@"name"])];
    }
    [looseKeys addObjectsFromArray:
        LCNPSBLooseNameAliasKeys(installed.displayName)];
    bindings[groupKey] = @{
        @"bundleId": installed.bundleId,
        @"folderName": installed.folderName ?: @"",
        @"name": installed.displayName ?: @"",
        @"looseKeys": [looseKeys allObjects],
        @"boundAt": @([NSDate date].timeIntervalSince1970),
    };
    _bindingsCache = [bindings copy];
    [self storeObject:bindings forKey:LCNPSBBindingsKey];
    // 绑定是判定输入：派生重算一轮，按钮/更新页/商店同轮换口径。
    [self scheduleDerivedRecomputePublishInfos:_catalog.count > 0
                                    completion:nil];
    LCNPSBPostChanged();
}
- (void)unbindEntry:(NSDictionary *)entry {
    NSString *groupKey = entry[@"groupKey"];
    if (groupKey.length == 0) return;
    NSMutableDictionary *bindings =
        [[self manualBindingsSnapshot] mutableCopy];
    [bindings removeObjectForKey:groupKey];
    // 跨组认到的绑定一并解除：别名键与本组相交的都删，
    // 免得解了这组、另一组还绑着。
    NSMutableSet<NSString *> *entryKeys = [NSMutableSet set];
    for (NSDictionary *member in [self membersForEntry:entry]) {
        [entryKeys addObjectsFromArray:
            LCNPSBLooseNameAliasKeys(member[@"app"][@"name"])];
    }
    for (NSString *key in [bindings.allKeys copy]) {
        for (NSString *loose in [self looseKeysForBinding:bindings[key]]) {
            if ([entryKeys containsObject:loose]) {
                [bindings removeObjectForKey:key];
                break;
            }
        }
    }
    _bindingsCache = [bindings copy];
    [self storeObject:bindings forKey:LCNPSBBindingsKey];
    [self scheduleDerivedRecomputePublishInfos:_catalog.count > 0
                                    completion:nil];
    LCNPSBPostChanged();
}
- (NSArray<LCNPAppModel *> *)installedCopiesUnsorted {
    // 派发/对账在主线程查已装拷贝：只遍历内存索引去重，
    // 不扫目录、不排序。
    NSMutableArray<LCNPAppModel *> *apps = [NSMutableArray array];
    NSMutableSet<NSString *> *seenFolders = [NSMutableSet set];
    for (NSArray<LCNPAppModel *> *copies in
             _installedByBundleID.allValues) {
        for (LCNPAppModel *copy in copies) {
            NSString *folder = copy.folderName ?: @"";
            if (folder.length > 0 &&
                [seenFolders containsObject:folder]) {
                continue;
            }
            if (folder.length > 0) [seenFolders addObject:folder];
            [apps addObject:copy];
        }
    }
    return apps;
}

- (NSArray<LCNPAppModel *> *)allInstalledApps {
    NSMutableArray<LCNPAppModel *> *apps =
        [[self installedCopiesUnsorted] mutableCopy];
    [apps sortUsingComparator:^NSComparisonResult(LCNPAppModel *a,
                                                  LCNPAppModel *b) {
        return [(a.displayName ?: @"")
            localizedStandardCompare:(b.displayName ?: @"")];
    }];
    return apps;
}

- (NSDictionary *)updateSummary {
    // 只读已发布汇总，绝不在主线程全目录重算。输入刚变、
    // 后台还没算完时返回上一轮结果（界面先显示旧的，算完
    // 发通知自动刷新），不为等新结果卡住切页/滚动。
    if (_updateSummaryCache != nil) return _updateSummaryCache;
    if (!_derivedRunning && !_derivedScheduled && !_derivedDirty) {
        [self scheduleDerivedRecomputePublishInfos:_catalog.count > 0
                                        completion:nil];
    }
    return @{@"updates": @[], @"upToDate": @[], @"ignored": @[]};
}
- (NSArray<NSDictionary *> *)visibleUpdates {
    // 只读后台派生算好的行缓存 O(1)：旧实现主线程扫全目录
    // 逐条查绑定+现算候选、再逐候选扫目录找成员组行，
    // badge/切页/通知反复调用，打开页面就卡（run #79）。
    // 缓存未就绪返回上一轮汇总行并触发派生，算完发通知刷新。
    if (_visibleUpdateRowsCache != nil) return _visibleUpdateRowsCache;
    return [self updateSummary][@"updates"] ?: @[];
}
- (NSArray<NSDictionary *> *)upToDateEntries { return [self updateSummary][@"upToDate"]; }
- (NSArray<NSDictionary *> *)ignoredEntries { return [self updateSummary][@"ignored"]; }

/// 最近更新行：与商店同一份 LCNPUpdateRecords、同一去重
/// （同一应用只留最新一条，身份=规范名；同名同版本重复
/// 记录读时已在 Common 合并）、同一过滤（同包名一份都
/// 不剩才隐藏）、同一排序（日期降序/同日版本降序/名称）。
/// 源页更新页与商店最近更新同步显示，不各记一份。认拷贝
/// 口径同商店：文件夹精确（包名/名称核对）> 同包名+名称/
/// 版本唯一，认不准 app 为空只显示「已更新」，不串别份
/// 图标/打开目标。
- (NSArray<NSDictionary *> *)recentUpdateRows {
    NSArray<NSDictionary *> *records = LCNPUpdateRecords() ?: @[];
    if (records.count == 0) return @[];
    NSMutableDictionary<NSString *, NSDictionary *> *bestByIdentity =
        [NSMutableDictionary dictionary];
    for (NSDictionary *record in records) {
        NSString *identityName = LCNPSBNormalizedName(record[@"name"]);
        NSString *identity = identityName.length > 0
            ? identityName
            : [NSString stringWithFormat:@"%@|%@",
                  LCNPSBString(record[@"bundleId"]) ?: @"",
                  LCNPSBString(record[@"folderName"]) ?: @""];
        NSDictionary *best = bestByIdentity[identity];
        if (best == nil) {
            bestByIdentity[identity] = record;
            continue;
        }
        NSDate *date = [record[@"date"] isKindOfClass:[NSDate class]]
            ? record[@"date"] : nil;
        NSDate *bestDate = [best[@"date"] isKindOfClass:[NSDate class]]
            ? best[@"date"] : nil;
        NSComparisonResult byDate = [date ?: [NSDate distantPast]
            compare:bestDate ?: [NSDate distantPast]];
        if (byDate == NSOrderedDescending ||
            (byDate == NSOrderedSame &&
             LCNPCompareVersions(LCNPSBString(record[@"toVersion"]),
                                 LCNPSBString(best[@"toVersion"])) ==
                 NSOrderedDescending)) {
            bestByIdentity[identity] = record;
        }
    }
    NSMutableSet<NSDictionary *> *chosen =
        [NSMutableSet setWithArray:bestByIdentity.allValues];
    NSArray<LCNPAppModel *> *copies = [self installedCopiesUnsorted];
    NSDictionary *infos = LCNPStoredSourceAppInfos() ?: @{};
    NSMutableArray<NSDictionary *> *rows = [NSMutableArray array];
    for (NSDictionary *record in records) {
        if (![chosen containsObject:record]) continue;
        [chosen removeObject:record];
        NSString *bundleID = LCNPSBString(record[@"bundleId"]) ?: @"";
        NSString *folder = LCNPSBString(record[@"folderName"]) ?: @"";
        NSString *name = LCNPSBString(record[@"name"]) ?: @"";
        NSString *toVersion = LCNPSBString(record[@"toVersion"]) ?: @"";
        LCNPAppModel *app = nil;
        BOOL anyCopy = NO;
        NSMutableArray<LCNPAppModel *> *sameBundle =
            [NSMutableArray array];
        for (LCNPAppModel *copy in copies) {
            if (copy.isPluginPseudoApp) continue;
            if ([copy.bundleId isEqualToString:bundleID] &&
                bundleID.length > 0) {
                anyCopy = YES;
                [sameBundle addObject:copy];
            }
            if (folder.length > 0 &&
                [copy.folderName isEqualToString:folder] &&
                (bundleID.length == 0 ||
                 [copy.bundleId isEqualToString:bundleID]) &&
                (name.length == 0 ||
                 [LCNPSBLooseNameKey(copy.displayName)
                     isEqualToString:LCNPSBLooseNameKey(name)])) {
                app = copy;
            }
        }
        if (app == nil && name.length > 0) {
            NSMutableArray<LCNPAppModel *> *nameMatches =
                [NSMutableArray array];
            NSMutableArray<LCNPAppModel *> *bothMatches =
                [NSMutableArray array];
            for (LCNPAppModel *copy in sameBundle) {
                if (![LCNPSBLooseNameKey(copy.displayName)
                        isEqualToString:LCNPSBLooseNameKey(name)]) {
                    continue;
                }
                [nameMatches addObject:copy];
                if (toVersion.length > 0 &&
                    LCNPCompareVersions(copy.versionString,
                                        toVersion) == NSOrderedSame) {
                    [bothMatches addObject:copy];
                }
            }
            if (bothMatches.count == 1) app = bothMatches.firstObject;
            else if (nameMatches.count == 1) app = nameMatches.firstObject;
        } else if (app == nil && name.length == 0 &&
                   sameBundle.count == 1) {
            app = sameBundle.firstObject;
        }
        if (app == nil && !anyCopy) continue;
        // 源图标只在身份核对通过时用（文件夹对上或同名），
        // 防同包名另一份的图标串行（同商店口径）。
        NSString *iconURL = @"";
        NSDictionary *info = infos[[NSString stringWithFormat:
            @"%@|%@", bundleID, folder]];
        if (info != nil &&
            ([LCNPSBString(info[@"folderName"])
                 isEqualToString:folder] ||
             [LCNPSBLooseNameKey(info[@"name"])
                 isEqualToString:LCNPSBLooseNameKey(name)])) {
            iconURL = LCNPSBString(info[@"iconURL"]) ?: @"";
        }
        NSString *sourceName = LCNPSBString(record[@"sourceName"]) ?: @"";
        if (sourceName.length == 0 && info != nil &&
            LCNPCompareVersions(LCNPSBString(info[@"version"]),
                                toVersion) == NSOrderedSame) {
            sourceName = LCNPSBString(info[@"sourceName"]) ?: @"";
        }
        NSMutableDictionary *row = [@{
            @"name": name.length > 0 ? name
                : (app.displayName ?: @"应用"),
            @"bundleId": bundleID,
            @"folderName": folder,
            @"toVersion": toVersion,
            @"fromVersion": LCNPSBString(record[@"fromVersion"]) ?: @"",
            @"sourceName": sourceName,
            @"iconURL": iconURL,
            @"description":
                LCNPSBString(record[@"description"]) ?: @"",
            @"date": [record[@"date"] isKindOfClass:[NSDate class]]
                ? record[@"date"] : [NSDate distantPast],
        } mutableCopy];
        if (app != nil) row[@"app"] = app;
        [rows addObject:[row copy]];
    }
    [rows sortUsingComparator:
        ^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        NSComparisonResult byDate = [b[@"date"] compare:a[@"date"]];
        if (byDate != NSOrderedSame) return byDate;
        NSComparisonResult byVersion = LCNPCompareVersions(
            b[@"toVersion"], a[@"toVersion"]);
        if (byVersion != NSOrderedSame) return byVersion;
        return [a[@"name"] localizedCompare:b[@"name"]];
    }];
    return [rows copy];
}
- (NSInteger)badgeUpdateCount {
    // 角标只数可下载更新，后台派生同轮算好，主线程只读数。
    if (_visibleUpdateRowsCache != nil) return _badgeUpdateCountCache;
    return 0;
}

- (BOOL)showFilteredEntries {
    return LCNPSBBool([self storedObjectForKey:LCNPSBShowFilteredKey], NO);
}
- (void)setShowFilteredEntries:(BOOL)show {
    [self storeObject:@(show) forKey:LCNPSBShowFilteredKey];
    [self rebuildCatalog];
}

#pragma mark 源增删改与刷新

- (NSString *)sourceNameForRecord:(NSDictionary *)record {
    return [self sourceNameForRecord:record
        payload:_payloads[record[@"id"]]
        metadata:_metadata[record[@"id"]]];
}

- (NSString *)sourceNameForRecord:(NSDictionary *)record
                          payload:(NSDictionary *)payload
                         metadata:(NSDictionary *)metadata {
    NSString *name = LCNPSBString(payload[@"name"]);
    if (name.length > 0) return name;
    name = LCNPSBString(metadata[@"name"]);
    if (name.length > 0) return name;
    if (LCNPSBBool(record[@"isLocalFile"], NO)) {
        return [record[@"urlString"] stringByReplacingOccurrencesOfString:@"local://"
                                                                withString:@""];
    }
    NSURL *url = [NSURL URLWithString:record[@"urlString"] ?: @""];
    return url.host ?: @"未命名源";
}

- (NSNumber *)appCountForRecord:(NSDictionary *)record {
    NSDictionary *payload = _payloads[record[@"id"]];
    if (payload != nil) return @([payload[@"apps"] count]);
    NSDictionary *meta = _metadata[record[@"id"]];
    return LCNPSBNumber(meta[@"appCount"]);
}

- (NSInteger)filteredCountForRecord:(NSDictionary *)record {
    NSNumber *cached = _recordCountsCache[record[@"id"]][@"filtered"];
    if (cached != nil) return cached.integerValue;
    return [_metadata[record[@"id"]][@"filteredCount"] integerValue];
}

- (NSInteger)lockedCountForRecord:(NSDictionary *)record {
    return [_recordCountsCache[record[@"id"]][@"locked"] integerValue];
}

- (NSInteger)downloadableCountForRecord:(NSDictionary *)record {
    return [_recordCountsCache[record[@"id"]][@"downloadable"] integerValue];
}

- (BOOL)isStoreRecord:(NSDictionary *)record {
    if (LCNPSBBool(record[@"isStore"], NO)) return YES;
    return LCNPSBBool(_payloads[record[@"id"]][@"isStore"], NO);
}

- (NSArray<NSString *> *)extractSourceLinks:(NSString *)text {
    NSMutableArray<NSString *> *links = [NSMutableArray array];
    NSRegularExpression *regex = [NSRegularExpression
        regularExpressionWithPattern:@"(?i)https?://[^\\s<>\"'，。；]+"
                             options:0 error:NULL];
    NSArray<NSTextCheckingResult *> *matches =
        [regex matchesInString:text ?: @"" options:0
                         range:NSMakeRange(0, [text length])];
    for (NSTextCheckingResult *match in matches) {
        NSString *link = [text substringWithRange:match.range];
        while (link.length > 0 &&
               [@")]}>,.;" containsString:[link substringFromIndex:link.length - 1]]) {
            link = [link substringToIndex:link.length - 1];
        }
        NSURL *url = [NSURL URLWithString:link];
        if (url.host.length > 0 && ![links containsObject:link]) [links addObject:link];
    }
    return links;
}

- (NSArray<NSDictionary *> *)addSourcesFromText:(NSString *)text {
    NSArray<NSString *> *links = [self extractSourceLinks:text];
    NSMutableArray *results = [NSMutableArray array];
    for (NSString *link in links) {
        // 手动重新添加默认源是明确意愿，清掉已删记录。
        [self clearRemovedDefaultSourceURL:link];
        if ([self recordWithNormalizedURL:link] != nil) {
            [results addObject:@{@"link": link, @"outcome": @"existing",
                                 @"label": @"已存在，跳过"}];
            continue;
        }
        NSMutableDictionary *record =
            [self newSourceRecordWithURLString:link isLocalFile:NO];
        // 激活过又删掉重加：恢复登记，首刷带 UDID 直接读已激活内容。
        BOOL restored = [self applySavedActivationToRecord:record];
        [self applyBlacklistCooldownToRecord:record];
        @synchronized (self) { [_records addObject:record]; }
        [results addObject:@{@"link": link, @"outcome": @"added",
                             @"label": restored ? @"已添加 · 已恢复激活" : @"已添加"}];
        [self refreshRecord:record force:YES completion:nil];
    }
    if (results.count > 0) {
        [self saveRecords];
        LCNPSBPostChanged();
    }
    return results;
}

- (NSDictionary *)importHostSources {
    NSArray<NSString *> *hostURLs = [self hostSourceURLs];
    NSInteger added = 0;
    NSInteger skipped = 0;
    for (NSString *url in hostURLs) {
        if ([self recordWithNormalizedURL:url] != nil) { skipped++; continue; }
        // 用户主动点导入：删过的默认源也按意愿加回并清已删记录。
        [self clearRemovedDefaultSourceURL:url];
        NSMutableDictionary *record =
            [self newSourceRecordWithURLString:url isLocalFile:NO];
        [self applySavedActivationToRecord:record];
        [self applyBlacklistCooldownToRecord:record];
        @synchronized (self) { [_records addObject:record]; }
        added++;
        [self refreshRecord:record force:YES completion:nil];
    }
    if (added > 0) [self saveRecords];
    LCNPSBPostChanged();
    return @{@"hostCount": @(hostURLs.count), @"added": @(added),
             @"skippedExisting": @(skipped)};
}

- (void)addLocalSourceData:(NSData *)data suggestedName:(NSString *)name {
    NSString *error = nil;
    NSDictionary *payload = [self parseSourceData:data
                                     fallbackName:[name stringByDeletingPathExtension]
                                            error:&error];
    if (payload == nil) {
        _globalError = error ?: @"本地源文件解析失败";
        LCNPSBPostChanged();
        return;
    }
    NSString *recordID = [NSUUID UUID].UUIDString;
    NSMutableDictionary *record = [self newSourceRecordWithURLString:
        [@"local://" stringByAppendingString:name ?: @"source.json"]
        isLocalFile:YES];
    record[@"id"] = recordID;
    record[@"lastFetchedAt"] = @([NSDate date].timeIntervalSince1970);
    record[@"isStore"] = payload[@"isStore"] ?: @NO;
    @synchronized (self) { [_records addObject:record]; }
    [data writeToURL:[self payloadCacheURLForRecord:record] atomically:YES];
    [self setPayload:payload forRecordID:recordID];
    [self saveMetadataForRecord:record payload:payload];
    [self saveRecords];
    [self rebuildCatalog];
}

// 刷新 generation：删源/改地址/新一轮刷新都递增，旧响应回来
// generation 对不上直接丢弃，不写回新记录。
- (NSInteger)bumpFetchGenerationForRecordID:(NSString *)recordID {
    @synchronized (self) {
        NSInteger generation = [_fetchGenerations[recordID] integerValue] + 1;
        _fetchGenerations[recordID] = @(generation);
        return generation;
    }
}
- (NSInteger)fetchGenerationForRecordID:(NSString *)recordID {
    @synchronized (self) {
        return [_fetchGenerations[recordID] integerValue];
    }
}
- (void)startQueuedRefreshes {
    while (_activeRefreshes < 10 && _refreshQueue.count > 0) {
        NSDictionary *next = _refreshQueue.firstObject;
        [_refreshQueue removeObjectAtIndex:0];
        NSString *nextID = next[@"id"];
        NSArray *pending = [_fetchCompletions[nextID] copy];
        [_fetchCompletions removeObjectForKey:nextID];
        NSMutableDictionary *target = [self recordWithID:nextID];
        if (target == nil) {
            for (void (^done)(void) in pending) done();
            continue;
        }
        // 一个 wrapper 回调全部排队回调，一个不丢。
        [self refreshRecord:target force:[next[@"force"] boolValue]
            bypassStoreThrottle:[next[@"bypassStoreThrottle"] boolValue]
                     completion:^{
            for (void (^done)(void) in pending) done();
        }];
    }
}
// 取消在飞刷新并回收名额（删源/改地址）：回调逐个通知完成，
// 刷新队列继续泵，不卡死。
- (void)cancelFetchForRecordID:(NSString *)recordID {
    [self bumpFetchGenerationForRecordID:recordID];
    [_fetchTasks[recordID] cancel];
    [_fetchTasks removeObjectForKey:recordID];
    BOOL wasRefreshing = [_refreshing containsObject:recordID];
    [_refreshing removeObject:recordID];
    if (wasRefreshing && _activeRefreshes > 0) _activeRefreshes--;
    [_refreshProgress removeObjectForKey:recordID];
    @synchronized (self) {
        [_fetchData removeObjectForKey:recordID];
        [_fetchOversized removeObject:recordID];
    }
    [_fetchCandidates removeObjectForKey:recordID];
    [_fetchForce removeObjectForKey:recordID];
    [_fetchUsedUDID removeObjectForKey:recordID];
    // 排队中的同一源也移除，回调一并通知。
    NSMutableArray *keptQueue = [NSMutableArray array];
    for (NSDictionary *queued in _refreshQueue) {
        if (![queued[@"id"] isEqualToString:recordID]) [keptQueue addObject:queued];
    }
    _refreshQueue = keptQueue;
    NSArray *completions = [_fetchCompletions[recordID] copy];
    [_fetchCompletions removeObjectForKey:recordID];
    for (void (^done)(void) in completions) done();
    [self startQueuedRefreshes];
}
- (void)setPayload:(NSDictionary *)payload forRecordID:(NSString *)recordID {
    @synchronized (self) {
        NSMutableDictionary *copy = [_payloads mutableCopy];
        if (payload != nil) copy[recordID] = payload;
        else [copy removeObjectForKey:recordID];
        _payloads = copy;
    }
}

- (void)deleteRecord:(NSDictionary *)record {
    // 只删源本身；已激活登记保留，重新添加自动恢复，不用再激活。
    // 默认源删掉后记入已删名单，启动/宿主同步不自动加回。
    NSMutableDictionary *target = [self recordWithID:record[@"id"]];
    if (target == nil) return;
    [self rememberRemovedDefaultSourceURL:target[@"urlString"]];
    [self cancelFetchForRecordID:target[@"id"]];
    @synchronized (self) {
        [_records removeObject:target];
        NSMutableDictionary *metaCopy = [_metadata mutableCopy];
        [metaCopy removeObjectForKey:target[@"id"]];
        _metadata = metaCopy;
    }
    [self setPayload:nil forRecordID:target[@"id"]];
    [self storeObject:[_metadata copy] forKey:LCNPSBMetadataKey];
    [[NSFileManager defaultManager] removeItemAtURL:
        [self payloadCacheURLForRecord:target] error:NULL];
    [self saveRecords];
    [self rebuildCatalog];
}

- (void)setRecord:(NSDictionary *)record enabled:(BOOL)enabled {
    NSMutableDictionary *target = [self recordWithID:record[@"id"]];
    if (target == nil) return;
    target[@"enabled"] = @(enabled);
    [self saveRecords];
    [self rebuildCatalog];
    if (enabled && _payloads[target[@"id"]] == nil) {
        [self refreshRecord:target force:NO completion:nil];
    }
}

- (void)applyRecordOrder:(NSArray<NSString *> *)recordIDs {
    NSMutableArray *ordered = [NSMutableArray array];
    for (NSString *recordID in recordIDs) {
        NSMutableDictionary *record = [self recordWithID:recordID];
        if (record != nil && ![ordered containsObject:record]) [ordered addObject:record];
    }
    for (NSMutableDictionary *record in _records) {
        if (![ordered containsObject:record]) [ordered addObject:record];
    }
    @synchronized (self) { _records = ordered; }
    [self saveRecords];
    // 顺序是用户手动拖的，立即刷盘：拖完马上杀 LC 重开也不能丢，
    // 不能等 defaults 自己慢慢落盘。saveRecords 已同步写宿主源列表，
    // standard 一并刷。只在拖动松手/编辑排序时走，不影响刷新性能。
    [[self defaults] synchronize];
    [[NSUserDefaults standardUserDefaults] synchronize];
    [self rebuildCatalog];
}


- (void)saveMetadataForRecord:(NSDictionary *)record payload:(NSDictionary *)payload {
    NSInteger filtered = 0;
    NSInteger locked = 0;
    for (NSDictionary *app in payload[@"apps"] ?: @[]) {
        if ([self junkReasonForApp:app] != nil) filtered++;
        if ([self downloadableVersionForApp:app] == nil) locked++;
    }
    NSMutableDictionary *meta = [@{
        @"name": payload[@"name"] ?: @"",
        @"appCount": @([payload[@"apps"] count]),
        @"filteredCount": @(filtered),
        @"lockedCount": @(locked),
        @"isStore": payload[@"isStore"] ?: @NO,
        @"updatedAt": @([NSDate date].timeIntervalSince1970),
    } mutableCopy];
    if (payload[@"iconURL"] != nil) meta[@"iconURL"] = payload[@"iconURL"];
    if (payload[@"headerImage"] != nil) meta[@"headerImage"] = payload[@"headerImage"];
    if (payload[@"tintColor"] != nil) meta[@"tintColor"] = payload[@"tintColor"];
    NSDictionary *snapshot = nil;
    @synchronized (self) {
        NSMutableDictionary *copy = [_metadata mutableCopy];
        copy[record[@"id"]] = meta;
        _metadata = copy;
        snapshot = [copy copy];
    }
    [self storeObject:snapshot forKey:LCNPSBMetadataKey];
}

- (NSString *)urlStringByStrippingSensitiveQuery:(NSString *)urlString {
    NSURLComponents *components =
        [NSURLComponents componentsWithString:urlString ?: @""];
    if (components == nil) return urlString;
    LCNPSBStripSensitiveQueryItems(components);
    return components.string ?: urlString;
}

- (NSArray<NSURL *> *)candidateURLsForURL:(NSURL *)url {
    NSMutableArray<NSURL *> *urls = [NSMutableArray arrayWithObject:url];
    NSString *host = url.host.lowercaseString ?: @"";
    if ([host isEqualToString:@"raw.githubusercontent.com"] ||
        [host isEqualToString:@"github.com"]) {
        for (NSString *mirror in @[@"https://gh-proxy.com/", @"https://ghfast.top/"]) {
            NSURL *mirrored = [NSURL URLWithString:
                [mirror stringByAppendingString:
                    [self urlStringByStrippingSensitiveQuery:url.absoluteString]]];
            if (mirrored != nil) [urls addObject:mirrored];
        }
        NSArray<NSString *> *parts = [url.pathComponents filteredArrayUsingPredicate:
            [NSPredicate predicateWithFormat:@"SELF != '/'"]];
        NSString *owner = nil, *repo = nil, *branch = nil;
        NSArray<NSString *> *path = nil;
        if ([host isEqualToString:@"raw.githubusercontent.com"] && parts.count >= 4) {
            owner = parts[0]; repo = parts[1]; branch = parts[2];
            path = [parts subarrayWithRange:NSMakeRange(3, parts.count - 3)];
        } else if ([host isEqualToString:@"github.com"] && parts.count >= 5 &&
                   [parts[2] isEqualToString:@"raw"]) {
            owner = parts[0]; repo = parts[1]; branch = parts[3];
            path = [parts subarrayWithRange:NSMakeRange(4, parts.count - 4)];
        }
        if (owner.length > 0) {
            NSString *string = [NSString stringWithFormat:
                @"https://cdn.jsdelivr.net/gh/%@/%@@%@/%@",
                owner, repo, branch, [path componentsJoinedByString:@"/"]];
            NSString *safeQuery = [[NSURLComponents componentsWithString:
                [self urlStringByStrippingSensitiveQuery:url.absoluteString]] query];
            if (safeQuery.length > 0) {
                string = [string stringByAppendingFormat:@"?%@", safeQuery];
            }
            NSURL *jsDelivr = [NSURL URLWithString:string];
            if (jsDelivr != nil) [urls addObject:jsDelivr];
        }
        NSURL *mirrored = [NSURL URLWithString:
            [@"https://mirror.ghproxy.com/" stringByAppendingString:
                [self urlStringByStrippingSensitiveQuery:url.absoluteString]]];
        if (mirrored != nil) [urls addObject:mirrored];
    }
    return urls;
}


#pragma mark 拉黑冷却与少拉取

- (NSMutableDictionary *)savedBlacklistCooldowns {
    id stored = [self storedObjectForKey:LCNPSBBlacklistCooldownsKey];
    return [stored isKindOfClass:[NSDictionary class]]
        ? [stored mutableCopy] : [NSMutableDictionary dictionary];
}

/// 把持久化冷却登记套到记录上（删源重加/改回旧地址都绕不过）。
- (void)applyBlacklistCooldownToRecord:(NSMutableDictionary *)record {
    NSString *key = [self activationKeyForURLString:record[@"urlString"]];
    NSDictionary *saved = key.length > 0
        ? [self savedBlacklistCooldowns][key] : nil;
    NSTimeInterval until = [saved[@"until"] doubleValue];
    if (until > [NSDate date].timeIntervalSince1970) {
        record[@"blacklistCooldownUntil"] = @(until);
    } else {
        [record removeObjectForKey:@"blacklistCooldownUntil"];
    }
}

- (NSTimeInterval)blacklistCooldownRemainingForRecord:(NSDictionary *)record {
    NSTimeInterval until = [record[@"blacklistCooldownUntil"] doubleValue];
    NSTimeInterval remaining = until - [NSDate date].timeIntervalSince1970;
    return remaining > 0 ? remaining : 0;
}

- (NSString *)blacklistCooldownTextForRecord:(NSDictionary *)record {
    NSTimeInterval remaining =
        [self blacklistCooldownRemainingForRecord:record];
    if (remaining <= 0) return nil;
    NSDate *until = [NSDate dateWithTimeIntervalSince1970:
        [record[@"blacklistCooldownUntil"] doubleValue]];
    NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
    formatter.locale = [NSLocale localeWithLocaleIdentifier:@"zh_CN"];
    formatter.dateFormat = @"MM-dd HH:mm";
    return [NSString stringWithFormat:
        @"已被源主拉黑 · 冷却中至 %@，期间不拉取、只用缓存",
        [formatter stringFromDate:until]];
}

- (void)markBlacklistCooldownForRecord:(NSMutableDictionary *)record
                               message:(NSString *)message {
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    NSTimeInterval until = now + LCNPSBBlacklistCooldownDuration;
    // 已在冷却中不顺延：启动读缓存反复看到同一提示，
    // 不能把 6 小时越推越远。
    NSTimeInterval existing = [record[@"blacklistCooldownUntil"] doubleValue];
    if (existing > now) until = existing;
    record[@"blacklistCooldownUntil"] = @(until);
    NSString *clean = LCNPSBTrim(message ?: @"");
    clean = LCNPSBTruncateGraphemes(clean, 240);
    record[@"lastError"] = [self blacklistCooldownTextForRecord:record];
    record[@"lastErrorDetail"] = clean.length > 0 ? clean
        : @"源返回拉黑提示，已自动停拉冷却。";
    NSString *key = [self activationKeyForURLString:record[@"urlString"]];
    if (key.length > 0) {
        NSMutableDictionary *cooldowns = [self savedBlacklistCooldowns];
        cooldowns[key] = @{@"until": @(until),
                           @"message": clean ?: @""};
        [self storeObject:cooldowns forKey:LCNPSBBlacklistCooldownsKey];
    }
    [self saveRecords];
    LCNPSBPostChanged();
}

/// 用户在源详情手动解除：只解除、不自动拉源，下一次下拉才真拉，
/// 免得点解除的瞬间又撞上拉黑判定。
- (void)clearBlacklistCooldownForRecord:(NSDictionary *)record {
    NSMutableDictionary *target = [self recordWithID:record[@"id"]];
    if (target == nil) return;
    [target removeObjectForKey:@"blacklistCooldownUntil"];
    [target removeObjectForKey:@"lastError"];
    [target removeObjectForKey:@"lastErrorDetail"];
    target[@"lastFetchAttemptAt"] = @0;
    NSString *key = [self activationKeyForURLString:target[@"urlString"]];
    if (key.length > 0) {
        NSMutableDictionary *cooldowns = [self savedBlacklistCooldowns];
        [cooldowns removeObjectForKey:key];
        [self storeObject:cooldowns forKey:LCNPSBBlacklistCooldownsKey];
    }
    [self saveRecords];
    LCNPSBPostChanged();
}

/// 强拉黑文案判定：源级字段命中拉黑/黑名单/blacklist 即算；
/// 应用级要带设备/源主语境且无可下载版本，防「黑名单管理」
/// 这类正常应用名误触发整源冷却。
- (NSString *)blacklistMessageInText:(NSString *)text {
    NSString *clean = LCNPSBTrim(text ?: @"");
    if (clean.length == 0) return nil;
    NSString *lower = clean.lowercaseString;
    BOOL token = [clean containsString:@"拉黑"] ||
        [clean containsString:@"黑名单"] ||
        [lower containsString:@"blacklist"] ||
        [lower containsString:@"blacklisted"];
    return token ? clean : nil;
}

- (NSString *)blacklistMessageInPayload:(NSDictionary *)payload {
    if (![payload isKindOfClass:[NSDictionary class]]) return nil;
    for (NSString *field in @[@"name", @"message"]) {
        NSString *hit = [self blacklistMessageInText:
            LCNPSBString(payload[field])];
        if (hit.length > 0) return hit;
    }
    // 源简介里提「黑名单功能」不算拉黑，要带设备/源主语境。
    for (NSString *field in @[@"subtitle", @"description"]) {
        NSString *text = LCNPSBString(payload[field]) ?: @"";
        NSString *hit = [self blacklistMessageInText:text];
        if (hit.length == 0) continue;
        NSString *lower = text.lowercaseString;
        if ([text containsString:@"本设备"] ||
            [text containsString:@"源主"] ||
            [text containsString:@"已被"] ||
            [text containsString:@"无法继续"] ||
            [lower containsString:@"blacklisted"] ||
            [lower containsString:@"your device"]) return hit;
    }
    for (NSDictionary *app in payload[@"apps"] ?: @[]) {
        if ([self downloadableVersionForApp:app] != nil) continue;
        NSString *name = LCNPSBString(app[@"name"]) ?: @"";
        NSString *detail = [NSString stringWithFormat:@"%@ %@ %@",
            name, LCNPSBString(app[@"subtitle"]) ?: @"",
            LCNPSBString(app[@"localizedDescription"]) ?: @""];
        NSString *hit = [self blacklistMessageInText:detail];
        if (hit.length == 0) continue;
        NSString *lower = detail.lowercaseString;
        BOOL context = [detail containsString:@"本设备"] ||
            [detail containsString:@"源主"] ||
            [detail containsString:@"站主"] ||
            [detail containsString:@"已被"] ||
            [detail containsString:@"无法继续"] ||
            [lower containsString:@"blacklisted"] ||
            [lower containsString:@"your device"];
        if (context) return LCNPSBTrim(detail);
    }
    return nil;
}

/// 商店/解锁源判定（节流口径）：已知商店源、带解锁码或已填 UDID。
- (BOOL)isStoreLikeRecord:(NSDictionary *)record {
    return [self isStoreRecord:record] ||
        LCNPSBString(record[@"unlockCode"]).length > 0 ||
        [self effectiveUDIDForRecord:record].length > 0;
}

- (NSURL *)fetchURLForRecord:(NSDictionary *)record {
    NSURL *url = [NSURL URLWithString:record[@"urlString"] ?: @""];
    if (url == nil) return nil;
    NSURLComponents *components = [NSURLComponents componentsWithURL:url
                                             resolvingAgainstBaseURL:NO];
    if (components == nil) return url;
    NSString *urlUDID = nil;
    NSMutableArray<NSURLQueryItem *> *items = [NSMutableArray array];
    for (NSURLQueryItem *item in components.queryItems ?: @[]) {
        NSString *name = item.name.lowercaseString;
        if ([name isEqualToString:@"udid"]) {
            if (urlUDID.length == 0) urlUDID = LCNPSBTrim(item.value ?: @"");
            continue;
        }
        // 解锁码永不进刷新 URL；未解锁/未绑定源连链接里自带的
        // UDID 也剥掉，不拿设备标识去试探每个源（防拉黑叠加）。
        if ([name isEqualToString:@"code"]) continue;
        [items addObject:item];
    }
    // 有历史解锁/绑定记录就带 UDID 认回已解锁：本机存有
    // 解锁码/UDID、有已激活登记、或已知商店源，任一即可。
    // 链接自带 UDID 本身不构成 entitled（别人分享的带 UDID
    // 链接不拿那个 UDID 每轮试探/认回），只在已有 entitled
    // 依据、本机又没存 UDID 时作兜底值。旧口径只认已绑
    // 解锁码，官网/旧版解锁没存码的源（如 91Sign 已解锁）
    // 刷新被剥 UDID，整源回锁定列表，误伤。只有从没解锁
    // 过的新源（无码无存 UDID 无登记非商店）不带，不拿
    // 设备标识试探。http 明文同样不带。
    NSString *udid = [self effectiveUDIDForRecord:record];
    NSString *activationKey = [self activationKeyForURLString:record[@"urlString"]];
    NSDictionary *activation = activationKey.length > 0
        ? [self savedActivations][activationKey] : nil;
    BOOL hasActivation = activation != nil;
    if (udid.length == 0) udid = LCNPSBString(activation[@"udid"]);
    // 已知商店源（payload 带 unlockURL/isStore）但本插件没存
    // UDID/码/登记：多半在官网或别的插件解锁过。用记住的/
    // 自动获取的本机 UDID 认回，只发给已知商店源，不试探
    // 普通源。旧口径此处 entitled 为假，91Sign 永远不带
    // UDID、永远锁定列表。
    BOOL knownStore = [self isStoreRecord:record];
    if (udid.length == 0 && knownStore) {
        udid = [self prefillUDIDForRecord:record autoDetected:NULL];
    }
    // entitled 只认本机依据，不认链接自带 UDID（见上）。
    BOOL entitledBasis =
        LCNPSBString(record[@"unlockCode"]).length > 0 ||
        [self effectiveUDIDForRecord:record].length > 0 ||
        hasActivation || knownStore;
    if (udid.length == 0 && entitledBasis) udid = urlUDID;
    BOOL entitled = ![url.scheme.lowercaseString isEqualToString:@"http"] &&
        entitledBasis;
    components.queryItems = items.count > 0 ? items : nil;
    NSURL *fetchURL = components.URL ?: url;
    if (entitled && udid.length > 0) {
        // 源地址自带 {udid} 占位（路径或 query）：替换占位，
        // 不再另拼 ?udid=，与解锁页模板口径一致；无占位才
        // 按三合一口径拼 ?udid= query。
        NSString *absolute = fetchURL.absoluteString ?: @"";
        NSRegularExpression *udidRE = [NSRegularExpression
            regularExpressionWithPattern:@"(?i)(?:\\{udid\\}|%7budid%7d)"
                                 options:0 error:NULL];
        if ([udidRE firstMatchInString:absolute options:0
                range:NSMakeRange(0, absolute.length)] != nil) {
            NSString *encoded = [udid
                stringByAddingPercentEncodingWithAllowedCharacters:
                    [NSCharacterSet characterSetWithCharactersInString:
                        @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"]]
                ?: udid;
            absolute = [udidRE stringByReplacingMatchesInString:absolute
                options:0 range:NSMakeRange(0, absolute.length)
                withTemplate:encoded];
            fetchURL = [NSURL URLWithString:absolute] ?: fetchURL;
        } else {
            NSURLComponents *withUDID = [NSURLComponents
                componentsWithURL:fetchURL resolvingAgainstBaseURL:NO];
            NSMutableArray<NSURLQueryItem *> *merged =
                [(withUDID.queryItems ?: @[]) mutableCopy];
            [merged addObject:[NSURLQueryItem queryItemWithName:@"udid"
                                                          value:udid]];
            withUDID.queryItems = merged;
            fetchURL = withUDID.URL ?: fetchURL;
        }
        // 91Sign 类后端认回可能还要解锁码：已存码（记录或
        // 激活登记）随 UDID 一起带，只发已知商店源 https，
        // 普通源/明文永不带码。链接自带的 code 上面已剥，
        // 这里只带本机存过的。
        NSString *storedCode = LCNPSBString(record[@"unlockCode"]);
        if (storedCode.length == 0) {
            storedCode = LCNPSBString(activation[@"code"]);
        }
        if (knownStore && storedCode.length > 0 &&
            [fetchURL.scheme.lowercaseString isEqualToString:@"https"] &&
            ![fetchURL.query ?: @"" containsString:@"code="]) {
            NSURLComponents *withCode = [NSURLComponents
                componentsWithURL:fetchURL resolvingAgainstBaseURL:NO];
            NSMutableArray<NSURLQueryItem *> *merged =
                [(withCode.queryItems ?: @[]) mutableCopy];
            [merged addObject:[NSURLQueryItem queryItemWithName:@"code"
                                                          value:storedCode]];
            withCode.queryItems = merged;
            fetchURL = withCode.URL ?: fetchURL;
        }
    }
    return fetchURL;
}

- (void)autoRefreshIfNeeded {
    [self loadIfNeeded];
    if (_lastAutoRefresh != nil &&
        [[NSDate date] timeIntervalSinceDate:_lastAutoRefresh] < 5 * 60) return;
    _lastAutoRefresh = [NSDate date];
    // 先读本地缓存秒开，后台延迟刷新，不与首帧抢主线程/网络。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [self refreshAllForce:NO completion:nil];
    });
}

- (void)refreshAllForce:(BOOL)force completion:(void (^)(void))completion {
    [self refreshAllForce:force withResult:^(BOOL success, NSString *error) {
        if (completion != nil) completion();
    }];
}

- (void)refreshAllForce:(BOOL)force
             withResult:(void (^)(BOOL, NSString *))completion {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self refreshAllForce:force withResult:completion];
        });
        return;
    }
    // 同轮合并：更新页与商店页同时下拉/进页只跑一轮，后来者
    // 挂等同一轮首批结果，不重复拉源、不重复重扫已安装。
    // 正在跑的是非强制轮而新请求要强制时不合并（强制要绕
    // 节流真拉），新轮与旧轮在 refreshRecord 层去重在飞请求。
    if (force && _bulkRefreshInFlight) {
        if (completion != nil) {
            [_bulkRefreshWaiters addObject:[completion copy]];
        }
        return;
    }
    // 只合并强制轮（下拉刷新）：自动轮不占标记，自动刷新
    // 进行中下拉仍能开强制轮，在飞请求在 refreshRecord 去重。
    NSUInteger bulkGeneration = 0;
    // 首个 completion 与 2.8 秒截止共用同一已回调标志：
    // 缓存加载慢于截止时截止先交部分结果，随后 load 块
    // 只做后台刷新/重建，不再二次回调同一 completion。
    __block BOOL bulkCallbackDelivered = NO;
    if (force) {
        _bulkRefreshInFlight = YES;
        _bulkRefreshForce = YES;
        bulkGeneration = ++_bulkRefreshGeneration;
        // 转圈截止从下拉那一刻算（最长约 2.8 秒）：旧实现
        // 2.5 秒计时在缓存加载完才开始，且首批回调还要等
        // 目录重建+派生计算整轮算完才交，慢源/大目录时
        // 商店转圈实际挂十几秒。截止到点直接交首批结果，
        // 重建/派生在后台继续，算完发通知自动补齐列表。
        __weak typeof(self) deadlineWeak = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(2.8 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            __strong typeof(deadlineWeak) strong = deadlineWeak;
            if (strong == nil || !strong->_bulkRefreshInFlight ||
                strong->_bulkRefreshGeneration != bulkGeneration) return;
            if (bulkCallbackDelivered) return;
            if (strong->_bulkRefreshEarlyFinish != nil) {
                strong->_bulkRefreshEarlyFinish();
            } else {
                // 缓存加载还没回来就到截止：直接交部分结果收
                // 转圈，后台轮次继续跑、回来发通知补齐。先置
                // 共用标志，load 块回来不再重复回调。
                bulkCallbackDelivered = YES;
                NSArray *waiters = [strong->_bulkRefreshWaiters copy];
                [strong->_bulkRefreshWaiters removeAllObjects];
                strong->_bulkRefreshInFlight = NO;
                strong->_bulkRefreshForce = NO;
                if (completion != nil) {
                    completion(YES, @"部分源后台刷新中");
                }
                for (void (^waiter)(BOOL, NSString *) in waiters) {
                    waiter(YES, @"部分源后台刷新中");
                }
            }
        });
    }
    // 真刷新：等缓存加载完再拉源（免得 304 回来目录还是空的），
    // 已安装扫描与拉源并行。首批结果（半数源回来或 2.5 秒）
    // 就先重建发布并回调收起转圈，慢源后台继续拉、回来增量
    // 重建自动补齐列表，不再等全部源或旧 7 秒截止。
    __weak typeof(self) weakSelf = self;
    [self loadIfNeededWithCompletion:^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf == nil) {
            if (!bulkCallbackDelivered) {
                bulkCallbackDelivered = YES;
                if (completion != nil) completion(NO, @"源管理未就绪");
            }
            return;
        }
        BOOL isForceRound = force;
        NSMutableArray<NSDictionary *> *records = [NSMutableArray array];
        for (NSDictionary *record in [strongSelf->_records copy]) {
            if (LCNPSBBool(record[@"enabled"], YES)) [records addObject:record];
        }
        // 小源优先、大源随后，更新更快出现（照 SourceBox 刷新顺序）。
        [records sortUsingComparator:
            ^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
                long long sa = [a[@"lastBytes"] longLongValue];
                long long sb = [b[@"lastBytes"] longLongValue];
                if (sa == 0) sa = LLONG_MAX;
                if (sb == 0) sb = LLONG_MAX;
                if (sa != sb) return sa < sb ? NSOrderedAscending : NSOrderedDescending;
                return NSOrderedSame;
            }];
        __block NSInteger pending = 2;
        __block BOOL completed = NO;
        __block NSInteger sourcesDone = 0;
        NSInteger sourcesTotal = records.count;
        strongSelf->_bulkRefreshDepth++;
        // 下拉刷新截止：最慢的源（大商店源/死镜像）不许把商店转圈
        // 拖到十几秒。7 秒还没全完就先用已到的数据重建目录回调，
        // 慢源转后台继续拉，拉完各自触发重建、页面自动更新；
        // 状态文案明说部分源后台刷新中，不拿旧结果装已是最新。
        void (^finishWithPartial)(BOOL) = ^(BOOL partial) {
            if (completed) return;
            completed = YES;
            if (strongSelf->_bulkRefreshDepth > 0) strongSelf->_bulkRefreshDepth--;
            NSInteger total = 0, failed = 0;
            NSString *firstError = nil;
            for (NSDictionary *record in records) {
                if (LCNPSBBool(record[@"isLocalFile"], NO)) continue;
                if ([strongSelf blacklistCooldownRemainingForRecord:record] > 0) {
                    continue;
                }
                total++;
                NSString *error = LCNPSBString(record[@"lastError"]);
                if (error.length > 0) {
                    failed++;
                    if (firstError == nil) firstError = error;
                }
            }
            BOOL success = YES;
            NSString *message = nil;
            if (partial) {
                message = @"部分源后台刷新中";
            } else if (total > 0 && failed == total) {
                success = NO;
                message = firstError ?: @"刷新失败，检查网络后重试";
            } else if (failed > 0) {
                message = [NSString stringWithFormat:
                    @"%ld 个源刷新失败", (long)failed];
            }
            // 与截止分支共用已回调标志；整批状态只在本轮仍是
            // 当前 generation 时清，截止后新开的强制轮的
            // waiters/inFlight/EarlyFinish 不被旧轮误清。
            BOOL alreadyDelivered = bulkCallbackDelivered;
            bulkCallbackDelivered = YES;
            NSArray *waiters = @[];
            if (isForceRound &&
                strongSelf->_bulkRefreshGeneration == bulkGeneration) {
                if (!alreadyDelivered) {
                    waiters = [strongSelf->_bulkRefreshWaiters copy];
                }
                [strongSelf->_bulkRefreshWaiters removeAllObjects];
                strongSelf->_bulkRefreshInFlight = NO;
                strongSelf->_bulkRefreshForce = NO;
                strongSelf->_bulkRefreshEarlyFinish = nil;
            }
            // 先回调收转圈，再后台重建发布：旧实现回调排在
            // rebuildCatalog+派生计算之后，首批到了转圈还挂着。
            // 截止已交过部分结果时这里不再回调，只重建发布。
            if (!alreadyDelivered) {
                if (completion != nil) completion(success, message);
                for (void (^waiter)(BOOL, NSString *) in waiters) {
                    waiter(success, message);
                }
            }
            [strongSelf rebuildCatalog];
        };
        if (isForceRound &&
            strongSelf->_bulkRefreshGeneration == bulkGeneration &&
            strongSelf->_bulkRefreshInFlight) {
            // 截止已过（inFlight 已清）或新轮已开时不挂，
            // 免得覆盖新轮的 EarlyFinish。
            strongSelf->_bulkRefreshEarlyFinish = ^{
                finishWithPartial(YES);
            };
        }
        void (^finishOne)(void) = ^{
            if (--pending > 0) return;
            if (completed) {
                // 截止后慢源才全完：再重建一次把迟到数据发布出去。
                [strongSelf rebuildCatalog];
                return;
            }
            finishWithPartial(NO);
        };
        // 首批截止由下拉时刻的 2.8 秒定时器兜底（见上），
        // 半数源先回来则在下面提前交首批。
        [strongSelf refreshInstalledWithCompletion:finishOne];
        if (records.count == 0) {
            finishOne();
            return;
        }
        __block NSInteger remaining = records.count;
        for (NSDictionary *record in records) {
            [strongSelf refreshRecord:record force:force completion:^{
                sourcesDone++;
                if (--remaining <= 0) {
                    finishOne();
                } else if (force && !completed &&
                           sourcesTotal > 1 &&
                           sourcesDone * 2 >= sourcesTotal) {
                    // 半数源已回来：首批先发布，不等慢尾巴。
                    finishWithPartial(YES);
                }
            }];
        }
    }];
}
/// 整批刷新期间增量重建：先到的源先上列表（更新/商店页
/// 收到通知自动刷新），节流约 1 秒一轮防每源全量重建。
/// 重建与派生计算都在后台队列，主线程只赋值发通知。
- (void)scheduleIncrementalCatalogRebuild {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self scheduleIncrementalCatalogRebuild];
        });
        return;
    }
    if (_incrementalRebuildScheduled) return;
    _incrementalRebuildScheduled = YES;
    NSTimeInterval elapsed =
        [NSDate date].timeIntervalSince1970 - _lastIncrementalRebuildAt;
    NSTimeInterval delay = MAX(0.15, 1.0 - elapsed);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(delay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        self->_incrementalRebuildScheduled = NO;
        self->_lastIncrementalRebuildAt =
            [NSDate date].timeIntervalSince1970;
        [self rebuildCatalog];
    });
}

- (void)refreshRecord:(NSDictionary *)record
                force:(BOOL)force
           completion:(void (^)(void))completion {
    [self refreshRecord:record force:force bypassStoreThrottle:NO
             completion:completion];
}

- (void)refreshRecord:(NSDictionary *)record
                force:(BOOL)force
    bypassStoreThrottle:(BOOL)bypassStoreThrottle
           completion:(void (^)(void))completion {
    NSMutableDictionary *target = [self recordWithID:record[@"id"]];
    if (target == nil) {
        if (completion != nil) completion();
        return;
    }
    NSString *recordID = target[@"id"];
    if (LCNPSBBool(target[@"isLocalFile"], NO)) {
        if (completion != nil) completion();
        return;
    }
    // 拉黑冷却：自动/下拉/重试/添加首刷一律跳过，只用缓存。
    if ([self blacklistCooldownRemainingForRecord:target] > 0) {
        target[@"lastError"] =
            [self blacklistCooldownTextForRecord:target];
        if (completion != nil) completion();
        return;
    }
    if (force) {
        // 强制刷新真拉网络、绕过 5 分钟节流与本地 URL 缓存；带 ETag
        // 条件请求，没变 304 秒回（内容真变服务器才给新数据，不是读
        // 旧缓存装样子）。商店源也带：请求 URL 已带 UDID，校验头与
        // 该 UDID 的响应对应；此前每轮下拉把商店源校验头删掉全量拉
        // 几 MB JSON 再解析，是商店刷新转圈十几秒的主因。激活状态
        // 真变时服务器应给新 ETag/新内容，解锁流程本身也会清校验头。
        _fetchForce[recordID] = @YES;
    }
    if ([_refreshing containsObject:recordID]) {
        if (completion != nil) {
            NSMutableArray *completions = _fetchCompletions[recordID];
            if (completions == nil) {
                completions = [NSMutableArray array];
                _fetchCompletions[recordID] = completions;
            }
            [completions addObject:[completion copy]];
        }
        return;
    }
    // 商店/解锁源最小拉取间隔：60 秒内重复下拉用缓存不真拉，
    // 防两插件交替刷新把带 UDID 请求叠到被源判异常。解锁成功
    // 后读已解锁内容、304 无缓存补拉走 bypass，不受此限。
    if (force && !bypassStoreThrottle &&
        [self isStoreLikeRecord:target]) {
        NSTimeInterval lastAttempt = MAX(
            [target[@"lastFetchAttemptAt"] doubleValue],
            [target[@"lastFetchedAt"] doubleValue]);
        if (lastAttempt > 0 &&
            [NSDate date].timeIntervalSince1970 - lastAttempt <
                LCNPSBStoreForceRefreshInterval) {
            // 被节流挡下的强制标记不清会污染下一轮自动刷新。
            [_fetchForce removeObjectForKey:recordID];
            if (completion != nil) completion();
            return;
        }
    }
    NSTimeInterval lastFetched = [target[@"lastFetchedAt"] doubleValue];
    if (!force && lastFetched > 0 &&
        [[NSDate date] timeIntervalSince1970] - lastFetched < 5 * 60 &&
        _payloads[recordID] != nil) {
        [_fetchForce removeObjectForKey:recordID];
        if (completion != nil) completion();
        return;
    }
    NSURL *fetchURL = [self fetchURLForRecord:target];
    if (fetchURL == nil || fetchURL.host.length == 0) {
        [_fetchForce removeObjectForKey:recordID];
        target[@"lastError"] = @"源地址无效";
        target[@"lastErrorDetail"] = target[@"urlString"] ?: @"";
        [self saveRecords];
        LCNPSBPostChanged();
        if (completion != nil) completion();
        return;
    }
    if (_activeRefreshes >= 10) {
        // 同源已排队只挂 completion 并升级 force 口径，
        // 不重复排第二轮纯重复拉取。
        BOOL alreadyQueued = NO;
        for (NSUInteger i = 0; i < _refreshQueue.count; i++) {
            NSDictionary *queued = _refreshQueue[i];
            if ([queued[@"id"] isEqualToString:recordID]) {
                _refreshQueue[i] = @{
                    @"id": recordID,
                    @"force": @([queued[@"force"] boolValue] || force),
                    @"bypassStoreThrottle":
                        @([queued[@"bypassStoreThrottle"] boolValue] ||
                          bypassStoreThrottle)};
                alreadyQueued = YES;
                break;
            }
        }
        if (!alreadyQueued) {
            [_refreshQueue addObject:@{@"id": recordID, @"force": @(force),
                @"bypassStoreThrottle": @(bypassStoreThrottle)}];
        }
        if (completion != nil) {
            NSMutableArray *c = _fetchCompletions[recordID] ?: [NSMutableArray array];
            [c addObject:[completion copy]]; _fetchCompletions[recordID] = c;
        }
        return;
    }
    _activeRefreshes++;
    if ([self isStoreLikeRecord:target]) {
        target[@"lastFetchAttemptAt"] =
            @([NSDate date].timeIntervalSince1970);
        [self saveRecords];
    }
    [self bumpFetchGenerationForRecordID:recordID];
    target[@"prevFetchUsedUDID"] = target[@"lastFetchUsedUDID"] ?: @NO;
    _fetchUsedUDID[recordID] = @([fetchURL.query ?: @""
        containsString:@"udid="]);
    target[@"lastFetchUsedUDID"] = _fetchUsedUDID[recordID];
    [_refreshing addObject:recordID];
    _refreshProgress[recordID] = @0;
    @synchronized (self) {
        _fetchData[recordID] = [NSMutableData data];
        [_fetchOversized removeObject:recordID];
    }
    NSMutableArray<NSString *> *candidates = [NSMutableArray array];
    for (NSURL *url in [self candidateURLsForURL:fetchURL]) {
        [candidates addObject:url.absoluteString];
    }
    // 上次哪个地址拉成功这次先试哪个：直连被墙的 GitHub 源不用
    // 每轮先在直连上耗完超时才换镜像。
    NSString *preferredHost = LCNPSBString(target[@"preferredFetchHost"]);
    if (preferredHost.length > 0 && candidates.count > 1) {
        for (NSUInteger i = 1; i < candidates.count; i++) {
            if ([[NSURL URLWithString:candidates[i]].host
                    isEqualToString:preferredHost]) {
                NSString *hit = candidates[i];
                [candidates removeObjectAtIndex:i];
                [candidates insertObject:hit atIndex:0];
                break;
            }
        }
    }
    _fetchCandidates[recordID] = candidates;
    if (completion != nil) {
        _fetchCompletions[recordID] = [@[[completion copy]] mutableCopy];
    }
    LCNPSBPostChanged();
    [self startFetchForRecord:target];
}

- (void)startFetchForRecord:(NSMutableDictionary *)record {
    NSString *recordID = record[@"id"];
    NSMutableArray<NSString *> *candidates = _fetchCandidates[recordID];
    if (candidates.count == 0) {
        [self finishFetchForRecord:record data:nil status:0
                      errorMessage:@"刷新失败"
                        generation:[self fetchGenerationForRecordID:recordID]
                              etag:nil lastModified:nil];
        return;
    }
    NSString *urlString = candidates.firstObject;
    [candidates removeObjectAtIndex:0];
    @synchronized (self) {
        _fetchData[recordID] = [NSMutableData data];
        [_fetchOversized removeObject:recordID];
    }
    NSMutableURLRequest *request =
        [NSMutableURLRequest requestWithURL:[NSURL URLWithString:urlString]];
    // 还有备选地址时单次尝试只给 4 秒，死地址快速换下一个；
    // 最后一个地址才给足时间拉大源。
    BOOL hasFallback = candidates.count > 0;
    request.timeoutInterval = hasFallback ? 4.0
        : ([record[@"lastBytes"] longLongValue] > 5 * 1024 * 1024 ? 25.0 : 12.0);
    if ([_fetchForce[recordID] boolValue]) {
        request.cachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    }
    [request setValue:@"application/json, text/plain, */*" forHTTPHeaderField:@"Accept"];
    // 91Sign/esign 类商店后端按 UA 分发：三合一加密源拉取/
    // 兑换用 esign/LCSign/CFNetwork，本插件自有 UA 拉回的
    // 一直是锁定列表（UDID/code 都带了仍不认回，run #77）。
    // 商店/带 UDID 的请求换 esign UA，普通源保持自有 UA。
    BOOL storeFetch = [self isStoreLikeRecord:record] ||
        [urlString containsString:@"udid="];
    [request setValue:storeFetch ? @"esign/LCSign/CFNetwork"
                                 : @"LC-iOSNative/1 SourceBox"
        forHTTPHeaderField:@"User-Agent"];
    BOOL isDirect = [urlString isEqualToString:[self fetchURLForRecord:record].absoluteString];
    // 上次成功的镜像地址也带条件请求，没变同样 304 秒回。
    BOOL canConditional = isDirect ||
        [[NSURL URLWithString:urlString].host
            isEqualToString:LCNPSBString(record[@"preferredFetchHost"])];
    // 上次没带 UDID 拉到锁定列表、这次带 UDID 认回：旧 ETag
    // 是锁定响应的，带上可能 304 继续锁定。身份变了不带
    // 条件头，真拉一次。
    if ([urlString containsString:@"udid="] &&
        !LCNPSBBool(record[@"prevFetchUsedUDID"], NO)) {
        canConditional = NO;
    }
    if (canConditional && LCNPSBString(record[@"etag"]).length > 0) {
        [request setValue:record[@"etag"] forHTTPHeaderField:@"If-None-Match"];
    }
    if (canConditional && LCNPSBString(record[@"lastModified"]).length > 0) {
        [request setValue:record[@"lastModified"] forHTTPHeaderField:@"If-Modified-Since"];
    }
    NSURLSessionDataTask *task = [_fetchSession dataTaskWithRequest:request];
    task.taskDescription = [NSString stringWithFormat:@"%@|%ld", recordID,
        (long)[self fetchGenerationForRecordID:recordID]];
    _fetchTasks[recordID] = task;
    [task resume];
}

- (void)finishFetchForRecord:(NSMutableDictionary *)record
                        data:(NSData *)data
                      status:(NSInteger)status
                errorMessage:(NSString *)errorMessage
                  generation:(NSInteger)generation
                        etag:(NSString *)etag
                lastModified:(NSString *)lastModified {
    NSString *recordID = record[@"id"];
    // 旧响应（删源/改地址后回来）不写回，名额已由取消路径回收。
    if ([self recordWithID:recordID] == nil ||
        generation != [self fetchGenerationForRecordID:recordID]) return;
    NSString *urlSnapshot = [record[@"urlString"] copy];
    if (status > 0) record[@"lastFetchStatus"] = @(status);
    [_fetchTasks removeObjectForKey:recordID];
    [_refreshing removeObject:recordID];
    [_fetchForce removeObjectForKey:recordID];
    if (_activeRefreshes > 0) _activeRefreshes--;
    [self startQueuedRefreshes];
    [_refreshProgress removeObjectForKey:recordID];
    @synchronized (self) {
        [_fetchData removeObjectForKey:recordID];
        [_fetchOversized removeObject:recordID];
    }
    [_fetchCandidates removeObjectForKey:recordID];
    NSArray *completions = [_fetchCompletions[recordID] copy];
    [_fetchCompletions removeObjectForKey:recordID];
    if (status == 304 && _payloads[recordID] == nil) {
        // 304 但本地没目录（缓存丢了）：清掉校验头全量重拉一次，
        // 不能拿空目录当刷新成功。完成回调挂回新一轮。
        [record removeObjectForKey:@"etag"];
        [record removeObjectForKey:@"lastModified"];
        [_fetchUsedUDID removeObjectForKey:recordID];
        [self refreshRecord:record force:YES bypassStoreThrottle:YES
                 completion:^{
            for (void (^done)(void) in completions) done();
        }];
        return;
    }
    if (status == 304) {
        [_fetchUsedUDID removeObjectForKey:recordID];
        record[@"lastFetchedAt"] = @([NSDate date].timeIntervalSince1970);
        NSString *blacklist304 =
            [self blacklistMessageInPayload:_payloads[recordID]];
        if (blacklist304.length > 0) {
            [self markBlacklistCooldownForRecord:record
                                         message:blacklist304];
        } else {
            [record removeObjectForKey:@"lastError"];
            [record removeObjectForKey:@"lastErrorDetail"];
            [self saveRecords];
            LCNPSBPostChanged();
        }
        _refreshFinishedAt[recordID] = [NSDate date];
    } else if (data.length > 0) {
        // 内容指纹没变就别再解析几 MB JSON、写缓存、重建目录：
        // 商店源不给 ETag 时下拉刷新大半时间耗在这。
        uint64_t fingerprint = 1469598103934665603ULL;
        const unsigned char *bytes = data.bytes;
        for (NSUInteger i = 0; i < data.length; i++) {
            fingerprint ^= bytes[i];
            fingerprint *= 1099511628211ULL;
        }
        NSString *fingerprintText = [NSString stringWithFormat:@"%llu-%lu",
            (unsigned long long)fingerprint, (unsigned long)data.length];
        if (_payloads[recordID] != nil &&
            [record[@"lastDataFingerprint"] isEqualToString:fingerprintText]) {
            [_fetchUsedUDID removeObjectForKey:recordID];
            if (etag.length > 0) record[@"etag"] = etag;
            if (lastModified.length > 0) record[@"lastModified"] = lastModified;
            record[@"lastFetchedAt"] = @([NSDate date].timeIntervalSince1970);
            NSString *blacklistSame =
                [self blacklistMessageInPayload:_payloads[recordID]];
            if (blacklistSame.length > 0) {
                [self markBlacklistCooldownForRecord:record
                                             message:blacklistSame];
            } else {
                [record removeObjectForKey:@"lastError"];
                [record removeObjectForKey:@"lastErrorDetail"];
                [self saveRecords];
            }
            _refreshFinishedAt[recordID] = [NSDate date];
            for (void (^done)(void) in completions) done();
            return;
        }
        // 后台解析只用调度时快照：record copy、已有 payload、
        // fallback 名、缓存 URL 都在主线程先取好，后台不回读
        // record/_payloads/_metadata 本体（主线程持续原地改）。
        NSDictionary *recordSnapshot = [record copy];
        NSDictionary *existingPayloadSnapshot = _payloads[recordID];
        NSString *fallbackNameSnapshot = [self sourceNameForRecord:record];
        NSURL *payloadCacheURLSnapshot =
            [self payloadCacheURLForRecord:recordSnapshot];
        NSURL *goodPayloadCacheURLSnapshot =
            [self goodPayloadCacheURLForRecord:recordSnapshot];
        dispatch_async(_workQueue, ^{
            NSString *parseError = nil;
            NSDictionary *payload = [self parseSourceData:data
                                             fallbackName:fallbackNameSnapshot
                                                    error:&parseError];
            NSString *blacklistMessage =
                [self blacklistMessageInPayload:payload];
            if (blacklistMessage.length == 0 && payload == nil) {
                // 拉黑也可能以纯文本/错误 JSON 返回，解析不成源
                // 数据时扫原文（限前 64KB，防大响应误扫）。
                NSString *rawText = [[NSString alloc]
                    initWithData:[data subdataWithRange:
                        NSMakeRange(0, MIN(data.length, 64 * 1024))]
                        encoding:NSUTF8StringEncoding] ?: @"";
                blacklistMessage = [self blacklistMessageInText:rawText] ?:
                    [self blacklistMessageInText:parseError];
            }
            // 删源/改地址都会 bump generation（cancelFetch），
            // 后台只凭代次判仍当前，不回读 record 本体；
            // 回主线程后 currentOnMain 再按本体复核。
            BOOL stillCurrent =
                generation == [self fetchGenerationForRecordID:recordID];
            // 已有目录是不是好目录：旧缓存本身是拉黑提示页时
            // hadPayload 为真也不能算好缓存。用调度时快照。
            NSDictionary *existingPayload = existingPayloadSnapshot;
            BOOL hadGoodPayload = existingPayload != nil &&
                [self blacklistMessageInPayload:existingPayload].length == 0 &&
                [existingPayload[@"apps"] count] > 0;
            // parseSourceData 对 apps 为空恒返回 nil（走
            // parseError 分支不覆盖旧目录），无空 payload 分支。
            // 拉黑提示页不覆盖已有好缓存：冷却期继续用旧目录
            // 参与搜索与更新判定。好响应同时写备份，之后任何
            // 一轮拉黑都覆盖不掉。
            if (payload != nil && stillCurrent &&
                !(blacklistMessage.length > 0 && hadGoodPayload)) {
                [data writeToURL:payloadCacheURLSnapshot atomically:YES];
                if (blacklistMessage.length == 0 &&
                    [payload[@"apps"] count] > 0) {
                    [data writeToURL:goodPayloadCacheURLSnapshot
                          atomically:YES];
                }
                [self saveMetadataForRecord:recordSnapshot payload:payload];
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                BOOL currentOnMain =
                    [self recordWithID:recordID] != nil &&
                    generation == [self fetchGenerationForRecordID:recordID] &&
                    [record[@"urlString"] isEqualToString:urlSnapshot];
                if (!currentOnMain) {
                    for (void (^done)(void) in completions) done();
                    return;
                }
                if (payload != nil && blacklistMessage.length > 0) {
                    [self->_fetchUsedUDID removeObjectForKey:recordID];
                    record[@"lastFetchedAt"] =
                        @([NSDate date].timeIntervalSince1970);
                    record[@"isStore"] = payload[@"isStore"] ?: @YES;
                    NSDictionary *existing = self->_payloads[recordID];
                    BOOL existingGood = existing != nil &&
                        [self blacklistMessageInPayload:existing].length == 0 &&
                        [existing[@"apps"] count] > 0;
                    if (!existingGood) {
                        // 当前目录不是好目录：有备份恢复备份，
                        // 没有才把提示页放进目录让用户看见。
                        NSDictionary *good =
                            [self goodCachedPayloadForRecord:record];
                        [self setPayload:good ?: payload
                             forRecordID:recordID];
                        [self rebuildCatalog];
                    }
                    self->_refreshFinishedAt[recordID] = [NSDate date];
                    [self markBlacklistCooldownForRecord:record
                                                 message:blacklistMessage];
                } else if (payload != nil) {
                    [self setPayload:payload forRecordID:recordID];
                    // ETag 解析成功后才落盘，解析失败不更新校验头，
                    // 下次不会 304 拿旧数据当刷新成功。
                    if (etag.length > 0) record[@"etag"] = etag;
                    if (lastModified.length > 0) {
                        record[@"lastModified"] = lastModified;
                    }
                    record[@"lastFetchedAt"] = @([NSDate date].timeIntervalSince1970);
                    record[@"lastBytes"] = @(data.length);
                    record[@"lastDataFingerprint"] = fingerprintText;
                    record[@"isStore"] = payload[@"isStore"] ?: @NO;
                    [record removeObjectForKey:@"lastError"];
                    [record removeObjectForKey:@"lastErrorDetail"];
                    self->_refreshFinishedAt[recordID] = [NSDate date];
                    [self saveRecords];
                    // 整批刷新中增量重建（节流）：先到的源先上
                    // 列表，不等整批收尾才一次性出现。
                    if (self->_bulkRefreshDepth == 0) {
                        [self rebuildCatalog];
                    } else {
                        [self scheduleIncrementalCatalogRebuild];
                    }
                    // 不再首刷后立刻带 UDID 补拉一次：一轮刷新同源
                    // 只拉一次。例外：已知商店源拉回锁定列表且
                    // 这次没带 UDID（官网/别的插件解锁过），带
                    // 本机 UDID 真拉一次认回，绕 60 秒节流；
                    // 下一次已带 UDID，不会循环。
                    BOOL reclaim = LCNPSBBool(payload[@"isStore"], NO) &&
                        !LCNPSBBool(record[@"lastFetchUsedUDID"], NO) &&
                        [self prefillUDIDForRecord:record
                                      autoDetected:NULL].length > 0;
                    if (reclaim) {
                        NSInteger lockedApps = 0;
                        for (NSDictionary *app in payload[@"apps"] ?: @[]) {
                            if ([self downloadableVersionForApp:app] == nil) {
                                lockedApps++;
                            }
                        }
                        reclaim = lockedApps > 0;
                    }
                    [self->_fetchUsedUDID removeObjectForKey:recordID];
                    if (reclaim) {
                        [record removeObjectForKey:@"etag"];
                        [record removeObjectForKey:@"lastModified"];
                        dispatch_async(dispatch_get_main_queue(), ^{
                            [self refreshRecord:record force:YES
                                bypassStoreThrottle:YES completion:nil];
                        });
                    }
                } else if (blacklistMessage.length > 0) {
                    [self->_fetchUsedUDID removeObjectForKey:recordID];
                    [self markBlacklistCooldownForRecord:record
                                                 message:blacklistMessage];
                } else {
                    [self->_fetchUsedUDID removeObjectForKey:recordID];
                    record[@"lastError"] = parseError ?: @"源数据解析失败";
                    record[@"lastErrorDetail"] = [NSString stringWithFormat:
                        @"%@\n地址：%@", parseError ?: @"源数据解析失败",
                        record[@"urlString"] ?: @""];
                    [self saveRecords];
                    LCNPSBPostChanged();
                }
                for (void (^done)(void) in completions) done();
            });
        });
        return;
    } else {
        [_fetchUsedUDID removeObjectForKey:recordID];
        NSString *blacklistError =
            [self blacklistMessageInText:errorMessage];
        if (blacklistError.length > 0) {
            [self markBlacklistCooldownForRecord:record
                                         message:blacklistError];
        } else {
            record[@"lastError"] = errorMessage ?: @"刷新失败";
            record[@"lastErrorDetail"] = [NSString stringWithFormat:
                @"%@\n地址：%@", errorMessage ?: @"刷新失败",
                record[@"urlString"] ?: @""];
            [self saveRecords];
            LCNPSBPostChanged();
        }
    }
    for (void (^done)(void) in completions) done();
}

#pragma mark NSURLSessionDataDelegate（源刷新）

- (void)URLSession:(NSURLSession *)session
          dataTask:(NSURLSessionDataTask *)dataTask
didReceiveResponse:(NSURLResponse *)response
 completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler {
    completionHandler(NSURLSessionResponseAllow);
}

- (void)URLSession:(NSURLSession *)session
          dataTask:(NSURLSessionDataTask *)dataTask
    didReceiveData:(NSData *)data {
    // 代理回调在会话自己的串行队列：数据直接在这里拼，不再每块
    // 都派发主线程拼几 MB JSON 把界面和转圈拖卡。进度节流通知。
    NSArray<NSString *> *parts =
        [dataTask.taskDescription componentsSeparatedByString:@"|"];
    NSString *recordID = parts.firstObject;
    if (parts.count >= 2 &&
        parts[1].integerValue != [self fetchGenerationForRecordID:recordID]) {
        return;
    }
    NSMutableData *buffer = nil;
    @synchronized (self) { buffer = self->_fetchData[recordID]; }
    if (buffer == nil) return;
    // 源响应上限 32MB：异常/恶意源超大响应不撑爆内存。
    if (buffer.length + data.length > 32 * 1024 * 1024) {
        @synchronized (self) {
            [self->_fetchOversized addObject:recordID];
            [buffer setLength:0];
        }
        [dataTask cancel];
        return;
    }
    [buffer appendData:data];
    long long expected = dataTask.response.expectedContentLength;
    if (expected > 0) {
        double progress = MIN(1.0, (double)buffer.length / (double)expected);
        NSTimeInterval now = [NSDate date].timeIntervalSince1970;
        BOOL shouldPost = NO;
        @synchronized (self) {
            if (now - [self->_progressPostedAt[recordID] doubleValue] > 0.6) {
                self->_progressPostedAt[recordID] = @(now);
                shouldPost = YES;
            }
        }
        if (shouldPost) {
            dispatch_async(dispatch_get_main_queue(), ^{
                self->_refreshProgress[recordID] = @(progress);
                LCNPSBPostChanged();
            });
        }
    }
}

- (void)URLSession:(NSURLSession *)session
              task:(NSURLSessionTask *)task
didCompleteWithError:(NSError *)error {
    NSArray<NSString *> *parts =
        [task.taskDescription componentsSeparatedByString:@"|"];
    NSString *recordID = parts.firstObject;
    NSInteger generation = parts.count >= 2 ? parts[1].integerValue : 0;
    NSData *receivedData = nil;
    BOOL oversized = NO;
    @synchronized (self) {
        receivedData = [self->_fetchData[recordID] copy];
        oversized = [self->_fetchOversized containsObject:recordID];
    }
    NSString *taskHost = task.currentRequest.URL.host;
    dispatch_async(dispatch_get_main_queue(), ^{
        NSMutableDictionary *record = [self recordWithID:recordID];
        if (record == nil ||
            generation != [self fetchGenerationForRecordID:recordID]) return;
        NSHTTPURLResponse *http =
            [task.response isKindOfClass:[NSHTTPURLResponse class]]
                ? (NSHTTPURLResponse *)task.response : nil;
        NSInteger status = http.statusCode;
        NSData *data = receivedData;
        if (oversized) {
            [self finishFetchForRecord:record data:nil status:status
                          errorMessage:@"源数据过大，已取消刷新"
                            generation:generation etag:nil lastModified:nil];
            return;
        }
        if (error == nil && status >= 200 && status < 400 &&
            taskHost.length > 0) {
            record[@"preferredFetchHost"] = taskHost;
        }
        BOOL hasMoreCandidates = [self->_fetchCandidates[recordID] count] > 0;
        if (status == 304) {
            [self finishFetchForRecord:record data:nil status:304
                          errorMessage:nil generation:generation
                                  etag:nil lastModified:nil];
            return;
        }
        if (error == nil && status >= 200 && status < 300 && data.length > 0) {
            // ETag 先不落盘，解析成功后 finish 里再存。
            [self finishFetchForRecord:record data:data status:status
                          errorMessage:nil generation:generation
                                  etag:http.allHeaderFields[@"ETag"]
                          lastModified:http.allHeaderFields[@"Last-Modified"]];
            return;
        }
        if (hasMoreCandidates && error.code != NSURLErrorCancelled) {
            // 直连失败自动换镜像（GitHub 源），不让大哥手动重试。
            [self startFetchForRecord:record];
            return;
        }
        NSString *message = nil;
        if (status > 0) message = [NSString stringWithFormat:@"刷新失败（HTTP %ld）", (long)status];
        else if (error != nil) message = error.localizedDescription;
        else message = @"源返回了空内容";
        [self finishFetchForRecord:record data:nil status:status
                      errorMessage:message generation:generation
                              etag:nil lastModified:nil];
    });
}

#pragma mark UDID 解锁


- (NSString *)activationKeyForURLString:(NSString *)urlString {
    NSURLComponents *components = [NSURLComponents
        componentsWithString:LCNPSBTrim(urlString ?: @"")];
    if (components.host.length == 0) return nil;
    components.scheme = components.scheme.lowercaseString;
    components.host = components.host.lowercaseString;
    components.fragment = nil;
    LCNPSBStripSensitiveQueryItems(components);
    NSString *path = components.path ?: @"";
    while (path.length > 1 && [path hasSuffix:@"/"]) {
        path = [path substringToIndex:path.length - 1];
    }
    components.path = path;
    return components.string;
}

- (NSMutableDictionary *)savedActivations {
    id stored = [self storedObjectForKey:LCNPSBActivationsKey];
    return [stored isKindOfClass:[NSDictionary class]]
        ? [stored mutableCopy] : [NSMutableDictionary dictionary];
}

- (void)rememberActivationForRecord:(NSDictionary *)record
                               udid:(NSString *)udid code:(NSString *)code {
    NSString *key = [self activationKeyForURLString:record[@"urlString"]];
    NSString *cleanUDID = LCNPSBTrim(udid ?: @"");
    NSString *cleanCode = [LCNPSBTrim(code ?: @"") uppercaseString];
    if (key.length == 0 || cleanUDID.length == 0 || cleanCode.length == 0) return;
    NSMutableDictionary *activations = [self savedActivations];
    NSDictionary *old = activations[key];
    if ([old[@"udid"] isEqualToString:cleanUDID] &&
        [old[@"code"] isEqualToString:cleanCode]) return;
    activations[key] = @{@"udid": cleanUDID, @"code": cleanCode,
                         @"activatedAt": @([NSDate date].timeIntervalSince1970)};
    [self storeObject:activations forKey:LCNPSBActivationsKey];
}

- (BOOL)applySavedActivationToRecord:(NSMutableDictionary *)record {
    NSString *key = [self activationKeyForURLString:record[@"urlString"]];
    NSDictionary *saved = key.length > 0 ? [self savedActivations][key] : nil;
    NSString *udid = LCNPSBString(saved[@"udid"]);
    NSString *code = LCNPSBString(saved[@"code"]);
    if (udid.length == 0 || code.length == 0) return NO;
    BOOL changed = ![record[@"udid"] isEqualToString:udid] ||
                   ![record[@"unlockCode"] isEqualToString:code] ||
                   !LCNPSBBool(record[@"isStore"], NO);
    record[@"udid"] = udid;
    record[@"unlockCode"] = code;
    // 先标商店源，首刷就带 UDID 读取服务器已激活状态。
    record[@"isStore"] = @YES;
    return changed;
}

- (NSString *)effectiveUDIDForRecord:(NSDictionary *)record {
    // UDID 只发给该源自己绑定过的记录，不拿全局 UDID 发给所有商店源。
    NSString *udid = LCNPSBTrim(LCNPSBString(record[@"udid"]) ?: @"");
    return udid.length > 0 ? udid : nil;
}

/// 手填 UDID 记住：形状对才记全局，下次解锁别的源自动预填，
/// 不用再手填。形状不对只存该源记录，不污染全局预填。
- (void)rememberDeviceUDID:(NSString *)udid {
    NSString *clean = LCNPSBTrim(udid ?: @"");
    if (!LCNPSBIsRealUDID(clean)) return;
    _udidCache = clean;
    _udidCacheLoaded = YES;
    [self storeObject:clean forKey:LCNPSBUDIDKey];
}

- (nullable NSString *)prefillUDIDForRecord:(NSDictionary *)record
                               autoDetected:(nullable BOOL *)autoDetected {
    if (autoDetected != NULL) *autoDetected = NO;
    NSString *bound = [self effectiveUDIDForRecord:record];
    if (bound.length > 0) return bound;
    if (!_udidCacheLoaded) {
        _udidCache = LCNPSBString([self storedObjectForKey:LCNPSBUDIDKey]);
        _udidCacheLoaded = YES;
    }
    if (_udidCache.length > 0) return _udidCache;
    NSString *detected = LCNPSBAutoDetectedUDID();
    if (detected.length > 0 && autoDetected != NULL) *autoDetected = YES;
    return detected;
}

- (void)setUDID:(NSString *)udid forRecord:(NSDictionary *)record {
    [self setUDID:udid forRecord:record bypassStoreThrottle:NO];
}

- (void)setUDID:(NSString *)udid forRecord:(NSDictionary *)record
    bypassStoreThrottle:(BOOL)bypassStoreThrottle {
    NSString *clean = LCNPSBTrim(udid ?: @"");
    NSMutableDictionary *target = [self recordWithID:record[@"id"]];
    if (target != nil) {
        if (clean.length > 0) {
            target[@"udid"] = clean;
            [self rememberDeviceUDID:clean];
        }
        else [target removeObjectForKey:@"udid"];
        [target removeObjectForKey:@"etag"];
        [target removeObjectForKey:@"lastModified"];
        [self saveRecords];
        // 冷却中 refreshRecord 会直接跳过，只保存不拉取。
        [self refreshRecord:target force:YES
            bypassStoreThrottle:bypassStoreThrottle completion:nil];
    }
}

- (NSString *)unlockStateForRecord:(NSDictionary *)record {
    NSString *cooldown = [self blacklistCooldownTextForRecord:record];
    if (cooldown.length > 0) return cooldown;
    if ([self effectiveUDIDForRecord:record].length == 0) return @"未绑定 UDID";
    NSDictionary *payload = _payloads[record[@"id"]];
    if (payload == nil || ![self isStoreRecord:record]) return @"已填写 UDID";
    NSInteger downloadable = [self downloadableCountForRecord:record];
    NSInteger locked = [self lockedCountForRecord:record];
    if (downloadable > 0) {
        return locked > 0
            ? [NSString stringWithFormat:@"已绑定 · %ld 个应用可下载 · %ld 个待解锁",
                (long)downloadable, (long)locked]
            : [NSString stringWithFormat:@"已绑定 · %ld 个应用可下载", (long)downloadable];
    }
    if (LCNPSBString(record[@"unlockCode"]).length > 0) {
        return @"已激活 · 刷新后读取已解锁内容";
    }
    return @"已填写 UDID · 尚未解锁（需要解锁码绑定）";
}

- (NSString *)unlockDiagnosticForRecord:(NSDictionary *)record {
    if (record[@"id"] == nil) return @"诊断：源记录已不存在";
    NSDictionary *payload = _payloads[record[@"id"]];
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    NSInteger status = [record[@"lastFetchStatus"] integerValue];
    [parts addObject:status > 0
        ? [NSString stringWithFormat:@"上次刷新 HTTP %ld", (long)status]
        : @"上次刷新状态未知"];
    [parts addObject:LCNPSBBool(record[@"lastFetchUsedUDID"], NO)
        ? @"带 UDID" : @"未带 UDID"];
    [parts addObject:[NSString stringWithFormat:@"可下载 %ld · 待解锁 %ld",
        (long)[self downloadableCountForRecord:record],
        (long)[self lockedCountForRecord:record]]];
    NSString *sourceMessage = LCNPSBString(payload[@"message"]);
    if (sourceMessage.length > 0) {
        [parts addObject:[NSString stringWithFormat:@"源消息：%@",
            sourceMessage.length > 80
                ? LCNPSBTruncateGraphemes(sourceMessage, 80) : sourceMessage]];
    }
    NSString *serverMessage = LCNPSBString(record[@"lastUnlockMessage"]);
    if (serverMessage.length > 0) {
        [parts addObject:[NSString stringWithFormat:@"解锁回复：%@",
            serverMessage.length > 80
                ? LCNPSBTruncateGraphemes(serverMessage, 80) : serverMessage]];
    }
    return [@"诊断：" stringByAppendingString:
        [parts componentsJoinedByString:@" · "]];
}

- (void)unlockRecord:(NSDictionary *)record
                udid:(NSString *)udid
                code:(NSString *)code
          completion:(void (^)(BOOL, NSString *))completion {
    NSString *cleanUDID = LCNPSBTrim(udid ?: @"");
    NSString *cleanCode = [LCNPSBTrim(code ?: @"") uppercaseString];
    if (cleanUDID.length == 0 || cleanCode.length == 0) {
        if (completion != nil) completion(NO, @"UDID 和解锁码都要填");
        return;
    }
    NSMutableDictionary *gateTarget = [self recordWithID:record[@"id"]];
    if (gateTarget == nil) {
        // 源已删不 POST：解锁码不白提交、激活登记无处绑。
        if (completion != nil) completion(NO, @"源已删除，无法绑定");
        return;
    }
    NSString *cooldown = gateTarget != nil
        ? [self blacklistCooldownTextForRecord:gateTarget] : nil;
    if (cooldown.length > 0) {
        if (completion != nil) {
            completion(NO, [cooldown stringByAppendingString:
                @"，禁止重复提交解锁码"]);
        }
        return;
    }
    NSString *unlockRecordID = record[@"id"] ?: @"";
    if ([_unlockingRecordIDs containsObject:unlockRecordID]) {
        if (completion != nil) completion(NO, @"正在绑定，请勿重复提交");
        return;
    }
    // 同一 UDID+解锁码已绑定且已有可下载内容：不重复 POST。
    if (gateTarget != nil &&
        [[self effectiveUDIDForRecord:gateTarget] isEqualToString:cleanUDID] &&
        [LCNPSBString(gateTarget[@"unlockCode"]).uppercaseString
            isEqualToString:cleanCode] &&
        [self downloadableCountForRecord:gateTarget] > 0) {
        if (completion != nil) completion(YES, @"已绑定，无需重复提交");
        return;
    }
    [_unlockingRecordIDs addObject:unlockRecordID];
    NSURL *base = [NSURL URLWithString:record[@"urlString"] ?: @""];
    // http 明文源不在这里拦截：调用方（绑定页）先弹窗提醒明文风险，
    // 用户确认后才调到这里放行（大哥 2026-12-22 定口径）。
    // 解锁地址优先用源 payload 给的 unlockURL 模板（如 91Sign
    // 解锁页），没有才退回源地址本身。旧实现无视 unlockURL，
    // 直接 POST 源地址且不带 csrf token/会话 cookie，91Sign
    // 这类 Laravel 表单站直接回 csrf token mismatch。
    NSString *unlockURLString =
        LCNPSBString(_payloads[record[@"id"]][@"unlockURL"]);
    NSURL *unlockBase = unlockURLString.length > 0
        ? [NSURL URLWithString:unlockURLString relativeToURL:base].absoluteURL
        : nil;
    if (unlockBase.host.length == 0) {
        NSURLComponents *components = [NSURLComponents componentsWithURL:base
                                                 resolvingAgainstBaseURL:NO];
        NSMutableArray<NSURLQueryItem *> *items =
            [(components.queryItems ?: @[]) mutableCopy];
        [items filterUsingPredicate:
            [NSPredicate predicateWithFormat:@"name != 'udid' AND name != 'code'"]];
        components.queryItems = items.count > 0 ? items : nil;
        unlockBase = components.URL;
    }
    if (unlockBase == nil) {
        [_unlockingRecordIDs removeObject:unlockRecordID];
        if (completion != nil) completion(NO, @"解锁地址生成失败");
        return;
    }
    NSCharacterSet *formAllowed = [NSCharacterSet
        characterSetWithCharactersInString:
            @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"];
    NSString *(^formEncode)(NSString *) = ^NSString *(NSString *value) {
        return [value stringByAddingPercentEncodingWithAllowedCharacters:formAllowed] ?: @"";
    };
    // 模板占位符 {udid}/{code}（含 %7B..%7D、大小写不敏感）替换。
    NSURL *(^substitute)(NSURL *, NSString *, NSString *) =
        ^NSURL *(NSURL *url, NSString *udidValue, NSString *codeValue) {
        NSString *out = url.absoluteString ?: @"";
        NSRegularExpression *udidRE = [NSRegularExpression
            regularExpressionWithPattern:@"(?i)(?:\\{udid\\}|%7budid%7d)"
                                 options:0 error:NULL];
        out = [udidRE stringByReplacingMatchesInString:out options:0
            range:NSMakeRange(0, out.length) withTemplate:formEncode(udidValue)];
        NSRegularExpression *codeRE = [NSRegularExpression
            regularExpressionWithPattern:@"(?i)(?:\\{code\\}|%7bcode%7d)"
                                 options:0 error:NULL];
        out = [codeRE stringByReplacingMatchesInString:out options:0
            range:NSMakeRange(0, out.length) withTemplate:formEncode(codeValue)];
        return [NSURL URLWithString:out] ?: url;
    };
    // 独立会话带 cookie：GET 解锁页拿的会话 cookie 必须跟 POST
    // 同一个会话，csrf token 才对得上。
    NSURLSessionConfiguration *sessionConfig =
        [NSURLSessionConfiguration ephemeralSessionConfiguration];
    sessionConfig.HTTPCookieAcceptPolicy = NSHTTPCookieAcceptPolicyAlways;
    sessionConfig.timeoutIntervalForRequest = 30.0;
    NSURLSession *unlockSession = [NSURLSession sessionWithConfiguration:sessionConfig];
    // 会话队列解析只用调度时快照名，不回读 record/_payloads。
    NSString *unlockFallbackName = [self sourceNameForRecord:record];
    __weak typeof(self) weakSelf = self;
    void (^handleResponse)(NSData *, NSURLResponse *, NSError *) =
        ^(NSData *data, NSURLResponse *response, NSError *error) {
        // 解锁响应可能是整源 JSON：后台解析，能复用就不二次拉源。
        NSDictionary *payload = data.length > 0
            ? [weakSelf parseSourceData:data
                           fallbackName:unlockFallbackName
                                  error:NULL] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            [strongSelf->_unlockingRecordIDs removeObject:unlockRecordID];
            NSInteger status = [response isKindOfClass:[NSHTTPURLResponse class]]
                ? ((NSHTTPURLResponse *)response).statusCode : 0;
            NSString *message = nil;
            id json = data.length > 0
                ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL]
                : nil;
            if ([json isKindOfClass:[NSDictionary class]]) {
                message = LCNPSBString(json[@"message"]) ?: LCNPSBString(json[@"msg"]);
            }
            if (message.length > 0) {
                NSMutableDictionary *diagTarget =
                    [strongSelf recordWithID:record[@"id"]];
                if (diagTarget != nil) {
                    diagTarget[@"lastUnlockMessage"] =
                        message.length > 240
                            ? LCNPSBTruncateGraphemes(message, 240) : message;
                    [strongSelf saveRecords];
                }
            }
            NSString *blacklistMessage =
                [strongSelf blacklistMessageInPayload:payload] ?:
                [strongSelf blacklistMessageInText:message];
            if (blacklistMessage.length > 0) {
                NSMutableDictionary *target =
                    [strongSelf recordWithID:record[@"id"]];
                if (target != nil) {
                    [strongSelf markBlacklistCooldownForRecord:target
                                                       message:blacklistMessage];
                }
                if (completion != nil) {
                    completion(NO, [strongSelf
                        blacklistCooldownTextForRecord:target] ?:
                        @"已被源主拉黑，已自动停拉冷却");
                }
                return;
            }
            // 「体验卡每个设备仅限使用一次/已使用/已激活」：卡已
            // 在本机用过=服务器有激活记录，不直接判失败。存绑定、
            // 清校验头（防锁定响应 ETag 304 继续锁定），带 UDID
            // 真拉一次核实：拉回可下载列表判解锁成功，仍锁定才
            // 如实提示并保留服务器原文。
            NSString *fullText = data.length > 0
                ? ([[NSString alloc] initWithData:data
                    encoding:NSUTF8StringEncoding] ?: @"") : @"";
            NSString *probe = message.length > 0 ? message : fullText;
            BOOL alreadyUsed =
                [probe containsString:@"仅限使用一次"] ||
                [probe containsString:@"已使用"] ||
                [probe containsString:@"已激活"] ||
                [probe containsString:@"已绑定"] ||
                [probe.lowercaseString containsString:@"already used"] ||
                [probe.lowercaseString containsString:@"already activated"];
            BOOL payloadDownloadable = NO;
            for (NSDictionary *app in payload[@"apps"] ?: @[]) {
                if ([strongSelf downloadableVersionForApp:app] != nil) {
                    payloadDownloadable = YES;
                    break;
                }
            }
            BOOL expired = [probe containsString:@"过期"] ||
                [probe containsString:@"到期"] ||
                [probe.lowercaseString containsString:@"expired"];
            if (alreadyUsed && expired && !payloadDownloadable &&
                error == nil) {
                // 体验卡已过期：带 UDID 认回也读不到已解锁内容，
                // 不再真拉核实，如实提示并保留服务器原文。
                if (completion != nil) {
                    completion(NO, [NSString stringWithFormat:
                        @"%@（体验卡可能已过期，认回不了，需要新解锁码）",
                        message.length > 0 ? message : @"激活失败"]);
                }
                return;
            }
            if (alreadyUsed && !payloadDownloadable && error == nil) {
                NSMutableDictionary *target =
                    [strongSelf recordWithID:record[@"id"]];
                if (target != nil) {
                    NSString *serverMessage = message.length > 0
                        ? message : @"激活失败";
                    // alreadyUsed 判定过宽（「已绑定其他设备」
                    // 也命中）：先临时写入供带 UDID 真拉核实，
                    // 核实成功才登记激活；失败回滚本次写入，
                    // 不把错误绑定持久化持续带 UDID/code 刷新。
                    id previousUDID = target[@"udid"];
                    id previousCode = target[@"unlockCode"];
                    id previousIsStore = target[@"isStore"];
                    id previousETag = target[@"etag"];
                    id previousModified = target[@"lastModified"];
                    target[@"udid"] = cleanUDID;
                    target[@"unlockCode"] = cleanCode;
                    target[@"isStore"] = @YES;
                    [target removeObjectForKey:@"etag"];
                    [target removeObjectForKey:@"lastModified"];
                    [strongSelf saveRecords];
                    [strongSelf->_unlockingRecordIDs
                        addObject:unlockRecordID];
                    [strongSelf refreshRecord:target force:YES
                        bypassStoreThrottle:YES completion:^{
                        [strongSelf->_unlockingRecordIDs
                            removeObject:unlockRecordID];
                        NSMutableDictionary *after =
                            [strongSelf recordWithID:record[@"id"]];
                        BOOL reclaimed = after != nil &&
                            [strongSelf downloadableCountForRecord:after] > 0;
                        if (reclaimed) {
                            [strongSelf rememberActivationForRecord:record
                                                               udid:cleanUDID
                                                               code:cleanCode];
                            [strongSelf rememberDeviceUDID:cleanUDID];
                        } else if (after != nil) {
                            // 回滚临时绑定，恢复核实前状态。
                            if (previousUDID != nil) {
                                after[@"udid"] = previousUDID;
                            } else {
                                [after removeObjectForKey:@"udid"];
                            }
                            if (previousCode != nil) {
                                after[@"unlockCode"] = previousCode;
                            } else {
                                [after removeObjectForKey:@"unlockCode"];
                            }
                            if (previousIsStore != nil) {
                                after[@"isStore"] = previousIsStore;
                            } else {
                                [after removeObjectForKey:@"isStore"];
                            }
                            if (previousETag != nil) {
                                after[@"etag"] = previousETag;
                            }
                            if (previousModified != nil) {
                                after[@"lastModified"] = previousModified;
                            }
                            [strongSelf saveRecords];
                        }
                        if (completion != nil) {
                            completion(reclaimed, reclaimed
                                ? @"已激活，已认回解锁内容"
                                : [NSString stringWithFormat:@"%@\n%@",
                                    serverMessage,
                                    [strongSelf
                                        unlockDiagnosticForRecord:after]]);
                        }
                    }];
                    return;
                }
            }
            if (error != nil || status < 200 || status >= 300) {
                if (completion != nil) {
                    completion(NO, message.length > 0 ? message
                        : (error.localizedDescription ?: @"解锁服务器无响应"));
                }
                return;
            }
            if (message.length == 0) {
                message = LCNPSBTrim([[NSString alloc]
                    initWithData:[data subdataWithRange:NSMakeRange(0, MIN(data.length, 200))]
                        encoding:NSUTF8StringEncoding] ?: @"");
            }
            BOOL hasDownloadable = NO;
            for (NSDictionary *app in payload[@"apps"] ?: @[]) {
                if ([strongSelf downloadableVersionForApp:app] != nil) {
                    hasDownloadable = YES;
                    break;
                }
            }
            // 成功判定：明确成功文案（排除「未成功/不成功/失败」等否定）
            // 或响应里真有可下载应用。只回整源 JSON 但应用仍锁定、
            // 或文案是失败，不算解锁，不登记激活。
            BOOL explicitSuccess = [message containsString:@"成功"] &&
                ![message containsString:@"未成功"] &&
                ![message containsString:@"不成功"] &&
                ![message containsString:@"失败"] &&
                ![message containsString:@"无效"] &&
                ![message containsString:@"已使用"] &&
                ![message containsString:@"错误"];
            BOOL unlockOK = explicitSuccess || hasDownloadable;
            if (unlockOK) {
                NSMutableDictionary *target = [strongSelf recordWithID:record[@"id"]];
                if (target != nil) target[@"unlockCode"] = cleanCode;
                // 登记已激活：删源重加自动恢复，不用再激活。
                [strongSelf rememberActivationForRecord:record
                                                   udid:cleanUDID
                                                   code:cleanCode];
                [strongSelf rememberDeviceUDID:cleanUDID];
                if ([payload[@"apps"] count] > 0 && target != nil) {
                    target[@"udid"] = cleanUDID;
                    [target removeObjectForKey:@"etag"];
                    [target removeObjectForKey:@"lastModified"];
                    target[@"lastFetchedAt"] = @([NSDate date].timeIntervalSince1970);
                    target[@"lastBytes"] = @(data.length);
                    target[@"isStore"] = payload[@"isStore"] ?: @NO;
                    NSURL *unlockCacheURL =
                        [strongSelf payloadCacheURLForRecord:[target copy]];
                    dispatch_async(strongSelf->_workQueue, ^{
                        [data writeToURL:unlockCacheURL atomically:YES];
                    });
                    [strongSelf setPayload:payload forRecordID:target[@"id"]];
                    [strongSelf saveMetadataForRecord:target payload:payload];
                    [strongSelf saveRecords];
                    [strongSelf rebuildCatalog];
                } else {
                    [strongSelf setUDID:cleanUDID forRecord:record
                        bypassStoreThrottle:YES];
                }
                if (completion != nil) {
                    completion(YES, message.length > 0 ? message : @"解锁成功");
                }
            } else if (completion != nil) {
                completion(NO, message.length > 0 ? message : @"解锁失败");
            }
        });
    };
    // 提交一次；表单 POST 撞 csrf mismatch 时重取 token 重试一次，
    // 不无限重试（少拉取）。UDID/解锁码不进任何日志。
    __block void (^fetchAndSubmit)(NSInteger);
    void (^submitRequest)(NSURLRequest *, BOOL, NSInteger) =
        ^(NSURLRequest *request, BOOL isFormPost, NSInteger retryLeft) {
        [[unlockSession dataTaskWithRequest:request
            completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            NSInteger status = [response isKindOfClass:[NSHTTPURLResponse class]]
                ? ((NSHTTPURLResponse *)response).statusCode : 0;
            NSString *text = data.length > 0
                ? [[NSString alloc] initWithData:data
                    encoding:NSUTF8StringEncoding] : nil;
            // 只认 419 或明确 mismatch 文案：成功页常带 csrf
            // meta/隐藏字段，含 "csrf" 字样不等于 token 失效，
            // 误判会把一次性解锁码重复提交。成功文案/可下载
            // payload 标记出现时更不重试，先交 handleResponse
            // 按成功口径判定。
            NSString *lowerText = text.lowercaseString ?: @"";
            BOOL explicitMismatch =
                [lowerText containsString:@"csrf token mismatch"] ||
                [lowerText containsString:@"csrf mismatch"] ||
                [lowerText containsString:@"token mismatch"] ||
                [lowerText containsString:@"page expired"];
            BOOL looksSuccessful = status >= 200 && status < 300 &&
                (([text containsString:@"成功"] &&
                  ![text containsString:@"未成功"] &&
                  ![text containsString:@"不成功"] &&
                  ![text containsString:@"失败"]) ||
                 [lowerText containsString:@"downloadurl"] ||
                 [lowerText containsString:@"download_url"]);
            BOOL csrfMismatch = status == 419 || explicitMismatch;
            if (isFormPost && csrfMismatch && !looksSuccessful &&
                retryLeft > 0) {
                fetchAndSubmit(retryLeft - 1);
                return;
            }
            // 终局响应：会话用完即失效释放，不靠任务完成回收。
            [unlockSession finishTasksAndInvalidate];
            handleResponse(data, response, error);
        }] resume];
    };
    fetchAndSubmit = ^(NSInteger retryLeft) {
        // 先 GET 解锁页：只带 UDID 占位，不把解锁码放进 GET。
        NSURL *pageURL = substitute(unlockBase, cleanUDID, @"");
        NSMutableURLRequest *pageRequest =
            [NSMutableURLRequest requestWithURL:pageURL];
        pageRequest.timeoutInterval = 30.0;
        [pageRequest setValue:@"text/html,application/xhtml+xml,*/*"
            forHTTPHeaderField:@"Accept"];
        [pageRequest setValue:@"esign/LCSign/CFNetwork"
            forHTTPHeaderField:@"User-Agent"];
        [[unlockSession dataTaskWithRequest:pageRequest
            completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            NSString *html = data.length > 0
                ? [[NSString alloc] initWithData:data
                    encoding:NSUTF8StringEncoding] : nil;
            // 解析 csrf token：隐藏字段多种命名 + meta 标签兜底。
            NSString *tokenName = nil;
            NSString *tokenValue = nil;
            NSArray<NSString *> *tokenNames = @[@"_token", @"csrf_token",
                @"authenticity_token", @"csrfmiddlewaretoken",
                @"_csrf", @"csrf", @"__RequestVerificationToken"];
            for (NSString *name in tokenNames) {
                for (NSString *pattern in @[
                    [NSString stringWithFormat:
                        @"(?is)<input[^>]*name\\s*=\\s*[\"']%@[\"'][^>]*value\\s*=\\s*[\"']([^\"']*)[\"']", name],
                    [NSString stringWithFormat:
                        @"(?is)<input[^>]*value\\s*=\\s*[\"']([^\"']*)[\"'][^>]*name\\s*=\\s*[\"']%@[\"']", name]]) {
                    NSRegularExpression *re = [NSRegularExpression
                        regularExpressionWithPattern:pattern options:0 error:NULL];
                    NSTextCheckingResult *match = html.length > 0
                        ? [re firstMatchInString:html options:0
                            range:NSMakeRange(0, html.length)] : nil;
                    if (match.numberOfRanges > 1) {
                        tokenName = name;
                        tokenValue = [html substringWithRange:[match rangeAtIndex:1]];
                        break;
                    }
                }
                if (tokenValue.length > 0) break;
            }
            if (tokenValue.length == 0 && html.length > 0) {
                NSRegularExpression *metaRE = [NSRegularExpression
                    regularExpressionWithPattern:
                        @"(?is)<meta[^>]*name\\s*=\\s*[\"']csrf-token[\"'][^>]*content\\s*=\\s*[\"']([^\"']*)[\"']"
                    options:0 error:NULL];
                NSTextCheckingResult *match = [metaRE firstMatchInString:html
                    options:0 range:NSMakeRange(0, html.length)];
                if (match.numberOfRanges > 1) {
                    tokenName = @"_token";
                    tokenValue = [html substringWithRange:[match rangeAtIndex:1]];
                }
            }
            if (tokenValue.length == 0) {
                // 页面没有 csrf 表单（或 GET 失败）：回退原 GET 模板
                // 兑换方式，{udid}/{code} 占位替换，无占位拼 query。
                NSURL *redeemURL = substitute(unlockBase, cleanUDID, cleanCode);
                if ([redeemURL.absoluteString isEqualToString:unlockBase.absoluteString]) {
                    NSURLComponents *components = [NSURLComponents
                        componentsWithURL:unlockBase resolvingAgainstBaseURL:NO];
                    NSMutableArray<NSURLQueryItem *> *items =
                        [(components.queryItems ?: @[]) mutableCopy];
                    [items filterUsingPredicate:[NSPredicate
                        predicateWithFormat:@"name != 'udid' AND name != 'code'"]];
                    [items addObject:[NSURLQueryItem queryItemWithName:@"udid"
                                                                value:cleanUDID]];
                    [items addObject:[NSURLQueryItem queryItemWithName:@"code"
                                                                value:cleanCode]];
                    components.queryItems = items;
                    redeemURL = components.URL ?: redeemURL;
                }
                NSMutableURLRequest *redeemRequest =
                    [NSMutableURLRequest requestWithURL:redeemURL];
                redeemRequest.timeoutInterval = 30.0;
                [redeemRequest setValue:@"application/json, text/plain, */*"
                    forHTTPHeaderField:@"Accept"];
                [redeemRequest setValue:@"esign/LCSign/CFNetwork"
                    forHTTPHeaderField:@"User-Agent"];
                submitRequest(redeemRequest, NO, 0);
                return;
            }
            // 表单流程：解析 form action 与全部字段，UDID/解锁码
            // 按字段名映射填入，其余隐藏字段原样带上。
            NSString *action = nil;
            NSRegularExpression *formRE = [NSRegularExpression
                regularExpressionWithPattern:
                    @"(?is)<form[^>]*action\\s*=\\s*[\"']([^\"']*)[\"']"
                options:0 error:NULL];
            NSTextCheckingResult *formMatch = [formRE firstMatchInString:html
                options:0 range:NSMakeRange(0, html.length)];
            if (formMatch.numberOfRanges > 1) {
                action = [html substringWithRange:[formMatch rangeAtIndex:1]];
            }
            NSURL *postURL = action.length > 0
                ? [NSURL URLWithString:action relativeToURL:pageURL].absoluteURL
                : pageURL;
            postURL = substitute(postURL, cleanUDID, cleanCode);
            NSMutableDictionary<NSString *, NSString *> *fields =
                [NSMutableDictionary dictionary];
            NSRegularExpression *inputRE = [NSRegularExpression
                regularExpressionWithPattern:@"(?is)<input[^>]*>"
                options:0 error:NULL];
            NSString *(^attr)(NSString *, NSString *) =
                ^NSString *(NSString *tag, NSString *attrName) {
                NSRegularExpression *re = [NSRegularExpression
                    regularExpressionWithPattern:[NSString stringWithFormat:
                        @"(?is)%@\\s*=\\s*[\"']([^\"']*)[\"']", attrName]
                    options:0 error:NULL];
                NSTextCheckingResult *m = [re firstMatchInString:tag options:0
                    range:NSMakeRange(0, tag.length)];
                return m.numberOfRanges > 1
                    ? [tag substringWithRange:[m rangeAtIndex:1]] : nil;
            };
            for (NSTextCheckingResult *m in [inputRE matchesInString:html
                    options:0 range:NSMakeRange(0, html.length)]) {
                NSString *tag = [html substringWithRange:m.range];
                NSString *name = attr(tag, @"name");
                if (name.length == 0) continue;
                NSString *lower = name.lowercaseString;
                if ([tokenNames containsObject:name]) {
                    fields[name] = tokenValue;
                } else if ([lower containsString:@"udid"] ||
                           [lower containsString:@"device"]) {
                    fields[name] = cleanUDID;
                } else if ([lower containsString:@"code"] ||
                           [lower containsString:@"redeem"] ||
                           [lower containsString:@"card"] ||
                           [lower containsString:@"cdk"] ||
                           [lower containsString:@"key"]) {
                    fields[name] = cleanCode;
                } else if ([attr(tag, @"type").lowercaseString
                               isEqualToString:@"hidden"]) {
                    fields[name] = attr(tag, @"value") ?: @"";
                }
            }
            if (fields[tokenName] == nil) fields[tokenName] = tokenValue;
            BOOL hasUDIDField = NO, hasCodeField = NO;
            for (NSString *name in fields) {
                if ([fields[name] isEqualToString:cleanUDID]) hasUDIDField = YES;
                if ([fields[name] isEqualToString:cleanCode]) hasCodeField = YES;
            }
            if (!hasUDIDField) fields[@"udid"] = cleanUDID;
            if (!hasCodeField) fields[@"code"] = cleanCode;
            NSMutableArray<NSString *> *pairs = [NSMutableArray array];
            for (NSString *name in fields) {
                [pairs addObject:[NSString stringWithFormat:@"%@=%@",
                    formEncode(name), formEncode(fields[name])]];
            }
            NSMutableURLRequest *postRequest =
                [NSMutableURLRequest requestWithURL:postURL];
            postRequest.timeoutInterval = 30.0;
            postRequest.HTTPMethod = @"POST";
            postRequest.HTTPBody = [[pairs componentsJoinedByString:@"&"]
                dataUsingEncoding:NSUTF8StringEncoding];
            [postRequest setValue:@"application/x-www-form-urlencoded"
                forHTTPHeaderField:@"Content-Type"];
            [postRequest setValue:@"application/json, text/plain, */*"
                forHTTPHeaderField:@"Accept"];
            [postRequest setValue:@"esign/LCSign/CFNetwork"
                forHTTPHeaderField:@"User-Agent"];
            [postRequest setValue:pageURL.absoluteString
                forHTTPHeaderField:@"Referer"];
            if (pageURL.scheme.length > 0 && pageURL.host.length > 0) {
                [postRequest setValue:[NSString stringWithFormat:@"%@://%@",
                    pageURL.scheme, pageURL.host] forHTTPHeaderField:@"Origin"];
            }
            [postRequest setValue:tokenValue forHTTPHeaderField:@"X-CSRF-TOKEN"];
            submitRequest(postRequest, YES, retryLeft);
        }] resume];
    };
    fetchAndSubmit(1);
}

#pragma mark 下载入队与派发安装

- (NSDictionary *)enqueueEntry:(NSDictionary *)entry version:(NSDictionary *)version {
    _globalError = nil;
    // 候选只认同一份快照（详情页指定版本也一样）：成员/
    // 版本按用户在详情页选的源与版本，覆盖 target 认快照
    // 候选那份已装，不现算另一份。
    NSDictionary *candidate = [self updateCandidateForEntry:entry];
    NSDictionary *best = (version == nil ? candidate[@"member"] : nil) ?:
        [self bestEntryForEntry:entry];
    NSDictionary *app = best[@"app"];
    NSDictionary *targetVersion = version ?: candidate[@"latest"] ?:
        [self downloadableVersionForApp:app] ?:
        [self latestVersionForApp:app];
    if (targetVersion == nil ||
        ![self isValidDownloadURL:targetVersion[@"downloadURL"]]) {
        _globalError = @"这个应用没有可下载的安装包";
        LCNPSBPostChanged();
        return nil;
    }
    NSURL *url = [NSURL URLWithString:targetVersion[@"downloadURL"]];
    NSString *extension = url.pathExtension.lowercaseString;
    BOOL isAPK = [extension isEqualToString:@"apk"];
    NSString *fileName = [NSString stringWithFormat:@"%@-%@.%@",
        app[@"name"] ?: @"app", targetVersion[@"version"] ?: @"",
        isAPK ? @"apk" : @"ipa"];
    // 强制 target（单行/详情同口径）：只要这条目认得出已装
    // （候选快照/严格查找/宽松显示任一），job 必须带准
    // targetBundle+targetFolder 才许入队；宽松认到已装但
    // 严格 target 认不准（同名多份/包名对不上）直接拒绝
    // 入队，绝不生成无 target 任务派发装成第二份。真没装
    // （三路都认不到）才按新装入队。
    LCNPAppModel *targetInstalled = candidate[@"installed"];
    if (targetInstalled == nil) {
        targetInstalled = [self installedAppForEntry:entry
                                             context:[self candidateContext]
                                           candidate:candidate
                                   candidateComputed:YES];
    }
    if (targetInstalled == nil &&
        entry[@"upToDateInstalled"] != nil) {
        targetInstalled = [self installedCopyForUpToDateEntry:entry];
    }
    BOOL targetRecognized = targetInstalled != nil &&
        (targetInstalled.bundleId.length > 0 ||
         targetInstalled.originalBundleId.length > 0) &&
        targetInstalled.folderName.length > 0;
    if (!targetRecognized) {
        LCNPAppModel *displayInstalled =
            [self displayInstalledAppForEntry:entry
                                    candidate:candidate
                            candidateComputed:YES];
        if (candidate != nil || displayInstalled != nil ||
            entry[@"upToDateInstalled"] != nil) {
            _globalError =
                @"没认准已装应用，已停止安装防装成第二份，请下拉刷新或长按绑定后再试";
            LCNPSBPostChanged();
            return nil;
        }
        targetInstalled = nil;
    }
    NSMutableDictionary *jobInfo = [@{
        @"bundleIdentifier": app[@"bundleIdentifier"] ?: @"",
        @"appName": app[@"name"] ?: @"",
        @"version": targetVersion[@"version"] ?: @"",
        @"build": targetVersion[@"buildVersion"] ?: @"",
        @"urlString": targetVersion[@"downloadURL"],
        @"totalBytes": targetVersion[@"size"] ?: @0,
        @"iconURL": app[@"iconURL"] ?: @"",
        @"sourceName": best[@"sourceName"] ?: @"",
        @"sourceTint": app[@"tintColor"] ?: best[@"sourceTint"] ?: @"",
        @"fileName": fileName,
        @"isAPK": @(isAPK),
        @"isStoreApp": @(LCNPSBBool(app[@"isStoreApp"], NO)),
        @"userInitiated": @YES,
    } mutableCopy];
    // target 优先原包名：签名改过包名的拷贝 bundleId 是改后
    // 名，拿它当覆盖目标改包派发会对不上原应用装出第二个；
    // originalBundleId 才是宿主要覆盖的那份身份。
    NSString *targetBundleID =
        targetInstalled.originalBundleId.length > 0
            ? targetInstalled.originalBundleId
            : targetInstalled.bundleId;
    if (targetBundleID.length > 0) {
        jobInfo[@"targetBundleIdentifier"] = targetBundleID;
    }
    if (targetInstalled.folderName.length > 0) {
        // 确证别名候选的覆盖目标认准这份拷贝（同包多份时
        // 派发/对账按文件夹名对，不只按包名）。
        jobInfo[@"targetFolderName"] = targetInstalled.folderName;
    }
    return [[LCNPSBDownloadEngine sharedEngine] enqueueJob:jobInfo];
}


- (NSDictionary *)visibleUpdateEntryForBundleID:(NSString *)bundleID
                                        version:(NSString *)version {
    return [self visibleUpdateEntryForBundleID:bundleID
                                       version:version
                                     updateKey:nil
                                    folderName:nil];
}

/// 精确找可见更新条目：带 updateKey/文件夹时必须与候选已装
/// 那份（包名|文件夹）完全对上才认，同包名多份（抖多/果多）
/// 不回落第一条，找不到返回 nil 不动作，防更新错应用。
/// 没带身份的旧行只认包名+版本都对上的，不再版本对不上
/// 也拿同包名第一条凑数。
- (NSDictionary *)visibleUpdateEntryForBundleID:(NSString *)bundleID
                                        version:(NSString *)version
                                      updateKey:(NSString *)updateKey
                                     folderName:(NSString *)folderName {
    if (bundleID.length == 0 && updateKey.length == 0) return nil;
    for (NSDictionary *entry in [self visibleUpdates]) {
        // 只认同一份候选快照（与商店 infos 同轮发布）：
        // 重算中也用上一轮，行/动作/状态同一判定，不现算
        // 出一份与商店行对不上的候选来派发。
        NSDictionary *candidate =
            [self candidateForVisibleUpdateEntry:entry];
        LCNPAppModel *installed = candidate[@"installed"];
        if (installed == nil) continue;
        if (bundleID.length > 0 &&
            ![installed.bundleId isEqualToString:bundleID]) continue;
        if (updateKey.length > 0) {
            NSString *key = [NSString stringWithFormat:@"%@|%@",
                installed.bundleId ?: @"", installed.folderName ?: @""];
            if (![key isEqualToString:updateKey]) continue;
        }
        if (folderName.length > 0 &&
            ![installed.folderName isEqualToString:folderName]) continue;
        if (updateKey.length > 0 || folderName.length > 0) {
            // 身份已精确对上：源刚刷新出更新版本时商店行
            // 版本落后一版，仍是同一份已装的更新条目，
            // 按当前候选走，不拿旧链接另开一条路。
            return entry;
        }
        if (version.length == 0 ||
            LCNPCompareVersions(candidate[@"latest"][@"version"], version) ==
                NSOrderedSame) {
            return entry;
        }
    }
    return nil;
}

- (NSDictionary *)sanitizedUpdateStateForEntry:(NSDictionary *)entry {
    NSDictionary *state = [self installStateForEntry:entry];
    NSString *kind = state[@"kind"] ?: @"";
    // 没任务时商店按钮显示「更新」，不给进度圈状态。
    if ([kind isEqualToString:@"updateAvailable"] ||
        [kind isEqualToString:@"notInstalled"] ||
        [kind isEqualToString:@"installed"]) {
        return nil;
    }
    NSMutableDictionary *result = [@{@"kind": kind} mutableCopy];
    if (state[@"dispatchState"] != nil) {
        result[@"dispatchState"] = state[@"dispatchState"];
    }
    if (state[@"progress"] != nil) result[@"progress"] = state[@"progress"];
    if (state[@"speed"] != nil) result[@"speed"] = state[@"speed"];
    if (state[@"message"] != nil) result[@"message"] = state[@"message"];
    return result;
}

- (NSDictionary *)visibleUpdateDownloadStateForBundleID:(NSString *)bundleID
                                                version:(NSString *)version {
    return [self visibleUpdateDownloadStateForBundleID:bundleID
                                                version:version
                                              updateKey:nil
                                             folderName:nil];
}

- (NSDictionary *)visibleUpdateDownloadStateForBundleID:(NSString *)bundleID
                                                version:(NSString *)version
                                              updateKey:(NSString *)updateKey
                                             folderName:(NSString *)folderName {
    NSDictionary *entry = [self visibleUpdateEntryForBundleID:bundleID
                                                       version:version
                                                     updateKey:updateKey
                                                    folderName:folderName];
    if (entry == nil) return nil;
    return [self sanitizedUpdateStateForEntry:entry];
}


/// 桌面安装中效果快照：任务身份优先带覆盖目标
/// （targetFolderName/targetBundleIdentifier，更新认准已装那份），
/// 新装带源包名/真实包名/名称/图标供桌面占位。只读引擎已发布
/// 快照与进度指标（progressForJob 队列外读 metrics），主线程
/// 调用不等引擎队列、不碰文件系统。失败/已成功任务不返回，
/// 桌面据此恢复正常图标。
- (NSArray<NSDictionary *> *)desktopInstallStatesSnapshot {
    LCNPSBDownloadEngine *engine = [LCNPSBDownloadEngine sharedEngine];
    NSMutableArray<NSDictionary *> *result = [NSMutableArray array];
    for (NSDictionary *job in [engine jobsSnapshot]) {
        NSString *state = LCNPSBString(job[@"state"]) ?: @"";
        NSString *dispatch = LCNPSBString(job[@"dispatchState"]) ?: @"";
        NSString *kind = nil;
        if ([state isEqualToString:@"queued"] ||
            [state isEqualToString:@"preparing"] ||
            [state isEqualToString:@"downloading"] ||
            [state isEqualToString:@"paused"]) {
            kind = state;
        } else if ([state isEqualToString:@"completed"] &&
                   ([dispatch isEqualToString:@"waitingResult"] ||
                    [dispatch isEqualToString:@"deferred"] ||
                    [dispatch isEqualToString:@"pausedDispatch"])) {
            kind = @"installing";
        }
        if (kind == nil) continue;
        // 与商店同口径全程连续：下载 0–90%，待安装停
        // 90%，安装 90–99% 估算爬升，不回头重走。
        double progress = 0.0;
        if ([kind isEqualToString:@"installing"]) {
            if ([dispatch isEqualToString:@"deferred"] ||
                [dispatch isEqualToString:@"pausedDispatch"]) {
                progress = LCNPSBOverallWaitingProgress;
            } else {
                NSTimeInterval since =
                    [job[@"dispatchStartedAt"] doubleValue];
                NSTimeInterval elapsed = since > 0
                    ? MAX(0, [NSDate date].timeIntervalSince1970 - since)
                    : 0;
                progress = LCNPSBOverallInstallProgress(elapsed);
            }
        } else {
            progress = LCNPSBOverallDownloadProgress(
                [engine progressForJob:job]);
        }
        progress = MIN(1.0, MAX(0.0, progress));
        NSMutableDictionary *item = [@{
            @"jobID": LCNPSBString(job[@"id"]) ?: @"",
            @"kind": kind,
            @"dispatchState": dispatch,
            @"progress": @(progress),
            @"folderName":
                LCNPSBString(job[@"targetFolderName"]) ?: @"",
            @"bundleId":
                LCNPSBString(job[@"targetBundleIdentifier"]) ?: @"",
            @"sourceBundleId":
                LCNPSBString(job[@"bundleIdentifier"]) ?: @"",
            @"realBundleId":
                LCNPSBString(job[@"realBundleIdentifier"]) ?: @"",
            @"appName": LCNPSBString(job[@"appName"]) ?: @"",
            @"iconURL": LCNPSBString(job[@"iconURL"]) ?: @"",
            @"version": LCNPSBString(job[@"version"]) ?: @"",
            @"build": LCNPSBString(job[@"build"]) ?: @"",
            @"createdAt": job[@"createdAt"] ?: @0,
            // 更新任务（带覆盖目标）桌面只压暗原格，绝不出占位格：
            // 替换中原文件夹短暂消失/新文件夹先落位时占位会与
            // 原格并排成两份。
            @"isUpdate": @(LCNPSBString(job[@"targetFolderName"]).length > 0 ||
                           LCNPSBString(job[@"targetBundleIdentifier"]).length > 0),
            // 派发基线（派发前同名/同包已装文件夹）：桌面只藏
            // 基线外新出现的临时文件夹，基线内的正常应用
            // （含共用包名的抖多/果多/红果）绝不藏。
            @"baselineFolders":
                [job[@"dispatchBaselineFolders"] isKindOfClass:[NSArray class]]
                    ? job[@"dispatchBaselineFolders"] : @[],
        } mutableCopy];
        NSString *iconURL = item[@"iconURL"];
        if (iconURL.length > 0) {
            UIImage *icon = [[LCNPSBIconCache sharedCache]
                cachedImageForURLString:iconURL];
            if (icon != nil) {
                item[@"iconImage"] = icon;
            } else if (![_desktopIconLoadRequested containsObject:iconURL]) {
                // 占位图标只请求一次：回来发变更通知，桌面把
                // 占位图换成真图标；失败不反复拉，免得每次
                // 进度通知都重试一张坏图。
                [_desktopIconLoadRequested addObject:iconURL];
                [[LCNPSBIconCache sharedCache]
                    loadImageForURLString:iconURL
                               completion:^(UIImage *image) {
                    if (image != nil) LCNPSBPostChanged();
                }];
            }
        }
        [result addObject:[item copy]];
    }
    // 按统一选 job 规则排序发布：桌面同应用多任务同档先到
    // 先得，排在最前的就是源页/商店选中的那份，进度与
    // 点按对象三边一致。version/build/createdAt 一并带出
    // 供桌面同档比较（旧桌面只比 kind 优先级）。
    // item 的 kind=installing 对应 job state=completed，
    // 喂统一规则前先映射回去，不然安装中被排到最后。
    NSDictionary *(^jobForItem)(NSDictionary *) =
        ^NSDictionary *(NSDictionary *item) {
        return @{@"state": [item[@"kind"] isEqualToString:@"installing"]
                     ? @"completed" : (item[@"kind"] ?: @""),
                 @"dispatchState": item[@"dispatchState"] ?: @"",
                 @"version": item[@"version"] ?: @"",
                 @"build": item[@"build"] ?: @"",
                 @"createdAt": item[@"createdAt"] ?: @0};
    };
    [result sortUsingComparator:
        ^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        NSDictionary *jobA = jobForItem(a);
        NSDictionary *jobB = jobForItem(b);
        if ([self job:jobA beatsJob:jobB]) return NSOrderedAscending;
        if ([self job:jobB beatsJob:jobA]) return NSOrderedDescending;
        return NSOrderedSame;
    }];
    return [result copy];
}

- (void)cancelUpdateJobID:(NSString *)jobID {
    if (jobID.length == 0) return;
    LCNPSBDownloadEngine *engine = [LCNPSBDownloadEngine sharedEngine];
    for (NSDictionary *job in [engine jobsSnapshot]) {
        if (![LCNPSBString(job[@"id"]) isEqualToString:jobID]) continue;
        NSString *state = LCNPSBString(job[@"state"]) ?: @"";
        NSString *dispatch =
            LCNPSBString(job[@"dispatchState"]) ?: @"";
        // 只取消还没交安装的：排队/准备/下载/暂停/待发送/
        // 已暂停派发。等待确认已交宿主，强停会留残包/第二份，
        // 不动（先点按暂停等待，再长按取消）。
        BOOL cancellable = [state isEqualToString:@"queued"] ||
            [state isEqualToString:@"preparing"] ||
            [state isEqualToString:@"downloading"] ||
            [state isEqualToString:@"paused"] ||
            ([state isEqualToString:@"completed"] &&
             ([dispatch isEqualToString:@"deferred"] ||
              [dispatch isEqualToString:@"pausedDispatch"]));
        if (!cancellable) return;
        [self invalidateDispatchGenerationForJobID:jobID];
        [_dispatchPayloads removeObjectForKey:jobID];
        [_dispatchQueue removeObject:jobID];
        if ([_dispatchingJobID isEqualToString:jobID]) {
            [self clearDispatching];
        }
        [self removeDispatchFileForJob:job];
        [engine cancelJob:job deleteFiles:YES];
        [self noteJobDeleted:jobID];
        LCNPSBPostChanged();
        [self pumpDispatchQueue];
        return;
    }
}

/// 发新一轮派发代次令牌（主线程）：dispatchJob 开工时调，
/// 改包后台回调捕获令牌，回来先核对仍是当前轮才许派发。
- (NSUInteger)beginDispatchGenerationForJobID:(NSString *)jobID {
    NSUInteger generation = ++_dispatchGenerationCounter;
    if (jobID.length > 0) {
        _dispatchGenerations[jobID] = @(generation);
    }
    return generation;
}

/// 作废某任务当前派发轮次（暂停/取消/看门狗判失败）：旧
/// 改包回调回来令牌对不上，只删自己那份改包文件，不派发、
/// 不清新一轮的占用。恢复/重试走 dispatchJob 发新令牌。
- (void)invalidateDispatchGenerationForJobID:(NSString *)jobID {
    if (jobID.length == 0) return;
    _dispatchGenerations[jobID] = @(++_dispatchGenerationCounter);
}

- (BOOL)dispatchGeneration:(NSUInteger)generation
          isCurrentForJobID:(NSString *)jobID {
    return jobID.length > 0 && generation > 0 &&
        [_dispatchGenerations[jobID] unsignedIntegerValue] == generation;
}

/// 暂停派发/等待，不打失败：待发送移出派发队列；等待确认
/// 停占用放行后面更新（宿主可能还在装，对账仍会认成功记
/// 最近更新）。状态 pausedDispatch，桌面点按继续派发/等待，
/// 长按取消。改包文件终局前不删，恢复时还能用。
- (void)pauseDispatchForJob:(NSDictionary *)job {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self pauseDispatchForJob:job];
        });
        return;
    }
    NSString *jobID = LCNPSBString(job[@"id"]) ?: @"";
    if (jobID.length == 0) return;
    NSDictionary *current =
        [[LCNPSBDownloadEngine sharedEngine] jobWithID:jobID] ?: job;
    NSString *dispatch =
        LCNPSBString(current[@"dispatchState"]) ?: @"";
    if (![current[@"state"] isEqualToString:@"completed"] ||
        (![dispatch isEqualToString:@"deferred"] &&
         ![dispatch isEqualToString:@"waitingResult"])) {
        return;
    }
    [_dispatchQueue removeObject:jobID];
    // 作废本轮改包回调：恢复后新一轮派发时旧回调回来
    // 令牌对不上，不得重复派发/覆盖新一轮改包文件。
    [self invalidateDispatchGenerationForJobID:jobID];
    // 改包/核包阶段还没交宿主：暂停后恢复要重新走派发准备，
    // 不能当已交宿主恢复等待（会拿未改包重发装成第二份）。
    BOOL wasWaiting = [dispatch isEqualToString:@"waitingResult"] &&
        !LCNPSBBool(current[@"dispatchRewriting"], NO);
    [[LCNPSBDownloadEngine sharedEngine] updateJob:current values:@{
        @"dispatchState": @"pausedDispatch",
        @"dispatchWasWaiting": @(wasWaiting),
        @"dispatchMessage": @"已暂停安装，点按可继续安装",
        @"dispatchQueuedAt": [NSNull null],
    }];
    if ([_dispatchingJobID isEqualToString:jobID]) {
        [self clearDispatching];
    }
    LCNPSBPostChanged();
    [self pumpDispatchQueue];
    [self checkPendingDispatches];
}

/// 催派发/恢复等待：曾等待确认的先恢复对账（不立刻重发，
/// 防宿主还在装时重复派发装成第二份；无活动看门狗会重发），
/// 待发送的排到派发队列最前，派发位空就立刻泵。
- (void)resumeDispatchForJob:(NSDictionary *)job {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self resumeDispatchForJob:job];
        });
        return;
    }
    NSString *jobID = LCNPSBString(job[@"id"]) ?: @"";
    if (jobID.length == 0) return;
    LCNPSBDownloadEngine *engine = [LCNPSBDownloadEngine sharedEngine];
    NSDictionary *current = [engine jobWithID:jobID] ?: job;
    NSString *dispatch =
        LCNPSBString(current[@"dispatchState"]) ?: @"";
    if ([dispatch isEqualToString:@"deferred"]) {
        // 催派发：移到队列最前，派发位空立刻泵，不打失败。
        [_dispatchQueue removeObject:jobID];
        [_dispatchQueue insertObject:jobID atIndex:0];
        [self pumpDispatchQueue];
        LCNPSBPostChanged();
        return;
    }
    if (![dispatch isEqualToString:@"pausedDispatch"]) return;
    if (LCNPSBBool(current[@"dispatchWasWaiting"], NO)) {
        [engine updateJob:current values:@{
            @"dispatchState": @"waitingResult",
            @"dispatchWasWaiting": @NO,
            // 保留原派发时刻：暂停期间宿主装完的
            // installationDate 证据恢复后仍能认成功。
            @"dispatchStartedAt":
                [current[@"dispatchStartedAt"] doubleValue] > 0
                    ? current[@"dispatchStartedAt"]
                    : @([NSDate date].timeIntervalSince1970),
            @"dispatchRevealed": @NO,
            @"dispatchMessage": [NSNull null],
            // 暂停前记的选项框出现/消失时刻作废，恢复后
            // 重新认，防旧消失时刻立刻误判已终止。
            @"dispatchManualPromptSeenAt": @0,
            @"dispatchManualPromptGoneAt": @0,
        }];
        if (!_dispatching) {
            _dispatching = YES;
            _dispatchingJobID = jobID;
        }
        LCNPSBPostChanged();
        [self checkPendingDispatches];
        return;
    }
    [engine updateJob:current values:@{
        @"dispatchState": @"deferred",
        @"dispatchMessage": [NSNull null],
    }];
    NSDictionary *refreshed = [engine jobWithID:jobID] ?: current;
    [self queueDispatchForJob:refreshed
                       manual:LCNPSBBool(
                           refreshed[@"dispatchManual"], NO)];
    // queueDispatch 追加队尾，催派发要排最前。
    [_dispatchQueue removeObject:jobID];
    if (![_dispatchingJobID isEqualToString:jobID]) {
        [_dispatchQueue insertObject:jobID atIndex:0];
    }
    [self pumpDispatchQueue];
    LCNPSBPostChanged();
}

/// 桌面点按统一按 jobID 直达，不经条目查找（条目认不到时
/// 点按像没反应）：下载类点按暂停、已暂停再点继续续传；
/// 待发送/派发中/等待确认点按暂停派发（不打失败），
/// 已暂停派发再点继续。取消走长按菜单，不靠再点进度。
- (void)toggleUpdateJobID:(NSString *)jobID {
    if (jobID.length == 0) return;
    LCNPSBDownloadEngine *engine = [LCNPSBDownloadEngine sharedEngine];
    for (NSDictionary *job in [engine jobsSnapshot]) {
        if (![LCNPSBString(job[@"id"]) isEqualToString:jobID]) continue;
        NSString *state = LCNPSBString(job[@"state"]) ?: @"";
        NSString *dispatch = LCNPSBString(job[@"dispatchState"]) ?: @"";
        if ([state isEqualToString:@"queued"] ||
            [state isEqualToString:@"preparing"] ||
            [state isEqualToString:@"downloading"]) {
            [engine pauseJob:job];
        } else if ([state isEqualToString:@"paused"]) {
            // 已暂停显播放图标，再点继续续传（与商店/源页一致）；
            // 取消更新走桌面长按菜单。
            [engine resumeJob:job];
        } else if ([state isEqualToString:@"completed"] &&
                   ([dispatch isEqualToString:@"deferred"] ||
                    [dispatch isEqualToString:@"waitingResult"])) {
            [self pauseDispatchForJob:job];
        } else if ([state isEqualToString:@"completed"] &&
                   [dispatch isEqualToString:@"pausedDispatch"]) {
            // 已暂停派发显播放图标+「暂停」，再点继续派发/等待。
            [self resumeDispatchForJob:job];
        }
        return;
    }
}

/// 对可见更新条目执行与源内更新胶囊相同的点按动作。
/// 返回 NO 表示条目还没就绪（目录未加载），调用方等加载完再试。
- (BOOL)performActionForVisibleUpdateEntry:(NSDictionary *)entry
                                completion:(void (^)(NSDictionary *,
                                                     NSString *))completion {
    NSDictionary *state = [self installStateForEntry:entry];
    NSString *kind = state[@"kind"] ?: @"";
    NSDictionary *job = state[@"job"];
    LCNPSBDownloadEngine *engine = [LCNPSBDownloadEngine sharedEngine];
    NSString *errorMessage = nil;
    if ([kind isEqualToString:@"updateAvailable"] ||
        [kind isEqualToString:@"notInstalled"]) {
        if ([self enqueueEntry:entry version:nil] == nil) {
            errorMessage = _globalError.length > 0 ? _globalError
                : @"这个应用没有可下载的安装包";
        }
    } else if ([kind isEqualToString:@"queued"] ||
               [kind isEqualToString:@"downloading"] ||
               [kind isEqualToString:@"preparing"]) {
        // 点圈就是暂停（排队中也真暂停，不再只是优先——
        // 优先看着像点暂停没反应）；再点续传走 paused 分支。
        [engine pauseJob:job];
    } else if ([kind isEqualToString:@"paused"] ||
               [kind isEqualToString:@"downloadFailed"]) {
        [engine resumeJob:job];
    } else if ([kind isEqualToString:@"installFailed"]) {
        [self queueDispatchForJob:job manual:YES];
    } else if ([kind isEqualToString:@"installing"]) {
        // 商店/更新页与桌面同一口径：待发送点按催派发
        // （排最前、位空立刻派，不打失败）；已暂停派发点按
        // 恢复；等待确认点按暂停等待（不打失败、放行后面
        // 更新），宿主已接住的安装本身停不了。
        NSString *dispatch =
            LCNPSBString(state[@"dispatchState"]) ?:
            (LCNPSBString(job[@"dispatchState"]) ?: @"");
        if ([dispatch isEqualToString:@"deferred"] ||
            [dispatch isEqualToString:@"pausedDispatch"]) {
            [self resumeDispatchForJob:job];
        } else {
            [self pauseDispatchForJob:job];
        }
    } else if ([kind isEqualToString:@"locked"]) {
        errorMessage = @"这个应用需要解锁后才能下载";
    } else if ([kind isEqualToString:@"installed"]) {
        errorMessage = @"已是最新";
    } else {
        return NO;
    }
    LCNPSBPostChanged();
    if (completion != nil) {
        completion(errorMessage.length > 0 ? nil
                     : ([self sanitizedUpdateStateForEntry:entry] ?:
                        @{@"kind": @"preparing", @"progress": @0}),
                   errorMessage);
    }
    return YES;
}

- (void)performVisibleUpdateActionForBundleID:(NSString *)bundleID
                                      version:(NSString *)version
                                   completion:(void (^)(NSDictionary *,
                                                        NSString *))completion {
    [self performVisibleUpdateActionForBundleID:bundleID
                                        version:version
                                      updateKey:nil
                                     folderName:nil
                                     completion:completion];
}

- (void)performVisibleUpdateActionForBundleID:(NSString *)bundleID
                                      version:(NSString *)version
                                    updateKey:(NSString *)updateKey
                                   folderName:(NSString *)folderName
                                   completion:(void (^)(NSDictionary *,
                                                        NSString *))completion {
    // 目录已就绪时直接同源内胶囊动作，暂停/续传不拖延迟。
    NSDictionary *entry = [self visibleUpdateEntryForBundleID:bundleID
                                                       version:version
                                                     updateKey:updateKey
                                                    folderName:folderName];
    if (entry != nil &&
        [self performActionForVisibleUpdateEntry:entry completion:completion]) {
        return;
    }
    // 商店先于源打开时目录还没建：等缓存加载、已安装扫描、
    // 目录重建都完再按同一身份找条目入队，不拿商店行里的链接
    // 另拼安装，也不回落同包名第一条。
    __weak typeof(self) weakSelf = self;
    [self loadIfNeededWithCompletion:^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf == nil) {
            if (completion != nil) completion(nil, @"源管理未就绪");
            return;
        }
        [strongSelf refreshInstalledWithCompletion:^{
            [strongSelf rebuildCatalogWithCompletion:^{
                NSDictionary *ready =
                    [strongSelf visibleUpdateEntryForBundleID:bundleID
                                                     version:version
                                                   updateKey:updateKey
                                                  folderName:folderName];
                if (ready == nil ||
                    ![strongSelf performActionForVisibleUpdateEntry:ready
                                                         completion:completion]) {
                    if (completion != nil) {
                        completion(nil,
                            @"源里没找到这个更新，请下拉刷新后重试");
                    }
                }
            }];
        }];
    }];
}

- (NSInteger)enqueueBatchEntries:(NSArray<NSDictionary *> *)entries
                   requireTarget:(BOOL)requireTarget
                     skipSummary:(NSString **)skipSummary {
    NSString *batchID = [NSUUID UUID].UUIDString;
    NSInteger queued = 0;
    // 跳过原因计数不吞：全部更新回传 completion，普通批量
    // 由调用方 toast 计数。原因：没认准/需解锁/无可下载包/
    // 重复/已在进行/已装完。
    NSMutableDictionary<NSString *, NSNumber *> *skipped =
        [NSMutableDictionary dictionary];
    void (^noteSkip)(NSString *) = ^(NSString *reason) {
        skipped[reason] = @([skipped[reason] integerValue] + 1);
    };
    // 同一批内按覆盖目标去重（快照发布有延迟时也不重复入队）：
    // targetBundle|targetFolder，同包名不同文件夹各一份。
    NSMutableSet<NSString *> *seenTargets = [NSMutableSet set];
    LCNPSBDownloadEngine *engine = [LCNPSBDownloadEngine sharedEngine];
    for (NSDictionary *entry in entries) {
        NSDictionary *candidate =
            [self candidateForVisibleUpdateEntry:entry];
        // 更新批量必须认准已装那份：candidate/installed 为 nil
        // 就跳过报错，绝不退回 bestEntry 拼无 target 任务——
        // 无 target 派发时包名对不上就装成桌面第二份，商店行
        // 还一直转圈等对账。普通批量安装（新装）不受此限。
        LCNPAppModel *candidateInstalled = candidate[@"installed"];
        if (requireTarget &&
            (candidate == nil || candidateInstalled == nil ||
             (candidateInstalled.bundleId.length == 0 &&
              candidateInstalled.originalBundleId.length == 0))) {
            noteSkip(@"没认准已装应用");
            continue;
        }
        NSDictionary *best = candidate[@"member"] ?:
            [self bestEntryForEntry:entry];
        NSDictionary *app = best[@"app"];
        NSDictionary *latest = candidate[@"latest"] ?:
            [self downloadableVersionForApp:app] ?:
            [self latestVersionForApp:app];
        // 覆盖目标先定下来再去重：更新批量只认 candidate 那份，
        // 普通批量才退回已装查找。
        LCNPAppModel *targetInstalled = candidateInstalled;
        if (targetInstalled == nil && !requireTarget) {
            targetInstalled = [self installedAppForEntry:entry
                                                 context:[self candidateContext]
                                               candidate:candidate
                                       candidateComputed:YES];
        }
        // target 优先原包名（同 enqueueEntry 口径）：签名改名
        // 拷贝拿 bundleId 当覆盖目标会装出第二个。
        NSString *targetBundleID =
            targetInstalled.originalBundleId.length > 0
                ? targetInstalled.originalBundleId
                : targetInstalled.bundleId;
        if (requireTarget && targetBundleID.length == 0) {
            noteSkip(@"没认准已装应用");
            continue;
        }
        NSString *targetKey = nil;
        if (targetBundleID.length > 0) {
            targetKey = [NSString stringWithFormat:@"%@|%@",
                targetBundleID,
                targetInstalled.folderName ?: @""];
            if ([seenTargets containsObject:targetKey]) {
                noteSkip(@"重复更新");
                continue;
            }
            [seenTargets addObject:targetKey];
        }
        if (requireTarget) {
            // 已有任务按 candidate target 认（同包多份不串），
            // 按状态处置，不再一律跳过或另建新任务：
            // 排队/准备/下载/等待确认=已在进行跳过；
            // paused/下载 failed=resume 旧任务断点续传
            // （paused-only 全部更新靠这条续传，不另开任务）；
            // completed+派发 failed/deferred/pausedDispatch=
            // 重新派发/恢复（manual=NO，防降级照常生效）；
            // completed+succeeded 且版本已达最新=跳过。
            // 任务版本已达候选最新版（含同版本/build-only）
            // 就处置旧任务；比最新版旧才往下入队最新版。
            NSDictionary *bestJob = nil;
            NSInteger bestRank = NSIntegerMax;
            for (NSDictionary *job in [engine jobsSnapshot]) {
                if (![self job:job matchesVisibleCandidate:candidate
                                                      entry:entry]) {
                    continue;
                }
                NSString *state = job[@"state"];
                NSString *dispatch = job[@"dispatchState"];
                BOOL waiting = [state isEqualToString:@"completed"] &&
                    [dispatch isEqualToString:@"waitingResult"];
                NSDictionary *jobVersion = @{
                    @"version": LCNPSBString(job[@"version"]) ?: @"",
                    @"buildVersion": LCNPSBString(job[@"build"]) ?: @"",
                };
                BOOL newerThanInstalled =
                    [self version:jobVersion
                        isNewerThanInstalled:targetInstalled];
                BOOL reachesLatest =
                    LCNPSBString(latest[@"version"]).length > 0 &&
                    LCNPCompareVersions(job[@"version"],
                                        latest[@"version"]) !=
                        NSOrderedAscending;
                NSInteger rank = -1;
                if ([state isEqualToString:@"queued"] ||
                    [state isEqualToString:@"preparing"] ||
                    [state isEqualToString:@"downloading"] || waiting) {
                    rank = 0;
                } else if (!newerThanInstalled && !reachesLatest) {
                    continue;
                } else if ([state isEqualToString:@"paused"]) {
                    rank = 1;
                } else if ([state isEqualToString:@"failed"]) {
                    rank = 2;
                } else if ([state isEqualToString:@"completed"] &&
                           ([dispatch isEqualToString:@"failed"] ||
                            [dispatch isEqualToString:@"deferred"] ||
                            [dispatch isEqualToString:@"pausedDispatch"] ||
                            [dispatch isEqualToString:@"notDispatched"])) {
                    rank = 3;
                } else if ([state isEqualToString:@"completed"] &&
                           [dispatch isEqualToString:@"succeeded"] &&
                           LCNPCompareVersions(job[@"version"],
                                               latest[@"version"]) !=
                               NSOrderedAscending) {
                    rank = 4;
                }
                if (rank < 0) continue;
                if (rank < bestRank ||
                    (rank == bestRank && bestJob != nil &&
                     LCNPCompareVersions(job[@"version"],
                                         bestJob[@"version"]) ==
                         NSOrderedDescending)) {
                    bestJob = job;
                    bestRank = rank;
                }
            }
            if (bestJob != nil) {
                if (bestRank == 0) {
                    noteSkip(@"已在下载/安装中");
                } else if (bestRank == 1 || bestRank == 2) {
                    [engine resumeJob:bestJob];
                    queued++;
                } else if (bestRank == 3) {
                    if ([bestJob[@"dispatchState"]
                            isEqualToString:@"pausedDispatch"] ||
                        [bestJob[@"dispatchState"]
                            isEqualToString:@"deferred"]) {
                        [self resumeDispatchForJob:bestJob];
                    } else {
                        [self queueDispatchForJob:bestJob manual:NO];
                    }
                    queued++;
                } else {
                    noteSkip(@"已安装完成");
                }
                continue;
            }
        }
        // 普通批量同样强制 target：宽松认到已装但严格
        // target 认不准就跳过，不生成无 target 任务装第二份。
        if (!requireTarget && targetBundleID.length == 0 &&
            [self displayInstalledAppForEntry:entry
                                    candidate:candidate
                            candidateComputed:YES] != nil) {
            noteSkip(@"没认准已装应用");
            continue;
        }
        // 锁定候选不进批量入队（需解锁行只展示）；已有任务
        // 已在上面处置，锁定的是最新版也不挡旧任务续传。
        if ([candidate[@"locked"] boolValue]) {
            noteSkip(@"需解锁");
            continue;
        }
        if (latest == nil ||
            ![self isValidDownloadURL:latest[@"downloadURL"]]) {
            noteSkip(@"没有可下载的安装包");
            continue;
        }
        if (!requireTarget) {
            // 普通批量已有任务去重：同目标同版本在途/暂停/
            // 已完成不重复入队；无目标按源包名+版本去重。
            BOOL alreadyQueued = NO;
            if (targetBundleID.length > 0) {
                for (NSDictionary *job in [engine jobsSnapshot]) {
                    NSString *state = job[@"state"];
                    BOOL active = [state isEqualToString:@"downloading"] ||
                        [state isEqualToString:@"preparing"] ||
                        [state isEqualToString:@"queued"] ||
                        [state isEqualToString:@"paused"] ||
                        [state isEqualToString:@"completed"];
                    if (!active) continue;
                    if (![job[@"version"]
                            isEqualToString:latest[@"version"]]) continue;
                    // 旧任务 target 可能是改名 bundleId，新口径
                    // 是原包名，两者都认同一目标防重复入队。
                    if (![job[@"targetBundleIdentifier"]
                            isEqualToString:targetBundleID] &&
                        ![job[@"targetBundleIdentifier"]
                            isEqualToString:
                                targetInstalled.bundleId ?: @""]) continue;
                    if (targetInstalled.folderName.length > 0 &&
                        ![job[@"targetFolderName"]
                            isEqualToString:targetInstalled.folderName]) continue;
                    alreadyQueued = YES;
                    break;
                }
            } else if ([engine activeJobForBundleID:app[@"bundleIdentifier"]
                                            version:latest[@"version"]] != nil) {
                alreadyQueued = YES;
            }
            if (alreadyQueued) {
                noteSkip(@"已在下载/安装中");
                continue;
            }
        }
        NSURL *url = [NSURL URLWithString:latest[@"downloadURL"]];
        BOOL isAPK = [url.pathExtension.lowercaseString isEqualToString:@"apk"];
        NSMutableDictionary *jobInfo = [@{
            @"bundleIdentifier": app[@"bundleIdentifier"] ?: @"",
            @"appName": app[@"name"] ?: @"",
            @"version": latest[@"version"] ?: @"",
            @"build": latest[@"buildVersion"] ?: @"",
            @"urlString": latest[@"downloadURL"],
            @"totalBytes": latest[@"size"] ?: @0,
            @"iconURL": app[@"iconURL"] ?: @"",
            @"sourceName": best[@"sourceName"] ?: @"",
            @"fileName": [NSString stringWithFormat:@"%@-%@.%@",
                app[@"name"] ?: @"app", latest[@"version"] ?: @"",
                isAPK ? @"apk" : @"ipa"],
            @"isAPK": @(isAPK),
            @"isStoreApp": @(LCNPSBBool(app[@"isStoreApp"], NO)),
            @"batchID": batchID,
        } mutableCopy];
        if (targetBundleID.length > 0) {
            jobInfo[@"targetBundleIdentifier"] = targetBundleID;
        }
        if (targetInstalled.folderName.length > 0) {
            jobInfo[@"targetFolderName"] = targetInstalled.folderName;
        }
        [engine enqueueJob:jobInfo];
        queued++;
    }
    if (skipped.count > 0) {
        NSArray<NSString *> *order = @[@"没认准已装应用", @"需解锁",
            @"没有可下载的安装包", @"已在下载/安装中",
            @"已安装完成", @"重复更新"];
        NSMutableArray<NSString *> *parts = [NSMutableArray array];
        NSInteger totalSkipped = 0;
        for (NSString *reason in order) {
            NSInteger count = [skipped[reason] integerValue];
            if (count <= 0) continue;
            totalSkipped += count;
            [parts addObject:[NSString stringWithFormat:
                @"%@ %ld 个", reason, (long)count]];
        }
        NSString *summary = [NSString stringWithFormat:
            @"跳过 %ld 个：%@", (long)totalSkipped,
            [parts componentsJoinedByString:@"、"]];
        if (skipSummary != NULL) {
            *skipSummary = summary;
        } else if (requireTarget) {
            // 调用方没接汇总时仍给可见提示，不静默吞掉。
            _globalError = [summary stringByAppendingString:
                @"，请下拉刷新后重试"];
            LCNPSBPostChanged();
        }
    }
    return queued;
}

- (NSInteger)enqueueBatchEntries:(NSArray<NSDictionary *> *)entries
                   requireTarget:(BOOL)requireTarget {
    return [self enqueueBatchEntries:entries requireTarget:requireTarget
                         skipSummary:NULL];
}

- (NSInteger)enqueueBatchEntries:(NSArray<NSDictionary *> *)entries {
    return [self enqueueBatchEntries:entries requireTarget:NO];
}


- (void)enqueueLinkURL:(NSURL *)url
                  name:(NSString *)name
               version:(NSString *)version
                 isAPK:(BOOL)isAPK {
    [[LCNPSBDownloadEngine sharedEngine] enqueueJob:@{
        @"bundleIdentifier": LCNPSBHashID(@"sb.link.", url.absoluteString ?: @""),
        @"appName": name.length > 0 ? name : @"链接下载",
        @"version": version ?: @"",
        @"urlString": url.absoluteString ?: @"",
        @"totalBytes": @0,
        @"fileName": [NSString stringWithFormat:@"%@.%@",
            name.length > 0 ? name : @"app", isAPK ? @"apk" : @"ipa"],
        @"isAPK": @(isAPK),
        @"sourceName": @"链接下载",
        @"isLinkDownload": @YES,
    }];
}

- (NSInteger)enqueueLocalFiles:(NSArray<NSURL *> *)fileURLs {
    NSString *batchID = fileURLs.count > 1 ? [NSUUID UUID].UUIDString : nil;
    NSInteger queued = 0;
    for (NSURL *fileURL in fileURLs) {
        BOOL scoped = [fileURL startAccessingSecurityScopedResource];
        @try {
            NSString *extension = fileURL.pathExtension.lowercaseString;
            // 选择器已只放行 .ipa，这里再兜底拦截：非 .ipa
            // 一律不拷贝、不入队（APK、zip 等都不收）。
            if (![extension isEqualToString:@"ipa"]) continue;
            NSString *jobID = [NSUUID UUID].UUIDString;
            NSURL *directory = [LCNPSBSubdirectory(@"Downloads")
                URLByAppendingPathComponent:jobID isDirectory:YES];
            [[NSFileManager defaultManager] createDirectoryAtURL:directory
                                     withIntermediateDirectories:YES
                                                      attributes:nil error:NULL];
            NSString *fileName = fileURL.lastPathComponent.length > 0
                ? fileURL.lastPathComponent : @"app.ipa";
            NSURL *destination = [directory URLByAppendingPathComponent:fileName];
            NSError *error = nil;
            if (![[NSFileManager defaultManager] copyItemAtURL:fileURL
                                                         toURL:destination
                                                         error:&error]) {
                continue;
            }
            NSNumber *size = nil;
            [destination getResourceValue:&size forKey:NSURLFileSizeKey error:NULL];
            NSMutableDictionary *job = [@{
                @"id": jobID,
                @"bundleIdentifier": LCNPSBHashID(@"sb.local.", destination.path),
                @"appName": [fileName stringByDeletingPathExtension],
                @"version": @"",
                @"urlString": @"",
                @"totalBytes": size ?: @0,
                @"fileName": fileName,
                @"isAPK": @NO,
                @"sourceName": @"本地文件",
                @"isLocalFile": @YES,
                @"state": @"completed",
                @"dispatchState": @"deferred",
                @"createdAt": @([NSDate date].timeIntervalSince1970),
                @"finishedAt": @([NSDate date].timeIntervalSince1970),
                @"segments": @[],
            } mutableCopy];
            if (batchID.length > 0) job[@"batchID"] = batchID;
            NSDictionary *info = LCNPSBInspectIPAFile(destination);
            if (info[@"bundleIdentifier"] != nil) {
                job[@"bundleIdentifier"] = info[@"bundleIdentifier"];
                job[@"realBundleIdentifier"] = info[@"bundleIdentifier"];
            }
            if (info[@"name"] != nil) job[@"appName"] = info[@"name"];
            if (info[@"version"] != nil) job[@"version"] = info[@"version"];
            if (info[@"build"] != nil) job[@"build"] = info[@"build"];
            if (info[@"iconData"] != nil) {
                NSURL *iconURL = [directory URLByAppendingPathComponent:@"icon.png"];
                [info[@"iconData"] writeToURL:iconURL atomically:YES];
                job[@"localIconPath"] = iconURL.path;
            }
            NSDictionary *enqueued =
                [[LCNPSBDownloadEngine sharedEngine] enqueueJob:job];
            if ([enqueued[@"id"] isEqualToString:jobID] ||
                [enqueued[@"state"] isEqualToString:@"completed"]) {
                if (![enqueued[@"id"] isEqualToString:jobID]) {
                    // 判重合并进还在等待/排队的旧任务：这次拷贝
                    // 的目录没人用，清掉不留残包。
                    [[NSFileManager defaultManager]
                        removeItemAtURL:directory error:NULL];
                }
                [self queueDispatchForJob:enqueued];
                queued++;
            } else {
                // 与下载中任务去重撞车：不派发未下完的旧任务，
                // 本地拷贝目录清掉，下载完成会走正常派发。
                [[NSFileManager defaultManager] removeItemAtURL:directory
                                                          error:NULL];
            }
        } @catch (NSException *exception) {
        } @finally {
            if (scoped) [fileURL stopAccessingSecurityScopedResource];
        }
    }
    return queued;
}

- (void)clearDispatching {
    _dispatching = NO;
    _dispatchingJobID = nil;
    _dispatchPreparingJobID = nil;
}

/// 只清自己那份派发占用：对账成功/改包失败的任务若不是
/// 当前 _dispatchingJobID（孤儿等待任务），不能把正在
/// 派发的另一份清掉放行并发派发。返回是否清了。
- (BOOL)clearDispatchingIfJobID:(NSString *)jobID {
    if (jobID.length == 0 ||
        ![_dispatchingJobID isEqualToString:jobID]) {
        return NO;
    }
    [self clearDispatching];
    return YES;
}
// 下载页删任务时调用：排队/改包/等待中的任务删掉后派发队列
// 不能卡死，后续安装继续派发。
- (void)noteJobDeleted:(NSString *)jobID {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self noteJobDeleted:jobID];
        });
        return;
    }
    if (jobID.length == 0) return;
    [self invalidateDispatchGenerationForJobID:jobID];
    [_dispatchQueue removeObject:jobID];
    [_dispatchPayloads removeObjectForKey:jobID];
    if ([_dispatchingJobID isEqualToString:jobID]) {
        [self clearDispatching];
        [self pumpDispatchQueue];
    }
}

- (void)queueDispatchForJob:(NSDictionary *)job {
    [self queueDispatchForJob:job manual:NO];
}

- (void)queueDispatchForJob:(NSDictionary *)job manual:(BOOL)manual {
    // 下载完成回调在下载引擎的后台队列上：藏桌面、切 key window、
    // 定时器全是主线程活，后台直接动 UIKit 会在转完圈交安装时闪退，
    // 定时器挂后台队列也没 runloop 永远不响。统一回主队列再派发。
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self queueDispatchForJob:job manual:manual];
        });
        return;
    }
    NSString *jobID = job[@"id"];
    if (jobID.length == 0) return;
    NSDictionary *current =
        [[LCNPSBDownloadEngine sharedEngine] jobWithID:jobID];
    if (current == nil ||
        ![current[@"state"] isEqualToString:@"completed"]) return;
    NSString *dispatch = current[@"dispatchState"];
    // 已交宿主等待确认的不能打回 deferred 重发：宿主可能
    // 正在装，重发会重复派发/装成第二份。已装完成功的
    // 自动回调也不重发（resume 已完成任务的回调会走到
    // 这里）；唯一例外是下载页导入包的「安装」按钮手动
    // 点按（manual 且本地文件）：用保留的原包再装一次，
    // 不用重新导入，仍走手动导入弹新装/覆盖/取消口径。
    if ([dispatch isEqualToString:@"waitingResult"]) {
        // 已交宿主不重发，但看门狗定时器可能已停（改包阶段/
        // 重启残留）：立刻对账一次并确保定时器在跑，不干等。
        [self checkPendingDispatches];
        return;
    }
    if ([dispatch isEqualToString:@"succeeded"] &&
        !(manual && LCNPSBBool(current[@"isLocalFile"], NO))) {
        return;
    }
    if ([dispatch isEqualToString:@"pausedDispatch"] && !manual &&
        !LCNPSBBool(current[@"dispatchResumeOnQueue"], NO)) {
        // 用户已暂停派发：自动恢复/下载完成回调不许擅自续派，
        // 点按催派发/全部更新/明确点更新才恢复。
        return;
    }
    if ([_dispatchQueue containsObject:jobID] ||
        [_dispatchingJobID isEqualToString:jobID]) {
        // 已在派发队列/正在派发：不改 dispatchManual，
        // 防批量/重复点击把自动派发改成手动绕过防降级；
        // 也不刷新 queuedAt。只泵队列确保它继续走。
        [self pumpDispatchQueue];
        return;
    }
    [_dispatchQueue addObject:jobID];
    // queuedAt 区分本轮真排队与重启/旧版本残留的 deferred：
    // 前者队列丢失可恢复续派，后者不自动发送（可能是旧包，
    // 自动发会把已装新版降级），只在下载页提示手动发送。
    // deferred 是等待安装不是安装中：清 dispatchStartedAt，
    // 进度不套安装百分比，真正派发时 dispatchJob 再记起算。
    [[LCNPSBDownloadEngine sharedEngine] updateJob:current
        values:@{@"dispatchState": @"deferred",
                 @"dispatchQueuedAt": @([NSDate date].timeIntervalSince1970),
                 @"dispatchManual": @(manual),
                 @"dispatchResumeOnQueue": @NO,
                 @"dispatchWasWaiting": @NO,
                 @"dispatchStartedAt": [NSNull null],
                 @"dispatchMessage": [NSNull null]}];
    [self pumpDispatchQueue];
}

- (void)recoverDeferredDispatches {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self recoverDeferredDispatches];
        });
        return;
    }
    NSMutableArray<NSDictionary *> *deferred = [NSMutableArray array];
    for (NSDictionary *job in
             [[LCNPSBDownloadEngine sharedEngine] jobsSnapshot]) {
        NSString *jobID = LCNPSBString(job[@"id"]) ?: @"";
        if (jobID.length == 0) continue;
        if (![job[@"state"] isEqualToString:@"completed"]) continue;
        NSString *dispatch = LCNPSBString(job[@"dispatchState"]);
        if (![dispatch isEqualToString:@"deferred"] &&
            ![dispatch isEqualToString:@"notDispatched"] &&
            dispatch != nil) {
            continue;
        }
        // 只收本轮真排过队的：无 dispatchQueuedAt 的旧残留
        // deferred/notDispatched 不自动派发，只在下载页提示
        // 手动发送（与 queueDispatch/dispatchText 口径一致）。
        if ([job[@"dispatchQueuedAt"] doubleValue] <= 0) continue;
        if ([_dispatchQueue containsObject:jobID] ||
            [_dispatchingJobID isEqualToString:jobID]) {
            continue;
        }
        [deferred addObject:job];
    }
    [deferred sortUsingComparator:
        ^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [@([a[@"dispatchQueuedAt"] doubleValue])
            compare:@([b[@"dispatchQueuedAt"] doubleValue])];
    }];
    for (NSDictionary *job in deferred) {
        [_dispatchQueue addObject:job[@"id"]];
    }
}

- (void)pumpDispatchQueue {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self pumpDispatchQueue];
        });
        return;
    }
    if (_dispatching) {
        // 派发占用中新任务只能 deferred 等待安装：确保对账
        // 看门狗在跑，占用卡死/装完能自愈放行，不永久堵。
        if (_dispatchTimer == nil) {
            _dispatchTimer = [NSTimer scheduledTimerWithTimeInterval:2.0
                                                              target:self
                                                            selector:@selector(checkPendingDispatches)
                                                            userInfo:nil repeats:YES];
        }
        return;
    }
    if (_dispatchQueue.count == 0) {
        // 队列丢了（重启/孤儿 waiting 占着对账）也把 deferred
        // 收回来：派发位空就泵，不等 waiting 全部收尾。
        [self recoverDeferredDispatches];
        if (_dispatchQueue.count == 0) return;
    }
    NSString *jobID = _dispatchQueue.firstObject;
    [_dispatchQueue removeObjectAtIndex:0];
    NSDictionary *job = [[LCNPSBDownloadEngine sharedEngine] jobWithID:jobID];
    if (job == nil ||
        ![job[@"state"] isEqualToString:@"completed"] ||
        [job[@"dispatchState"] isEqualToString:@"pausedDispatch"] ||
        [job[@"dispatchState"] isEqualToString:@"succeeded"]) {
        [self pumpDispatchQueue];
        return;
    }
    _dispatching = YES;
    _dispatchingJobID = jobID;
    // 派发前已装索引必须新鲜：空/过期/正在扫描就等一轮新
    // 扫描再派，防降级/baseline/fromVersion 全用新鲜名单，
    // 不拿旧名单把新版当旧版覆盖或认错目标。扫描在后台，
    // 主线程不扫目录；占用先占住防并发派发。
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    if (_installedGeneration == 0 || _installedScanning ||
        now - _installedScannedAt > 4.0) {
        _dispatchPreparingJobID = jobID;
        if (_dispatchTimer == nil) {
            _dispatchTimer = [NSTimer scheduledTimerWithTimeInterval:2.0
                                                              target:self
                                                            selector:@selector(checkPendingDispatches)
                                                            userInfo:nil repeats:YES];
        }
        __weak typeof(self) weakSelf = self;
        [self refreshInstalledWithCompletion:^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (strongSelf == nil) return;
            if ([strongSelf->_dispatchPreparingJobID
                    isEqualToString:jobID]) {
                strongSelf->_dispatchPreparingJobID = nil;
            }
            if (![strongSelf->_dispatchingJobID isEqualToString:jobID]) {
                [strongSelf pumpDispatchQueue];
                return;
            }
            NSDictionary *fresh =
                [[LCNPSBDownloadEngine sharedEngine] jobWithID:jobID];
            if (fresh == nil ||
                ![fresh[@"state"] isEqualToString:@"completed"] ||
                [fresh[@"dispatchState"]
                    isEqualToString:@"pausedDispatch"]) {
                [strongSelf clearDispatching];
                [strongSelf pumpDispatchQueue];
                return;
            }
            [strongSelf dispatchJob:fresh];
        }];
        return;
    }
    [self dispatchJob:job];
}

- (void)dispatchJob:(NSDictionary *)job {
    LCNPSBDownloadEngine *engine = [LCNPSBDownloadEngine sharedEngine];
    if (![job[@"state"] isEqualToString:@"completed"]) {
        [self clearDispatching];
        [self pumpDispatchQueue];
        return;
    }
    if (LCNPSBBool(job[@"isAPK"], NO)) {
        [engine updateJob:job values:@{
            @"dispatchState": @"failed",
            @"dispatchMessage": @"当前 LiveContainer 不支持 APK 安装",
        }];
        [self clearDispatching];
        [self pumpDispatchQueue];
        return;
    }
    NSURL *fileURL = [engine finalFileURLForJob:job];
    if (![[NSFileManager defaultManager] fileExistsAtPath:fileURL.path]) {
        [engine updateJob:job values:@{
            @"dispatchState": @"failed",
            @"dispatchMessage": @"安装包文件不见了，请重新下载",
        }];
        [self clearDispatching];
        [self pumpDispatchQueue];
        return;
    }
    NSString *sourceBundleID = job[@"bundleIdentifier"];
    NSString *realBundleID = job[@"realBundleIdentifier"];
    if (realBundleID.length > 0) {
        [self recordBundleIDAlias:sourceBundleID real:realBundleID];
    }
    // 把本地 IPA 文件 URL 发给 LC 自己的 InstallAppNotification
    // 安装入口（签名走 LC 本体），不再让 LC 重新下载。已装同包
    // （商店/源内更新）带 autoReplace=YES 原地替换，name/bundleID/
    // version/iconURL 一并带，LC 安装胶囊才认得出是哪个应用。
    // 更新前版本与是否更新先记进 job：装完靠它显式记最近更新，
    // 同版本重装/基线已是新版本时版本对账不会记。
    NSString *effectiveBundleID = realBundleID.length > 0
        ? realBundleID : sourceBundleID;
    // 原包名优先：更新入队时带的目标包名 > IPA 真实包名 > 源包名
    // 别名 > 同名。源/IPA 包名带后缀与已装原包名对不上时，靠目标
    // 包名认回原应用直接覆盖，不弹新装/覆盖选择。
    // 手动导入（下载页「导入安装」本地包）不静默覆盖：不认
    // 旧任务残留的覆盖目标、不改包名，原包交 LC，autoReplace
    // 关掉后同包已装由宿主在当前页弹「新装/覆盖/取消」选项，
    // 不藏桌面、不切 LC 原生界面。源/商店/链接下载仍静默覆盖。
    BOOL manualImport = LCNPSBBool(job[@"isLocalFile"], NO);
    NSString *targetBundleID = manualImport ? nil
        : LCNPSBString(job[@"targetBundleIdentifier"]);
    NSString *targetFolderName = manualImport ? nil
        : LCNPSBString(job[@"targetFolderName"]);
    // 身份确证：目标包名/IPA 真实包名/源包名别名同包精确匹配才算
    // 已装；同名匹配只许商店占位包名且同版本系（与更新候选同口径），
    // 同名不同包的应用绝不被当覆盖目标。
    NSArray<LCNPAppModel *> *exactCopies = nil;
    if (targetBundleID.length > 0) {
        exactCopies = _installedByBundleID[targetBundleID];
    }
    if (exactCopies.count == 0 && effectiveBundleID.length > 0 &&
        ![effectiveBundleID hasPrefix:@"sb."]) {
        exactCopies = _installedByBundleID[effectiveBundleID];
    }
    if (exactCopies.count == 0 && sourceBundleID.length > 0 &&
        ![sourceBundleID hasPrefix:@"sb."]) {
        exactCopies = _installedByBundleID[
            [self realBundleIDForSourceBundleID:sourceBundleID]];
    }
    LCNPAppModel *existing = nil;
    for (LCNPAppModel *copy in exactCopies ?: @[]) {
        // 带 targetFolderName 就按文件夹精确选那份拷贝：同包名
        // 多份时不拿最高版那份当覆盖目标，dispatchTargetAppPath/
        // 更新前版本/对账都认准这一份。文件夹对不上宁可 existing
        // 为 nil（overwrite 仍按 targetBundle 改包派发），也不
        // 认错另一份。
        if (targetFolderName.length > 0 &&
            ![copy.folderName isEqualToString:targetFolderName]) {
            continue;
        }
        if (existing == nil ||
            LCNPVersionIsNewer(copy.versionString, existing.versionString)) {
            existing = copy;
        }
    }
    if (existing == nil && targetFolderName.length == 0 &&
        (LCNPSBBool(job[@"isStoreApp"], NO) ||
         [sourceBundleID hasPrefix:@"sb.store."])) {
        NSInteger entryMajor = [self majorVersionOf:job[@"version"]];
        if (entryMajor >= 0) {
            for (LCNPAppModel *copy in
                 _installedByNameKey[LCNPSBNormalizedName(job[@"appName"])] ?: @[]) {
                NSInteger installedMajor =
                    [self majorVersionOf:copy.versionString];
                if (installedMajor < 0) continue;
                if (entryMajor != installedMajor &&
                    entryMajor != installedMajor + 1) continue;
                if (existing == nil ||
                    LCNPVersionIsNewer(copy.versionString,
                                       existing.versionString)) {
                    existing = copy;
                }
            }
        }
    }
    BOOL alreadyInstalled = existing != nil;
    // 强制 target（旧任务同口径）：job 带了覆盖目标就必须
    // 认准那份拷贝才许派发——目标文件夹已不在、或认出的
    // 拷贝包名与 target 对不上（退回源/IPA 包名认的别份），
    // 一律停派发报错，绝不改包硬发装成第二份。已装索引
    // 派发前已保证新鲜（pumpDispatchQueue 等重扫），认不到
    // 就是真认不到，不拿旧名单猜。
    if (targetBundleID.length > 0 || targetFolderName.length > 0) {
        BOOL targetMatches = existing != nil &&
            (targetFolderName.length == 0 ||
             [existing.folderName isEqualToString:targetFolderName]) &&
            (targetBundleID.length == 0 ||
             [existing.bundleId isEqualToString:targetBundleID] ||
             [existing.originalBundleId
                 isEqualToString:targetBundleID]);
        if (!targetMatches) {
            [engine updateJob:job values:@{
                @"dispatchState": @"failed",
                @"dispatchMessage":
                    @"没认准已装应用（目标已不在或对不上），已停止安装防装成第二份，请下拉刷新后重新更新",
            }];
            [self clearDispatching];
            LCNPSBPostChanged();
            [self pumpDispatchQueue];
            return;
        }
    }
    // 防降级只拦真降级：已装版本更高、或同版本已装 build
    // 更高（两边 build 都可比）才跳过报错。同版本/同 build
    // 按大哥口径真派发覆盖同包名直接更新，不假成功记最近
    // 更新。手动点「发送安装」是用户明确重装，不拦。
    if (!manualImport &&
        !LCNPSBBool(job[@"dispatchManual"], NO) && existing != nil &&
        LCNPSBString(job[@"version"]).length > 0 &&
        existing.versionString.length > 0) {
        NSComparisonResult byVersion = LCNPCompareVersions(
            existing.versionString, job[@"version"]);
        BOOL downgrade = byVersion == NSOrderedDescending;
        if (!downgrade && byVersion == NSOrderedSame &&
            [self isNumericBuild:existing.buildVersion] &&
            [self isNumericBuild:LCNPSBString(job[@"build"])] &&
            LCNPCompareVersions(existing.buildVersion,
                                job[@"build"]) == NSOrderedDescending) {
            downgrade = YES;
        }
        if (downgrade) {
            [engine updateJob:job values:@{
                @"dispatchState": @"failed",
                @"dispatchMessage": [NSString stringWithFormat:
                    @"已有更新版本 %@，已跳过旧安装包 %@",
                    existing.versionString, job[@"version"]],
            }];
            [self clearDispatching];
            LCNPSBPostChanged();
            [self pumpDispatchQueue];
            return;
        }
    }
    // 覆盖目标：入队带的目标原包名优先（已装名单旧/没认出时也按
    // 它改包派发，不装出第二个）；其次确证/商店同名认出的已装包名；
    // 下载页重发旧 job 上次已判更新的按其包名。
    NSString *overwriteBundleID = manualImport ? nil : targetBundleID;
    if (!manualImport && overwriteBundleID.length == 0 &&
        existing.originalBundleId.length > 0) {
        overwriteBundleID = existing.originalBundleId;
    }
    if (!manualImport && overwriteBundleID.length == 0 &&
        existing.bundleId.length > 0) {
        overwriteBundleID = existing.bundleId;
    }
    // 无论有没有 overwrite 目标都后台核 IPA 真实包名：有目标
    // 改回原包名；无目标也核，真实包名对上已装拷贝就认那份
    // 覆盖，防无 target 任务装成第二份。解析不了报错不派发。
    BOOL needsRewrite = YES;
    // 源/商店/链接派发 autoReplace=YES 静默覆盖；手动导入
    // 例外 autoReplace=NO 弹宿主选项。实际 payload 在
    // postDispatchForJob 按 isLocalFile 定，这里只留口径说明。
    // 派发前基线：同名/同包已装文件夹集合。宿主替换常先把新包
    // 解到新文件夹再删旧的，对账靠基线认「新出现的拷贝」：
    // 包名对上目标=替换完成（文件夹变了也算成功，不卡 92%），
    // 包名对不上=装成第二份立刻判失败。
    NSMutableArray<NSString *> *baselineFolders = [NSMutableArray array];
    // 手动导入多份同包时用户可覆盖任意一份：逐份记派发前
    // 文件时刻，选后哪份被宿主落位都能认出已选安装（只记
    // 最高版那份会漏掉覆盖别份，回桌面看进度就晚了）。
    NSMutableDictionary<NSString *, NSNumber *> *baselineFolderMtimes =
        [NSMutableDictionary dictionary];
    NSString *baselineVersion = existing.versionString ?: @"";
    for (LCNPAppModel *copy in [self installedCopiesUnsorted]) {
        BOOL sameBundle =
            (copy.bundleId.length > 0 &&
             ([copy.bundleId isEqualToString:targetBundleID ?: @""] ||
              [copy.bundleId isEqualToString:effectiveBundleID ?: @""] ||
              [copy.bundleId isEqualToString:sourceBundleID ?: @""] ||
              [copy.bundleId isEqualToString:overwriteBundleID ?: @""])) ||
            (copy.originalBundleId.length > 0 &&
             ([copy.originalBundleId
                  isEqualToString:targetBundleID ?: @""] ||
              [copy.originalBundleId
                  isEqualToString:effectiveBundleID ?: @""] ||
              [copy.originalBundleId
                  isEqualToString:overwriteBundleID ?: @""]));
        BOOL sameName = [LCNPSBLooseNameKey(copy.displayName)
            isEqualToString:LCNPSBLooseNameKey(job[@"appName"])];
        if ((sameBundle || sameName) && copy.folderName.length > 0 &&
            ![baselineFolders containsObject:copy.folderName]) {
            [baselineFolders addObject:copy.folderName];
            if (baselineVersion.length == 0 &&
                copy.versionString.length > 0) {
                baselineVersion = copy.versionString;
            }
        }
        if (manualImport && sameBundle && copy.folderName.length > 0 &&
            copy.appURL.path.length > 0 &&
            baselineFolderMtimes[copy.folderName] == nil) {
            NSTimeInterval copyMtime = 0;
            NSFileManager *fm = [NSFileManager defaultManager];
            for (NSString *path in @[
                     copy.appURL.path,
                     [copy.appURL.path
                         stringByAppendingPathComponent:@"LCAppInfo.plist"],
                     [copy.appURL.path
                         stringByAppendingPathComponent:@"Info.plist"]]) {
                NSDate *modified = [fm attributesOfItemAtPath:path
                                                        error:NULL]
                    [NSFileModificationDate];
                if (modified != nil) {
                    copyMtime = MAX(copyMtime,
                                    modified.timeIntervalSince1970);
                }
            }
            baselineFolderMtimes[copy.folderName] = @(copyMtime);
        }
    }
    // 原地覆盖文件证据基线：目标目录/LCAppInfo 修改时刻与
    // installationDate，装完同版本靠它们变化+静默期判成功。
    NSTimeInterval targetMtime = 0;
    if (existing.appURL.path.length > 0) {
        NSFileManager *fm = [NSFileManager defaultManager];
        for (NSString *path in @[
                 existing.appURL.path,
                 [existing.appURL.path
                     stringByAppendingPathComponent:@"LCAppInfo.plist"],
                 [existing.appURL.path
                     stringByAppendingPathComponent:@"Info.plist"]]) {
            NSDate *modified = [fm attributesOfItemAtPath:path
                                                    error:NULL]
                [NSFileModificationDate];
            if (modified != nil) {
                targetMtime = MAX(targetMtime,
                                  modified.timeIntervalSince1970);
            }
        }
    }
    [engine updateJob:job values:@{
        @"dispatchBaselineFolders": baselineFolders,
        @"dispatchBaselineFolderMtimes": baselineFolderMtimes,
        @"dispatchState": @"waitingResult",
        @"dispatchStartedAt": @([NSDate date].timeIntervalSince1970),
        @"dispatchMessage": [NSNull null],
        // 无 target 但基线里已有同名/同包拷贝也是实际更新，
        // 装完要记最近更新。
        // 手动导入选覆盖还是新装由用户在宿主选项里定，派发时
        // 不预判更新；装完按落位文件夹是否基线内旧拷贝记账。
        @"dispatchWasUpdate": @(manualImport ? NO
                                : (alreadyInstalled ||
                                   targetBundleID.length > 0 ||
                                   baselineFolders.count > 0)),
        @"dispatchManualPrompt": @NO,
        @"dispatchManualPromptReturnedToDesktop": @NO,
        @"dispatchManualPromptSeenAt": @0,
        @"dispatchManualPromptGoneAt": @0,
        @"dispatchManualPromptRelocatingAt": @0,
        // 手动导入清掉旧覆盖目标（防对账按旧目标判第二份），
        // 目标文件夹记同包最高版那份作覆盖落位参照；多份时
        // 用户覆盖别份靠新鲜 installationDate 认成功。
        @"targetBundleIdentifier": manualImport
            ? (id)[NSNull null]
            : (id)(targetBundleID ?: [NSNull null]),
        // 非手动也写认准的那份文件夹：商店更新静默覆盖时
        // 按它精确匹配宿主弹窗的覆盖动作，同包多份不认错。
        @"targetFolderName": manualImport
            ? (id)(existing.folderName ?: [NSNull null])
            : (id)(existing.folderName ?: targetFolderName
                       ?: [NSNull null]),
        @"dispatchSilentPromptSeenAt": @0,
        @"dispatchSilentPromptGoneAt": @0,
        @"dispatchSilentPromptHandledAt": @0,
        @"dispatchSilentPromptMismatchAt": @0,
        @"dispatchFromVersion": baselineVersion,
        @"dispatchFromBuild": existing.buildVersion ?: @"",
        @"dispatchBaselineTargetMtime": @(targetMtime),
        @"dispatchBaselineInstallDate":
            @(existing.installationDate.timeIntervalSince1970),
        @"dispatchRevealed": @NO,
        @"dispatchResentCount": @0,
        @"dispatchLastResentAt": @0,
        @"dispatchHostActive": @NO,
        @"dispatchLastHostActivityAt": @0,
        @"dispatchNewFolderSeenAt": @0,
        @"dispatchNewFolderName": [NSNull null],
        @"dispatchDuplicateSeenAt": @0,
        @"dispatchDuplicateFolder": [NSNull null],
        @"dispatchTargetAppPath": existing.appURL.path ?: @"",
        @"dispatchRewriting": @(needsRewrite),
        @"dispatchWasWaiting": @NO,
    }];
    {
        // 后台核包/改包：有目标改回原包名；无目标先流式核
        // IPA 真实包名，真实包名对上已装拷贝就认那份覆盖
        // （补 target/from/baseline），同名已装包名不同也改
        // 回那份原包名，绝不拿原包装出第二个。核/改失败宁可
        // 报错重试。文件活不占主线程，商店页保持静默装。
        NSString *jobID = job[@"id"];
        // 本轮派发令牌：后台改包/回调全程捕获，暂停恢复或
        // 失败重试后旧轮令牌作废，旧回调不得重复派发。
        NSUInteger generation =
            [self beginDispatchGenerationForJobID:jobID];
        NSDictionary *byBundleSnapshot = _installedByBundleID ?: @{};
        NSDictionary *byNameSnapshot = _installedByNameKey ?: @{};
        NSString *jobName = LCNPSBString(job[@"appName"]) ?: @"";
        [_dispatchTimer invalidate];
        _dispatchTimer = [NSTimer scheduledTimerWithTimeInterval:2.0
                                                          target:self
                                                        selector:@selector(checkPendingDispatches)
                                                        userInfo:nil repeats:YES];
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSDictionary *info = LCNPSBInspectIPAFile(fileURL);
            NSString *ipaBundleID =
                LCNPSBString(info[@"bundleIdentifier"]);
            NSString *resolvedOverwrite = overwriteBundleID;
            LCNPAppModel *resolvedExisting = nil;
            NSURL *installURL = nil;
            // 无 target 旧任务认不准标记：同包名多份/同名多份
            // 时认不出覆盖哪一份，停派发不装第二份（见回调）。
            BOOL targetAmbiguous = NO;
            // 手动导入同包已装才需宿主弹选项：核包后按真实
            // 包名查已装索引（含原包名挂载），回调里记标记，
            // 派发时据此等用户在当前页选项里选新装/覆盖/取消。
            BOOL manualPrompt = manualImport &&
                ipaBundleID.length > 0 &&
                [byBundleSnapshot[ipaBundleID] count] > 0;
            if (ipaBundleID.length > 0) {
                if (manualImport) {
                    // 原包原样交宿主：不改包名、不认同名覆盖，
                    // 同包冲突由宿主选项决定新装/覆盖/取消。
                    installURL = fileURL;
                    resolvedOverwrite = ipaBundleID;
                } else if (resolvedOverwrite.length == 0) {
                    // 无目标：真实包名已装拷贝优先，其次同名
                    // 已装（包名带后缀的改版包覆盖原应用）。
                    // 多份一律认不准：旧口径挑最高版那份覆盖，
                    // 同包名抖多/果多会覆盖错份或装出第二份。
                    NSArray<LCNPAppModel *> *copies =
                        byBundleSnapshot[ipaBundleID] ?: @[];
                    // 同一拷贝按原包名索引可能重复挂，文件夹去重。
                    NSMutableSet<NSString *> *seenFolders =
                        [NSMutableSet set];
                    NSMutableArray<LCNPAppModel *> *uniqueCopies =
                        [NSMutableArray array];
                    for (LCNPAppModel *copy in copies) {
                        NSString *folder = copy.folderName ?: @"";
                        if (folder.length > 0 &&
                            [seenFolders containsObject:folder]) {
                            continue;
                        }
                        if (folder.length > 0) {
                            [seenFolders addObject:folder];
                        }
                        [uniqueCopies addObject:copy];
                    }
                    if (uniqueCopies.count == 1) {
                        resolvedExisting = uniqueCopies.firstObject;
                    } else if (uniqueCopies.count > 1) {
                        targetAmbiguous = YES;
                    }
                    if (resolvedExisting == nil && !targetAmbiguous) {
                        NSMutableSet<NSString *> *nameFolders =
                            [NSMutableSet set];
                        NSMutableArray<LCNPAppModel *> *sameName =
                            [NSMutableArray array];
                        // 只认规范名同名桶：宽松别名桶拼音撞车
                        // 会把无关应用认成覆盖目标，更危险。
                        NSArray *nameBucket = byNameSnapshot[
                            LCNPSBNormalizedName(jobName)] ?: @[];
                        {
                            for (LCNPAppModel *copy in nameBucket) {
                                NSString *folder =
                                    copy.folderName ?: @"";
                                if (folder.length > 0 &&
                                    [nameFolders
                                        containsObject:folder]) {
                                    continue;
                                }
                                if (folder.length > 0) {
                                    [nameFolders addObject:folder];
                                }
                                [sameName addObject:copy];
                            }
                        }
                        if (sameName.count == 1) {
                            resolvedExisting = sameName.firstObject;
                        } else if (sameName.count > 1) {
                            targetAmbiguous = YES;
                        }
                    }
                    if (resolvedExisting != nil) {
                        resolvedOverwrite =
                            resolvedExisting.originalBundleId.length > 0
                                ? resolvedExisting.originalBundleId
                                : resolvedExisting.bundleId;
                    }
                }
                if (targetAmbiguous) {
                    installURL = nil;
                } else if (resolvedOverwrite.length > 0) {
                    installURL = LCNPSBRewriteIPABundleID(
                        fileURL, resolvedOverwrite, generation);
                } else {
                    // 真新装：真实包名/同名都无已装拷贝，
                    // 原文件派发。
                    installURL = fileURL;
                    resolvedOverwrite = ipaBundleID;
                }
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (strongSelf == nil) return;
                NSDictionary *current =
                    [[LCNPSBDownloadEngine sharedEngine] jobWithID:jobID];
                if (![strongSelf dispatchGeneration:generation
                                   isCurrentForJobID:jobID]) {
                    // 旧轮回调（暂停恢复/失败重试后新一轮已开工，
                    // 或已暂停/取消/判失败作废）：绝不重复派发，
                    // 只删自己那份带代次的改包文件，不清新一轮
                    // 占用、不泵队列。原下载包不删。
                    if (installURL != nil &&
                        ![installURL.path isEqualToString:fileURL.path]) {
                        [[NSFileManager defaultManager]
                            removeItemAtURL:installURL error:NULL];
                    }
                    return;
                }
                if (current == nil ||
                    ![current[@"dispatchState"]
                        isEqualToString:@"waitingResult"] ||
                    !LCNPSBBool(current[@"dispatchRewriting"], NO)) {
                    // 任务已被删：改包是孤儿文件直接删；暂停/
                    // 已派发过（rewriting 已清）：不重复派发，
                    // 改包留给恢复/终局清理（终局前不删）。
                    if (current == nil && installURL != nil &&
                        ![installURL.path isEqualToString:fileURL.path]) {
                        [[NSFileManager defaultManager]
                            removeItemAtURL:installURL error:NULL];
                    }
                    if ([strongSelf->_dispatchingJobID isEqualToString:jobID] &&
                        ![current[@"dispatchState"]
                            isEqualToString:@"waitingResult"]) {
                        [strongSelf clearDispatching];
                        [strongSelf pumpDispatchQueue];
                    }
                    return;
                }
                if (installURL == nil || ipaBundleID.length == 0) {
                    [strongSelf
                        invalidateDispatchGenerationForJobID:jobID];
                    [[LCNPSBDownloadEngine sharedEngine] updateJob:current
                        values:@{
                            @"dispatchState": @"failed",
                            @"dispatchMessage": targetAmbiguous
                                ? @"没认准已装应用（同包名/同名有多份），已停止安装防装成第二份，请到源页对准那份重新更新"
                                : @"安装包包名解析/改包失败，已停止安装防装成第二份，点重试可重新发送安装",
                        }];
                    [strongSelf clearDispatchingIfJobID:jobID];
                    LCNPSBPostChanged();
                    [strongSelf pumpDispatchQueue];
                    return;
                }
                // 无目标时核包认出的已装拷贝补进 job：对账/
                // 最近更新/防降级都认准这份。
                NSMutableDictionary *values =
                    [NSMutableDictionary dictionary];
                values[@"realBundleIdentifier"] = ipaBundleID;
                values[@"dispatchManualPrompt"] = @(manualPrompt);
                if (resolvedExisting != nil &&
                    LCNPSBString(current[@"targetBundleIdentifier"])
                        .length == 0) {
                    values[@"targetBundleIdentifier"] =
                        resolvedOverwrite;
                    if (resolvedExisting.folderName.length > 0) {
                        values[@"targetFolderName"] =
                            resolvedExisting.folderName;
                    }
                    values[@"dispatchWasUpdate"] = @YES;
                    if (LCNPSBString(current[@"dispatchFromVersion"])
                            .length == 0) {
                        values[@"dispatchFromVersion"] =
                            resolvedExisting.versionString ?: @"";
                    }
                    values[@"dispatchTargetAppPath"] =
                        resolvedExisting.appURL.path ?: @"";
                    NSMutableArray *baseline =
                        [[current[@"dispatchBaselineFolders"]
                            isKindOfClass:[NSArray class]]
                            ? current[@"dispatchBaselineFolders"] : @[]
                            mutableCopy];
                    if (resolvedExisting.folderName.length > 0 &&
                        ![baseline containsObject:
                            resolvedExisting.folderName]) {
                        [baseline addObject:resolvedExisting.folderName];
                        values[@"dispatchBaselineFolders"] = baseline;
                    }
                    // 核包后防降级复核：认出的已装比包新就不派。
                    if (!LCNPSBBool(current[@"dispatchManual"], NO) &&
                        LCNPSBString(current[@"version"]).length > 0 &&
                        LCNPVersionIsNewer(
                            resolvedExisting.versionString,
                            current[@"version"])) {
                        [[LCNPSBDownloadEngine sharedEngine]
                            updateJob:current values:@{
                                @"dispatchState": @"failed",
                                @"dispatchMessage": [NSString
                                    stringWithFormat:
                                        @"已有更新版本 %@，已跳过旧安装包 %@",
                                        resolvedExisting.versionString,
                                        current[@"version"]],
                            }];
                        [strongSelf clearDispatchingIfJobID:jobID];
                        LCNPSBPostChanged();
                        [strongSelf pumpDispatchQueue];
                        return;
                    }
                }
                [[LCNPSBDownloadEngine sharedEngine] updateJob:current
                                                        values:values];
                NSDictionary *refreshed =
                    [[LCNPSBDownloadEngine sharedEngine] jobWithID:jobID]
                        ?: current;
                [strongSelf postDispatchForJob:refreshed
                                   installURL:installURL
                              payloadBundleID:resolvedOverwrite
                             effectiveBundleID:ipaBundleID];
            });
        });
        return;
    }
}

- (void)postDispatchForJob:(NSDictionary *)job
               installURL:(NSURL *)installURL
          payloadBundleID:(NSString *)payloadBundleID
         effectiveBundleID:(NSString *)effectiveBundleID {
    LCNPSBDownloadEngine *engine = [LCNPSBDownloadEngine sharedEngine];
    // 派发时刻从真正发通知算起，改包耗时不算进看门狗。
    [engine updateJob:job values:@{
        @"dispatchStartedAt": @([NSDate date].timeIntervalSince1970),
        @"dispatchFilePath": installURL.path ?: @"",
        @"dispatchRewriting": @NO,
        @"dispatchRevealed": @NO,
        @"dispatchResentCount": @0,
        @"dispatchLastResentAt": @0,
        @"dispatchHostActive": @NO,
        @"dispatchLastHostActivityAt": @0,
        @"dispatchManualPromptReturnedToDesktop": @NO,
        @"dispatchSilentPromptSeenAt": @0,
        @"dispatchSilentPromptGoneAt": @0,
        @"dispatchSilentPromptHandledAt": @0,
        @"dispatchSilentPromptMismatchAt": @0,
    }];
    // 源/商店/链接静默覆盖 autoReplace=YES；手动导入本地包
    // autoReplace=NO，同包已装时宿主弹新装/覆盖/取消选项。
    BOOL manualImport = LCNPSBBool(job[@"isLocalFile"], NO);
    BOOL autoReplace = !manualImport;
    NSMutableDictionary *payload = [@{
        @"url": installURL,
        @"autoReplace": @(autoReplace),
    } mutableCopy];
    if (LCNPSBString(job[@"appName"]).length > 0) {
        payload[@"name"] = job[@"appName"];
    }
    NSString *bundleIDForPayload = payloadBundleID.length > 0
        ? payloadBundleID : effectiveBundleID;
    if (bundleIDForPayload.length > 0 &&
        ![bundleIDForPayload hasPrefix:@"sb."]) {
        payload[@"bundleID"] = bundleIDForPayload;
    }
    if (LCNPSBString(job[@"version"]).length > 0) {
        payload[@"version"] = job[@"version"];
    }
    // 覆盖目标文件夹一并带上：宿主 3.8.0 只读 url 不认它，
    // 但插件自己的弹窗盯守/看门狗重发靠它精确认覆盖动作，
    // 宿主以后支持时也能直接静默覆盖。
    if (LCNPSBString(job[@"targetFolderName"]).length > 0) {
        payload[@"targetFolderName"] = job[@"targetFolderName"];
    }
    NSURL *iconURL = [NSURL URLWithString:
        LCNPSBString(job[@"iconURL"]) ?: @""];
    if (iconURL.host.length > 0) payload[@"iconURL"] = iconURL;
    // payload 留一份给看门狗：原地派发若完全没被宿主接住（无任何
    // 宿主活动），超时在当前页重发同一份，不让安装无声丢掉。
    if (job[@"id"] != nil) _dispatchPayloads[job[@"id"]] = [payload copy];
    // 不藏桌面/不跳 LC 原生界面：源下载页导入安装留在
    // 当前页，宿主选项框必须在当前页弹选新装/覆盖/终止，
    // 不能跳去原版 LC 弹窗。派发前夺回 key window 并盯守：
    // 宿主弹窗若挂到原生窗口，盯守把它搬回当前插件页重弹
    // （见 manualPromptWatcherTick）；选新装/覆盖回桌面，
    // 选终止安装留在当前页面。
    // 同包预判没认出时也盯，防弹窗无人搬走跳原版。
    if (manualImport) {
        [[LCNPDesktopManager sharedManager] reclaimKeyWindow];
        [self startManualPromptWatcherIfNeeded];
    } else {
        // 商店/源更新静默覆盖：宿主 3.8.0 不认 autoReplace，
        // 同包已装仍弹新装/覆盖选择并把界面带回 LC 原版。
        // 派发前夺回插件 key 窗口保住商店页，并启动同一套
        // 弹窗盯守：认到同包弹窗后按 targetFolderName 精确
        // 触发覆盖动作，不让用户选、不跳原版界面。
        [[LCNPDesktopManager sharedManager] reclaimKeyWindow];
        [self startManualPromptWatcherIfNeeded];
    }
    [[NSNotificationCenter defaultCenter]
        postNotificationName:@"InstallAppNotification"
                      object:payload];
    [_dispatchTimer invalidate];
    _dispatchTimer = [NSTimer scheduledTimerWithTimeInterval:2.0
                                                      target:self
                                                    selector:@selector(checkPendingDispatches)
                                                    userInfo:nil repeats:YES];
}

/// 宿主活动只认与本任务相关的文件：目标应用目录及其
/// Info/LCAppInfo（mtime 须新于派发基线，残留旧 mtime
/// 不算）、基线外新出现的同包/同名拷贝目录。不看共享
/// 临时 Payload——那是所有安装共用的目录，上一份残留/
/// 别的应用触碰的 mtime 认不出是谁的，拿它当活动会误判
/// 宿主已接住本任务（或反过来拖住重发/超时）。也不看
/// Applications/Downloads 等无关目录 mtime。主线程只
/// stat 几个路径，不扫目录（新拷贝从已装索引查表）。
- (NSTimeInterval)dispatchLastHostActivityForJob:(NSDictionary *)job {
    NSTimeInterval latest =
        [job[@"dispatchLastHostActivityAt"] doubleValue];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    NSMutableArray<NSString *> *targetPaths = [NSMutableArray array];
    NSString *targetPath = LCNPSBString(job[@"dispatchTargetAppPath"]);
    if (targetPath.length > 0) {
        [targetPaths addObject:targetPath];
        [targetPaths addObject:[targetPath
            stringByAppendingPathComponent:@"LCAppInfo.plist"]];
        [targetPaths addObject:[targetPath
            stringByAppendingPathComponent:@"Info.plist"]];
    }
    // 基线外新拷贝（替换落位/第二份）目录 mtime 是宿主接住
    // 的直接证据；基线内旧拷贝不算活动。
    NSArray *baseline = [job[@"dispatchBaselineFolders"]
        isKindOfClass:[NSArray class]]
        ? job[@"dispatchBaselineFolders"] : @[];
    NSString *targetBundleID =
        LCNPSBString(job[@"targetBundleIdentifier"]);
    NSString *realBundleID = LCNPSBString(job[@"realBundleIdentifier"]);
    for (LCNPAppModel *copy in [self installedCopiesUnsorted]) {
        if (copy.folderName.length == 0 ||
            [baseline containsObject:copy.folderName]) {
            continue;
        }
        BOOL related =
            (targetBundleID.length > 0 &&
             ([copy.bundleId isEqualToString:targetBundleID] ||
              [copy.originalBundleId isEqualToString:targetBundleID])) ||
            (realBundleID.length > 0 &&
             [copy.bundleId isEqualToString:realBundleID]) ||
            [LCNPSBLooseNameKey(copy.displayName)
                isEqualToString:LCNPSBLooseNameKey(job[@"appName"])];
        if (related && copy.appURL.path.length > 0) {
            [paths addObject:copy.appURL.path];
            [paths addObject:[copy.appURL.path
                stringByAppendingPathComponent:@"LCAppInfo.plist"]];
        }
    }
    for (NSString *path in paths) {
        NSDictionary *attrs = [fm attributesOfItemAtPath:path error:NULL];
        NSDate *modified = attrs[NSFileModificationDate];
        if (modified != nil) {
            latest = MAX(latest, modified.timeIntervalSince1970);
        }
    }
    // 目标目录只认派发后新变化：mtime 不比基线新就是残留，
    // 不能当宿主活动（与对账 fileChanged 同口径 +1 秒容差）。
    NSTimeInterval baselineMtime =
        [job[@"dispatchBaselineTargetMtime"] doubleValue];
    for (NSString *path in targetPaths) {
        NSDictionary *attrs = [fm attributesOfItemAtPath:path error:NULL];
        NSDate *modified = attrs[NSFileModificationDate];
        if (modified != nil &&
            modified.timeIntervalSince1970 > baselineMtime + 1.0) {
            latest = MAX(latest, modified.timeIntervalSince1970);
        }
    }
    // 手动导入选覆盖任意一份同包拷贝都算宿主已开始安装：
    // 基线内每份按各自派发前时刻比，选前没动过的旧拷贝
    // 不误报，选取消也不会有落位变化。选新装走上面的
    // 基线外新拷贝。认到活动后对账回桌面看安装进度。
    BOOL manualPrompt = LCNPSBBool(job[@"isLocalFile"], NO) &&
        LCNPSBBool(job[@"dispatchManualPrompt"], NO);
    NSDictionary *baselineFolderMtimes =
        [job[@"dispatchBaselineFolderMtimes"]
            isKindOfClass:[NSDictionary class]]
            ? job[@"dispatchBaselineFolderMtimes"] : @{};
    if (manualPrompt && baselineFolderMtimes.count > 0) {
        NSString *sourceBundleID =
            LCNPSBString(job[@"bundleIdentifier"]);
        for (LCNPAppModel *copy in [self installedCopiesUnsorted]) {
            NSNumber *folderBaseline =
                baselineFolderMtimes[copy.folderName ?: @""];
            if (![folderBaseline isKindOfClass:[NSNumber class]] ||
                copy.appURL.path.length == 0) {
                continue;
            }
            BOOL sameBundle =
                (realBundleID.length > 0 &&
                 ([copy.bundleId isEqualToString:realBundleID] ||
                  [copy.originalBundleId
                      isEqualToString:realBundleID])) ||
                (sourceBundleID.length > 0 &&
                 ([copy.bundleId isEqualToString:sourceBundleID] ||
                  [copy.originalBundleId
                      isEqualToString:sourceBundleID]));
            if (!sameBundle) continue;
            for (NSString *path in @[
                     copy.appURL.path,
                     [copy.appURL.path
                         stringByAppendingPathComponent:@"LCAppInfo.plist"],
                     [copy.appURL.path
                         stringByAppendingPathComponent:@"Info.plist"]]) {
                NSDate *modified = [fm attributesOfItemAtPath:path
                                                        error:NULL]
                    [NSFileModificationDate];
                if (modified != nil &&
                    modified.timeIntervalSince1970 >
                        folderBaseline.doubleValue + 1.0) {
                    latest = MAX(latest,
                                 modified.timeIntervalSince1970);
                }
            }
        }
    }
    return latest;
}

/// 改包文件用完即删（原下载包保留，下载页还能重发）。
- (void)removeDispatchFileForJob:(NSDictionary *)job {
    NSString *path = LCNPSBString(job[@"dispatchFilePath"]);
    if (path.length == 0) return;
    NSURL *original = [[LCNPSBDownloadEngine sharedEngine]
        finalFileURLForJob:job];
    if (![path isEqualToString:original.path]) {
        [[NSFileManager defaultManager] removeItemAtPath:path error:NULL];
    }
}

/// 宿主同包选项框：遍历各窗口呈现链/子 VC 找带
/// 「终止安装/安装为新」动作或相同包名文案的
/// UIAlertController。手动导入选终止后宿主不落位、也不
/// 回报，插件须自己认领终止动作（见盯守与对账兜底）。
- (UIAlertController *)manualPromptAlertController {
    NSMutableArray<UIViewController *> *stack = [NSMutableArray array];
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            if (window.rootViewController != nil) {
                [stack addObject:window.rootViewController];
            }
        }
    }
    NSMutableSet<UIViewController *> *visited = [NSMutableSet set];
    while (stack.count > 0) {
        UIViewController *vc = stack.lastObject;
        [stack removeLastObject];
        if (vc == nil || [visited containsObject:vc]) continue;
        [visited addObject:vc];
        if ([vc isKindOfClass:[UIAlertController class]]) {
            UIAlertController *alert = (UIAlertController *)vc;
            NSString *message = alert.message ?: @"";
            BOOL sameBundlePrompt =
                [message containsString:@"相同包名"] ||
                [message.lowercaseString containsString:@"same bundle"];
            BOOL hasPromptAction = NO;
            for (UIAlertAction *action in alert.actions) {
                NSString *title = action.title ?: @"";
                if ([title containsString:@"终止安装"] ||
                    [title containsString:@"安装为新"] ||
                    [title.lowercaseString
                        containsString:@"abort installation"] ||
                    [title.lowercaseString
                        containsString:@"install as new"]) {
                    hasPromptAction = YES;
                    break;
                }
            }
            if (sameBundlePrompt && hasPromptAction) return alert;
        }
        if (vc.presentedViewController != nil) {
            [stack addObject:vc.presentedViewController];
        }
        [stack addObjectsFromArray:vc.childViewControllers];
    }
    return nil;
}

/// 选项框是不是本任务那份：覆盖选项标题就是同包拷贝的
/// 文件夹名，须与派发前基线同包文件夹对上。宿主原生导入
/// 另一份包的选项框不能误认成本任务终止/消失。基线为空
/// （旧任务）才退回文案口径。
- (BOOL)alert:(UIAlertController *)alert
    matchesManualPromptJob:(NSDictionary *)job {
    if (alert == nil || job == nil) return NO;
    NSDictionary *baselineFolderMtimes =
        [job[@"dispatchBaselineFolderMtimes"]
            isKindOfClass:[NSDictionary class]]
            ? job[@"dispatchBaselineFolderMtimes"] : @{};
    if (baselineFolderMtimes.count == 0) return YES;
    for (UIAlertAction *action in alert.actions) {
        NSString *title = action.title ?: @"";
        if (baselineFolderMtimes[title] != nil) return YES;
    }
    return NO;
}

- (void)startManualPromptWatcherIfNeeded {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self startManualPromptWatcherIfNeeded];
        });
        return;
    }
    if (_manualPromptWatcherTimer != nil) return;
    _manualPromptWatcherTimer =
        [NSTimer timerWithTimeInterval:0.1
                                target:self
                              selector:@selector(manualPromptWatcherTick)
                              userInfo:nil
                               repeats:YES];
    _manualPromptWatcherTimer.tolerance = 0.02;
    [[NSRunLoop mainRunLoop] addTimer:_manualPromptWatcherTimer
                              forMode:NSRunLoopCommonModes];
}

- (void)stopManualPromptWatcher {
    [_manualPromptWatcherTimer invalidate];
    _manualPromptWatcherTimer = nil;
}

/// 用户在宿主选项框点了「终止安装」：宿主随即中止不落位，
/// 插件同步把本任务判已终止、放行队列，下载页/桌面立刻
/// 结束等待确认/安装中，不再看着像还在覆盖安装。原包保留，
/// 点安装图标可重新发送并再次弹选项。
- (void)noteManualPromptTerminatedForJobID:(NSString *)jobID {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self noteManualPromptTerminatedForJobID:jobID];
        });
        return;
    }
    if (jobID.length == 0) return;
    LCNPSBDownloadEngine *engine = [LCNPSBDownloadEngine sharedEngine];
    NSDictionary *job = [engine jobWithID:jobID];
    if (job == nil) return;
    NSString *dispatch = LCNPSBString(job[@"dispatchState"]) ?: @"";
    BOOL pausedWaiting =
        [dispatch isEqualToString:@"pausedDispatch"] &&
        LCNPSBBool(job[@"dispatchWasWaiting"], NO);
    if (!LCNPSBBool(job[@"isLocalFile"], NO) ||
        (![dispatch isEqualToString:@"waitingResult"] &&
         !pausedWaiting)) {
        return;
    }
    [self invalidateDispatchGenerationForJobID:jobID];
    [_dispatchPayloads removeObjectForKey:jobID];
    [_dispatchQueue removeObject:jobID];
    [self removeDispatchFileForJob:job];
    [engine updateJob:job values:@{
        @"dispatchState": @"failed",
        @"dispatchMessage": @"已终止安装，点安装可重新发送",
        @"dispatchWasWaiting": @NO,
        @"dispatchManualPromptGoneAt":
            @([NSDate date].timeIntervalSince1970),
    }];
    [self clearDispatchingIfJobID:jobID];
    [self stopManualPromptWatcher];
    [self refreshInstalled];
    LCNPSBPostChanged();
    [self pumpDispatchQueue];
}

/// 商店/源更新静默覆盖：认宿主同包弹窗并自动触发覆盖。
/// 精确口径：覆盖动作标题就是已装拷贝文件夹名，必须与
/// targetFolderName 一字不差；无 targetFolderName 时只认
/// 「目标包名.app」这一份。匹配不上/取不到 handler 时
/// 记 mismatch 并停盯守，弹窗原样留给用户选（回退），
/// 绝不默认选第一份、绝不卡死。隐藏应用同走此口径，
/// 不绕过任何验证：认不准就回退弹窗。
- (void)handleSilentPromptForJob:(NSDictionary *)job {
    LCNPSBDownloadEngine *engine = [LCNPSBDownloadEngine sharedEngine];
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    UIAlertController *alert = [self manualPromptAlertController];
    if (alert == nil) {
        if ([job[@"dispatchSilentPromptSeenAt"] doubleValue] > 0 &&
            [job[@"dispatchSilentPromptGoneAt"] doubleValue] <= 0) {
            [engine updateJob:job values:@{
                @"dispatchSilentPromptGoneAt": @(now),
            }];
            [self refreshInstalled];
        }
        return;
    }
    static const void *LCNPSilentPromptHandledKey =
        &LCNPSilentPromptHandledKey;
    if (objc_getAssociatedObject(alert, LCNPSilentPromptHandledKey) != nil) {
        return;
    }
    NSString *targetFolderName =
        LCNPSBString(job[@"targetFolderName"]) ?: @"";
    NSString *bundleID =
        LCNPSBString(job[@"targetBundleIdentifier"]) ?:
        (LCNPSBString(job[@"realBundleIdentifier"]) ?:
         LCNPSBString(job[@"bundleIdentifier"])) ?: @"";
    NSArray *baseline = [job[@"dispatchBaselineFolders"]
        isKindOfClass:[NSArray class]]
        ? job[@"dispatchBaselineFolders"] : @[];
    UIAlertAction *match = nil;
    BOOL plausible = NO;
    for (UIAlertAction *action in alert.actions) {
        NSString *title = action.title ?: @"";
        BOOL terminateOrNew =
            [title containsString:@"终止安装"] ||
            [title containsString:@"安装为新"] ||
            [title.lowercaseString containsString:@"abort installation"] ||
            [title.lowercaseString containsString:@"install as new"];
        if (terminateOrNew) continue;
        // 其余动作标题即同包拷贝文件夹名（覆盖选项）。
        if ([baseline containsObject:title] ||
            (bundleID.length > 0 &&
             [title hasPrefix:bundleID])) {
            plausible = YES;
        }
        if (targetFolderName.length > 0) {
            if ([title isEqualToString:targetFolderName]) match = action;
        } else if (bundleID.length > 0 &&
                   [title isEqualToString:
                       [bundleID stringByAppendingString:@".app"]]) {
            match = action;
        }
    }
    if (!plausible && match == nil) {
        // 不是本任务的弹窗（宿主原生导入等）：不碰、不记。
        return;
    }
    if ([job[@"dispatchSilentPromptSeenAt"] doubleValue] <= 0) {
        [engine updateJob:job values:@{
            @"dispatchSilentPromptSeenAt": @(now),
            @"dispatchSilentPromptGoneAt": @0,
        }];
    }
    id handler = nil;
    if (match != nil) {
        @try {
            handler = [match valueForKey:@"handler"];
        } @catch (NSException *exception) {
            handler = nil;
        }
    }
    if (match == nil || handler == nil) {
        // 认不准覆盖哪一份/取不到 handler：回退弹窗给
        // 用户选，停盯守防反复尝试；看门狗据 mismatch
        // 不盲重发、给满等待时间（见 checkPendingDispatches）。
        [engine updateJob:job values:@{
            @"dispatchSilentPromptMismatchAt": @(now),
        }];
        [self stopManualPromptWatcher];
        return;
    }
    objc_setAssociatedObject(alert, LCNPSilentPromptHandledKey,
                             LCNPSBString(job[@"id"]) ?: @"",
                             OBJC_ASSOCIATION_COPY_NONATOMIC);
    [engine updateJob:job values:@{
        @"dispatchSilentPromptHandledAt": @(now),
        @"dispatchHostActive": @YES,
    }];
    // 先藏弹窗再无动画关闭，最后触发宿主覆盖 handler：
    // 尽量不闪现、不跳 LC 原版界面，进度留在商店页。
    // 不 swizzle 呈现：全局拦截风险大，盯守+隐藏已够稳。
    alert.view.hidden = YES;
    void (^overwrite)(UIAlertAction *) =
        (void (^)(UIAlertAction *))handler;
    __weak typeof(self) weakSelf = self;
    void (^fire)(void) = ^{
        @try {
            overwrite(match);
        } @catch (NSException *exception) {
            // handler 异常不吞任务：对账/看门狗仍按宿主
            // 活动与超时收尾，不假成功。
        }
        [[LCNPDesktopManager sharedManager] reclaimKeyWindow];
        [weakSelf refreshInstalled];
    };
    if (alert.presentingViewController != nil) {
        [alert dismissViewControllerAnimated:NO completion:fire];
    } else {
        fire();
    }
    [self stopManualPromptWatcher];
}

/// 轻量盯守宿主选项框（0.1 秒）：手动导入等待选项时包装
/// 「终止安装」动作；无手动任务时处理商店/源更新静默覆盖。
- (void)manualPromptWatcherTick {
    LCNPSBDownloadEngine *engine = [LCNPSBDownloadEngine sharedEngine];
    NSDictionary *selected = nil;
    for (NSDictionary *job in [engine jobsSnapshot]) {
        NSString *dispatch = LCNPSBString(job[@"dispatchState"]) ?: @"";
        BOOL pausedWaiting =
            [dispatch isEqualToString:@"pausedDispatch"] &&
            LCNPSBBool(job[@"dispatchWasWaiting"], NO);
        // 只盯真会弹同包选项的导入：预判标记或派发基线里
        // 有同包拷贝。新装无冲突不盯，不误认宿主原生弹窗。
        NSDictionary *baselineMtimes =
            [job[@"dispatchBaselineFolderMtimes"]
                isKindOfClass:[NSDictionary class]]
                ? job[@"dispatchBaselineFolderMtimes"] : @{};
        if (!LCNPSBBool(job[@"isLocalFile"], NO) ||
            (!LCNPSBBool(job[@"dispatchManualPrompt"], NO) &&
             baselineMtimes.count == 0) ||
            LCNPSBBool(job[@"dispatchRewriting"], NO) ||
            (![dispatch isEqualToString:@"waitingResult"] &&
             !pausedWaiting)) {
            continue;
        }
        if ([LCNPSBString(job[@"id"]) isEqualToString:
                _dispatchingJobID ?: @""]) {
            selected = job;
            break;
        }
        if (selected == nil) selected = job;
    }
    if (selected == nil) {
        // 无手动导入等待选项时，同一盯守处理商店/源更新的
        // 静默覆盖：宿主同包弹窗一出现就按目标文件夹精确
        // 触发覆盖，不弹给用户选。已处理/已判不匹配回退
        // 弹窗的任务不再盯。
        NSDictionary *silent = nil;
        for (NSDictionary *job in [engine jobsSnapshot]) {
            if (LCNPSBBool(job[@"isLocalFile"], NO) ||
                LCNPSBBool(job[@"dispatchRewriting"], NO) ||
                ![LCNPSBString(job[@"dispatchState"])
                    isEqualToString:@"waitingResult"] ||
                [job[@"dispatchSilentPromptHandledAt"] doubleValue] > 0 ||
                [job[@"dispatchSilentPromptMismatchAt"] doubleValue] > 0) {
                continue;
            }
            if ([LCNPSBString(job[@"id"]) isEqualToString:
                    _dispatchingJobID ?: @""]) {
                silent = job;
                break;
            }
            if (silent == nil) silent = job;
        }
        if (silent == nil) {
            [self stopManualPromptWatcher];
            return;
        }
        [self handleSilentPromptForJob:silent];
        return;
    }
    NSString *jobID = LCNPSBString(selected[@"id"]) ?: @"";
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    NSTimeInterval seenAt =
        [selected[@"dispatchManualPromptSeenAt"] doubleValue];
    NSTimeInterval goneAt =
        [selected[@"dispatchManualPromptGoneAt"] doubleValue];
    UIAlertController *alert = [self manualPromptAlertController];
    BOOL matches = [self alert:alert matchesManualPromptJob:selected];
    if (alert == nil || !matches) {
        // 弹窗正从宿主窗口搬回当前页的间隙不算消失：
        // 不记 goneAt、不停盯守，防误判用户终止。
        NSTimeInterval relocatingAt =
            [selected[@"dispatchManualPromptRelocatingAt"] doubleValue];
        if (relocatingAt > 0 && now - relocatingAt < 10.0) return;
        if (seenAt > 0 && goneAt <= 0) {
            [engine updateJob:selected values:@{
                @"dispatchManualPromptGoneAt": @(now),
            }];
            // 选新装/覆盖的新文件夹要重扫才进索引：立刻扫
            // 一轮，宽限内认到落位活动就不判终止。
            [self refreshInstalled];
            [self stopManualPromptWatcher];
        }
        return;
    }
    if (seenAt <= 0 || goneAt > 0) {
        [engine updateJob:selected values:@{
            @"dispatchManualPromptSeenAt": @(now),
            @"dispatchManualPromptGoneAt": @0,
        }];
    }
    static const void *LCNPManualPromptWrappedKey =
        &LCNPManualPromptWrappedKey;
    if (objc_getAssociatedObject(alert, LCNPManualPromptWrappedKey) != nil) {
        return;
    }
    // 认领全部选项：先走宿主原 handler（新装/覆盖落位或
    // 终止中止）；选新装/覆盖立刻回插件桌面，选终止留在
    // 当前页面，不停原版 LC。
    // 任一 handler 取不到就整框不碰、回退原弹窗，绝不
    // 半包装把选择弄丢。
    NSMutableArray<NSDictionary *> *captured = [NSMutableArray array];
    @try {
        for (UIAlertAction *action in alert.actions) {
            id handler = [action valueForKey:@"handler"];
            if (handler == nil) return;
            NSString *title = action.title ?: @"";
            BOOL terminate =
                [title containsString:@"终止安装"] ||
                [title.lowercaseString
                    containsString:@"abort installation"];
            [captured addObject:@{
                @"action": action,
                @"handler": handler,
                @"title": title,
                @"style": @(action.style),
                @"terminate": @(terminate),
            }];
        }
    } @catch (NSException *exception) {
        return;
    }
    if (captured.count == 0) return;
    __weak typeof(self) weakSelf = self;
    void (^makeWrapped)(NSDictionary *,
                        void (^)(void (^)(UIAlertAction *))) =
        ^(NSDictionary *item,
          void (^setHandler)(void (^)(UIAlertAction *))) {
            void (^original)(UIAlertAction *) =
                (void (^)(UIAlertAction *))item[@"handler"];
            BOOL terminate = [item[@"terminate"] boolValue];
            void (^wrapped)(UIAlertAction *) =
                ^(UIAlertAction *tappedAction) {
                    original(tappedAction);
                    if (terminate) {
                        // 选终止安装：不回桌面，留在当前页面
                        // （下载页/源下载页），原包保留可重发。
                        // 只夺回插件 key 窗口防宿主把界面带去
                        // 原版 LC，不切桌面、不记已回桌面。
                        [weakSelf
                            noteManualPromptTerminatedForJobID:jobID];
                        [[LCNPDesktopManager sharedManager]
                            reclaimKeyWindow];
                        return;
                    }
                    // 选新装/覆盖：原逻辑，选完立刻回桌面
                    // 看图标安装进度。
                    NSDictionary *job =
                        [[LCNPSBDownloadEngine sharedEngine]
                            jobWithID:jobID];
                    if (job != nil) {
                        [[LCNPSBDownloadEngine sharedEngine]
                            updateJob:job values:@{
                                @"dispatchManualPromptReturnedToDesktop":
                                    @YES,
                            }];
                    }
                    [[LCNPDesktopManager sharedManager]
                        showDesktopForManualImportInstallProgress];
                };
            setHandler(wrapped);
        };
    UIViewController *presenter = [[LCNPDesktopManager sharedManager]
        installPromptPresentingViewController];
    BOOL onPluginPage = presenter != nil &&
        alert.view.window != nil &&
        alert.view.window == presenter.view.window;
    if (presenter == nil || onPluginPage) {
        // 已在当前插件页（或拿不到当前页回退原框）：原地
        // 包装全部选项，选新装/覆盖回桌面、选终止留本页。
        @try {
            for (NSDictionary *item in captured) {
                UIAlertAction *action = item[@"action"];
                makeWrapped(item,
                    ^(void (^wrapped)(UIAlertAction *)) {
                        [action setValue:wrapped forKey:@"handler"];
                    });
                if ([action valueForKey:@"handler"] == nil) return;
            }
        } @catch (NSException *exception) {
            return;
        }
        objc_setAssociatedObject(alert, LCNPManualPromptWrappedKey,
                                 jobID,
                                 OBJC_ASSOCIATION_COPY_NONATOMIC);
        return;
    }
    // 宿主弹窗挂在原版 LC 窗口：克隆一份同文案同选项，
    // 关掉宿主框后在当前插件页重弹。原 handler 逐个保留，
    // 选择语义不变，只改弹窗位置和选后落点。
    UIAlertController *clone = [UIAlertController
        alertControllerWithTitle:alert.title
                         message:alert.message
                  preferredStyle:alert.preferredStyle];
    for (NSDictionary *item in captured) {
        __block UIAlertAction *cloneAction = nil;
        makeWrapped(item, ^(void (^wrapped)(UIAlertAction *)) {
            cloneAction = [UIAlertAction
                actionWithTitle:item[@"title"]
                          style:[item[@"style"] integerValue]
                        handler:wrapped];
        });
        if (cloneAction == nil) return;
        [clone addAction:cloneAction];
    }
    if (alert.preferredAction != nil) {
        NSUInteger preferredIndex =
            [alert.actions indexOfObject:alert.preferredAction];
        if (preferredIndex != NSNotFound &&
            preferredIndex < clone.actions.count) {
            clone.preferredAction = clone.actions[preferredIndex];
        }
    }
    objc_setAssociatedObject(alert, LCNPManualPromptWrappedKey,
                             jobID,
                             OBJC_ASSOCIATION_COPY_NONATOMIC);
    objc_setAssociatedObject(clone, LCNPManualPromptWrappedKey,
                             jobID,
                             OBJC_ASSOCIATION_COPY_NONATOMIC);
    [engine updateJob:selected values:@{
        @"dispatchManualPromptRelocatingAt": @(now),
        @"dispatchManualPromptSeenAt": @(now),
        @"dispatchManualPromptGoneAt": @0,
    }];
    alert.view.hidden = YES;
    void (^presentClone)(void) = ^{
        UIViewController *top = [[LCNPDesktopManager sharedManager]
            installPromptPresentingViewController] ?: presenter;
        if (top.presentedViewController == nil) {
            [top presentViewController:clone animated:YES
                            completion:nil];
        }
    };
    if (alert.presentingViewController != nil) {
        [alert dismissViewControllerAnimated:NO completion:presentClone];
    } else {
        presentClone();
    }
}

- (void)checkPendingDispatches {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self checkPendingDispatches];
        });
        return;
    }
    LCNPSBDownloadEngine *engine = [LCNPSBDownloadEngine sharedEngine];
    // 派发占用卡死自愈：占用指向的任务已不存在/不在等待确认
    // （已失败/暂停/被删），清占用放行 deferred，不永久堵。
    if (_dispatching) {
        NSDictionary *occupying = _dispatchingJobID.length > 0
            ? [engine jobWithID:_dispatchingJobID] : nil;
        BOOL preparing = _dispatchPreparingJobID.length > 0 &&
            [_dispatchPreparingJobID isEqualToString:_dispatchingJobID] &&
            occupying != nil &&
            [occupying[@"state"] isEqualToString:@"completed"] &&
            ![occupying[@"dispatchState"]
                isEqualToString:@"pausedDispatch"];
        if (!preparing && (occupying == nil ||
            ![occupying[@"dispatchState"]
                isEqualToString:@"waitingResult"])) {
            [self clearDispatching];
        }
    }
    BOOL anyWaiting = NO;
    // 宿主选项框一轮只扫一次；是否本任务那份逐任务核对
    // 覆盖选项文件夹名，防误认宿主原生导入的另一份弹窗。
    UIAlertController *manualPromptAlert = nil;
    BOOL manualPromptAlertScanned = NO;
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    NSArray<NSDictionary *> *jobsSnapshot = [engine jobsSnapshot];
    for (NSDictionary *job in jobsSnapshot) {
        NSString *dispatch = LCNPSBString(job[@"dispatchState"]) ?: @"";
        BOOL pausedWaiting =
            [dispatch isEqualToString:@"pausedDispatch"] &&
            LCNPSBBool(job[@"dispatchWasWaiting"], NO);
        if (![dispatch isEqualToString:@"waitingResult"] &&
            !pausedWaiting) {
            continue;
        }
        anyWaiting = YES;
        NSString *jobID = LCNPSBString(job[@"id"]) ?: @"";
        NSString *bundleID = LCNPSBString(job[@"targetBundleIdentifier"]) ?:
            (LCNPSBString(job[@"realBundleIdentifier"]) ?:
             LCNPSBString(job[@"bundleIdentifier"]));
        NSString *targetBundleID =
            LCNPSBString(job[@"targetBundleIdentifier"]);
        NSString *targetFolderName =
            LCNPSBString(job[@"targetFolderName"]);
        NSString *targetVersion = LCNPSBString(job[@"version"]);
        NSString *fromVersion = LCNPSBString(job[@"dispatchFromVersion"]);
        NSTimeInterval started = [job[@"dispatchStartedAt"] doubleValue];
        if (started <= 0) {
            [engine updateJob:job values:@{
                @"dispatchStartedAt": @(now),
            }];
            continue;
        }
        NSTimeInterval elapsed = now - started;
        BOOL manualImport = LCNPSBBool(job[@"isLocalFile"], NO);
        // 手动导入同包冲突等用户在宿主选项里选新装/覆盖：
        // 对账与看门狗都按「用户抉择」口径，不按静默更新口径
        // 判第二份/盲重发/短超时。
        BOOL manualPrompt = manualImport &&
            LCNPSBBool(job[@"dispatchManualPrompt"], NO);
        BOOL rewriting = LCNPSBBool(job[@"dispatchRewriting"], NO);
        NSTimeInterval lastActivity =
            rewriting ? 0 : [self dispatchLastHostActivityForJob:job];
        BOOL hostActive = !rewriting && lastActivity > started - 2.0;
        NSTimeInterval idle = now - MAX(lastActivity, started);
        if (hostActive &&
            lastActivity >
                [job[@"dispatchLastHostActivityAt"] doubleValue] + 1.0) {
            [engine updateJob:job values:@{
                @"dispatchHostActive": @YES,
                @"dispatchLastHostActivityAt": @(lastActivity),
            }];
        }
        // 手动导入弹窗选新装/覆盖后宿主才开始落位：认到
        // 宿主活动就回桌面看图标安装进度，只跳一次。选
        // 取消无落位活动，不跳走；还没选时也不提前回桌面。
        if (manualPrompt && !pausedWaiting && hostActive &&
            !LCNPSBBool(
                job[@"dispatchManualPromptReturnedToDesktop"], NO)) {
            [engine updateJob:job values:@{
                @"dispatchManualPromptReturnedToDesktop": @YES,
            }];
            [[LCNPDesktopManager sharedManager]
                showDesktopForManualImportInstallProgress];
        }
        // 记宿主选项框出现/消失时刻：终止按钮已被盯守包装
        // 时点终止立刻收尾；包装失败才靠消失时刻+宽限兜底
        // 判取消，不再干等 5 分钟还显示安装中。框没被认出
        // （宿主换呈现方式）时不记，仍走 5 分钟兜底。
        // 暂停等待不记，恢复后重新认。
        NSInteger manualPromptVisible = -1;
        // 商店/源更新静默覆盖：弹窗待处理/已回退弹窗时
        // 看门狗不盲重发（见 shouldResend），重启残留的
        // 等待任务也重新盯住弹窗自动覆盖。
        BOOL silentPrompt = !manualImport && !rewriting &&
            [job[@"dispatchSilentPromptHandledAt"] doubleValue] <= 0;
        NSInteger silentPromptVisible = -1;
        if (silentPrompt &&
            [job[@"dispatchSilentPromptMismatchAt"] doubleValue] <= 0) {
            [self startManualPromptWatcherIfNeeded];
        }
        if (silentPrompt && !pausedWaiting) {
            if (!manualPromptAlertScanned) {
                manualPromptAlert = [self manualPromptAlertController];
                manualPromptAlertScanned = YES;
            }
            silentPromptVisible = manualPromptAlert != nil ? 1 : 0;
            // 回退弹窗后盯守已停：消失时刻在这里记，供
            // 用户终止判定（见下方 mismatch 超时口径）。
            if (silentPromptVisible == 0 &&
                [job[@"dispatchSilentPromptSeenAt"] doubleValue] > 0 &&
                [job[@"dispatchSilentPromptGoneAt"] doubleValue] <= 0 &&
                [job[@"dispatchSilentPromptMismatchAt"] doubleValue] > 0) {
                [engine updateJob:job values:@{
                    @"dispatchSilentPromptGoneAt": @(now),
                }];
                [self refreshInstalled];
            }
        }
        if (manualPrompt && !rewriting &&
            [job[@"dispatchManualPromptGoneAt"] doubleValue] <= 0) {
            // 重启残留/暂停恢复的等待任务也重新盯住选项框；
            // 框已消失（已选新装/覆盖落位中）不再重启盯守。
            [self startManualPromptWatcherIfNeeded];
        }
        if (manualPrompt && !pausedWaiting && !rewriting) {
            if (!manualPromptAlertScanned) {
                manualPromptAlert = [self manualPromptAlertController];
                manualPromptAlertScanned = YES;
            }
            manualPromptVisible =
                [self alert:manualPromptAlert
                    matchesManualPromptJob:job] ? 1 : 0;
            NSTimeInterval seenAt =
                [job[@"dispatchManualPromptSeenAt"] doubleValue];
            NSTimeInterval goneAt =
                [job[@"dispatchManualPromptGoneAt"] doubleValue];
            if (manualPromptVisible == 1 && (seenAt <= 0 || goneAt > 0)) {
                [engine updateJob:job values:@{
                    @"dispatchManualPromptSeenAt": @(now),
                    @"dispatchManualPromptGoneAt": @0,
                }];
            } else if (manualPromptVisible == 0 && seenAt > 0 &&
                       goneAt <= 0 &&
                       now - [job[@"dispatchManualPromptRelocatingAt"]
                                  doubleValue] >= 10.0) {
                [engine updateJob:job values:@{
                    @"dispatchManualPromptGoneAt": @(now),
                }];
                // 选新装/覆盖的新文件夹要重扫才进索引：立刻
                // 扫一轮，宽限内认到落位活动就不判取消。
                [self refreshInstalled];
            }
        }
        NSArray *baseline = [job[@"dispatchBaselineFolders"]
            isKindOfClass:[NSArray class]]
            ? job[@"dispatchBaselineFolders"] : @[];
        BOOL hasBaseline =
            [job[@"dispatchBaselineFolders"] isKindOfClass:[NSArray class]];
        // 候选拷贝并集：目标/真实包名索引 + 同名索引。签名改
        // 包名时原包名存 LCOrignalBundleIdentifier，索引已按
        // 原包名挂一份，这里再逐份核 original。
        NSMutableArray<LCNPAppModel *> *copies = [NSMutableArray array];
        NSMutableSet<NSString *> *seenFolders = [NSMutableSet set];
        NSMutableArray<NSString *> *bundleKeys = [NSMutableArray array];
        for (NSString *key in @[targetBundleID ?: @"", bundleID ?: @"",
                                LCNPSBString(job[@"realBundleIdentifier"])
                                    ?: @""]) {
            if (key.length > 0 && ![bundleKeys containsObject:key]) {
                [bundleKeys addObject:key];
            }
        }
        for (NSString *key in bundleKeys) {
            for (LCNPAppModel *copy in _installedByBundleID[key] ?: @[]) {
                if (copy.folderName.length > 0 &&
                    [seenFolders containsObject:copy.folderName]) {
                    continue;
                }
                if (copy.folderName.length > 0) {
                    [seenFolders addObject:copy.folderName];
                }
                [copies addObject:copy];
            }
        }
        for (LCNPAppModel *copy in
             _installedByNameKey[LCNPSBNormalizedName(job[@"appName"])]
                 ?: @[]) {
            if (copy.folderName.length > 0 &&
                [seenFolders containsObject:copy.folderName]) {
                continue;
            }
            if (copy.folderName.length > 0) {
                [seenFolders addObject:copy.folderName];
            }
            [copies addObject:copy];
        }
        LCNPAppModel *installed = nil;
        for (LCNPAppModel *copy in copies) {
            BOOL sameFolder = targetFolderName.length > 0 &&
                [copy.folderName isEqualToString:targetFolderName];
            BOOL isNewFolder = copy.folderName.length > 0 &&
                ![baseline containsObject:copy.folderName] &&
                ![copy.folderName isEqualToString:targetFolderName];
            BOOL bundleMatchesTarget =
                (targetBundleID.length > 0 &&
                 ([copy.bundleId isEqualToString:targetBundleID] ||
                  [copy.originalBundleId
                      isEqualToString:targetBundleID])) ||
                (targetBundleID.length == 0 && bundleID.length > 0 &&
                 ([copy.bundleId isEqualToString:bundleID] ||
                  [copy.originalBundleId isEqualToString:bundleID]));
            BOOL sameLooseName = [LCNPSBLooseNameKey(copy.displayName)
                isEqualToString:LCNPSBLooseNameKey(job[@"appName"])];
            // 只认原文件夹那份或基线外新落位那份；基线内别份
            // 同包拷贝装没装都不算本任务成功。
            BOOL accepted = (sameFolder &&
                             (bundleMatchesTarget || sameLooseName)) ||
                (isNewFolder && bundleMatchesTarget) ||
                (targetBundleID.length == 0 && isNewFolder &&
                 sameLooseName);
            if (manualPrompt) {
                // 用户可选覆盖任一份同包拷贝（落位仍在基线内
                // 旧文件夹）或新装（基线外新文件夹）：同包拷贝
                // 都作候选，靠新鲜 installationDate/新文件夹
                // 宽限区分真落位与没动过的旧拷贝。
                accepted = bundleMatchesTarget;
            }
            if (!accepted) continue;
            // 手动导入用户明选，降级覆盖也算成功，不拿版本拦。
            BOOL versionOK = manualPrompt ||
                targetVersion.length == 0 ||
                LCNPCompareVersions(copy.versionString, targetVersion) !=
                    NSOrderedAscending;
            if (versionOK &&
                LCNPCompareVersions(copy.versionString, targetVersion) ==
                    NSOrderedSame &&
                [self isNumericBuild:LCNPSBString(job[@"build"])] &&
                [self isNumericBuild:copy.buildVersion] &&
                LCNPCompareVersions(copy.buildVersion, job[@"build"]) ==
                    NSOrderedAscending) {
                versionOK = NO;
            }
            if (!versionOK) continue;
            NSTimeInterval installEpoch =
                copy.installationDate.timeIntervalSince1970;
            NSTimeInterval baselineInstallEpoch =
                [job[@"dispatchBaselineInstallDate"] doubleValue];
            BOOL freshInstall = installEpoch > started - 2.0 &&
                (baselineInstallEpoch <= 0 ||
                 fabs(installEpoch - baselineInstallEpoch) > 1.0);
            BOOL versionNewer = fromVersion.length > 0 &&
                LCNPVersionIsNewer(copy.versionString, fromVersion);
            NSString *fromBuild =
                LCNPSBString(job[@"dispatchFromBuild"]);
            BOOL buildNewer =
                LCNPCompareVersions(copy.versionString, fromVersion) ==
                    NSOrderedSame &&
                [self isNumericBuild:copy.buildVersion] &&
                [self isNumericBuild:fromBuild] &&
                LCNPCompareVersions(copy.buildVersion, fromBuild) ==
                    NSOrderedDescending;
            // 新文件夹只作宿主接住证据：先记首次见到时刻，
            // 成功还要 installationDate 新鲜，或版本变新+
            // 宽限，或宽限+静默，不抢跑删改包放行下一包。
            NSTimeInterval newFolderSeenAt =
                [job[@"dispatchNewFolderSeenAt"] doubleValue];
            if (isNewFolder && bundleMatchesTarget) {
                if (newFolderSeenAt <= 0 ||
                    ![LCNPSBString(job[@"dispatchNewFolderName"])
                        isEqualToString:copy.folderName]) {
                    newFolderSeenAt = now;
                    if (!pausedWaiting) {
                        [engine updateJob:job values:@{
                            @"dispatchNewFolderSeenAt": @(now),
                            @"dispatchNewFolderName":
                                copy.folderName ?: @"",
                            @"dispatchHostActive": @YES,
                            @"dispatchLastHostActivityAt":
                                @(MAX(lastActivity, now)),
                        }];
                    }
                }
            }
            NSTimeInterval grace = newFolderSeenAt > 0
                ? now - newFolderSeenAt : 0;
            // 原地覆盖文件变化证据：目标目录/Info 修改时刻
            // 比派发基线新。
            BOOL fileChanged = NO;
            if (sameFolder && copy.appURL.path.length > 0) {
                NSFileManager *fm = [NSFileManager defaultManager];
                NSTimeInterval baselineMtime =
                    [job[@"dispatchBaselineTargetMtime"] doubleValue];
                for (NSString *path in @[
                         copy.appURL.path,
                         [copy.appURL.path stringByAppendingPathComponent:
                             @"LCAppInfo.plist"],
                         [copy.appURL.path stringByAppendingPathComponent:
                             @"Info.plist"]]) {
                    NSDate *modified =
                        [fm attributesOfItemAtPath:path error:NULL]
                            [NSFileModificationDate];
                    if (modified != nil &&
                        modified.timeIntervalSince1970 > started - 2.0 &&
                        modified.timeIntervalSince1970 >
                            baselineMtime + 1.0) {
                        fileChanged = YES;
                        break;
                    }
                }
            }
            BOOL success = NO;
            if (manualPrompt) {
                // 等用户选选项期间没动过的旧拷贝绝不算成功：
                // 只认新鲜 installationDate（覆盖落位）或
                // 基线外新文件夹宽限（新装落位），不走版本/
                // build 变新与静默兜底，防还没选就假成功。
                success = freshInstall ||
                    (isNewFolder && bundleMatchesTarget &&
                     grace >= 15.0 && idle >= 10.0);
            } else if (freshInstall) {
                success = YES;
            } else if ((versionNewer || buildNewer) &&
                       ((isNewFolder && grace >= 10.0 && idle >= 6.0) ||
                        (!isNewFolder && (idle >= 8.0 || elapsed >= 45.0)))) {
                success = YES;
            } else if (isNewFolder && bundleMatchesTarget &&
                       grace >= 15.0 && idle >= 10.0) {
                // 同版本新文件夹落位：宽限+静默后认成功。
                success = YES;
            } else if (sameFolder && fileChanged && idle >= 12.0) {
                success = YES;
            } else if (sameFolder && hostActive && idle >= 25.0 &&
                       elapsed >= 40.0) {
                // 原地同版本/build-only：宿主活动后静默期兜底，
                // 不再永远卡 92% 等不到版本/installationDate 变。
                success = YES;
            }
            if (!success) continue;
            if (installed == nil ||
                [copy.installationDate compare:
                    installed.installationDate ?: [NSDate distantPast]] ==
                    NSOrderedDescending) {
                installed = copy;
            }
        }
        // 成功前核第二份：新文件夹落位但旧目标文件夹还在、
        // 或原地覆盖成功却多出一份基线外同包/同名拷贝，都
        // 不算成功（桌面会剩两份）。先按第二份宽限等宿主
        // 清理旧文件夹，宽限后仍在才判失败，不假成功记
        // 最近更新。基线内其它正常拷贝（抖多/果多共用包名）
        // 不算第二份，旧目标文件夹除外——它本应被替换掉。
        LCNPAppModel *extraCopy = nil;
        // 手动导入选新装时旧拷贝还在是用户抉择，不是装成
        // 第二份的事故，不判 extraCopy。
        if (installed != nil && !manualPrompt) {
            for (LCNPAppModel *copy in [self installedCopiesUnsorted]) {
                if (copy.folderName.length == 0 ||
                    [copy.folderName
                        isEqualToString:installed.folderName ?: @""]) {
                    continue;
                }
                BOOL isOldTarget = targetFolderName.length > 0 &&
                    [copy.folderName isEqualToString:targetFolderName];
                BOOL bundleMatches =
                    (targetBundleID.length > 0 &&
                     ([copy.bundleId isEqualToString:targetBundleID] ||
                      [copy.originalBundleId
                          isEqualToString:targetBundleID])) ||
                    (bundleID.length > 0 &&
                     ([copy.bundleId isEqualToString:bundleID] ||
                      [copy.originalBundleId isEqualToString:bundleID]));
                BOOL nameMatches =
                    [LCNPSBLooseNameKey(copy.displayName)
                        isEqualToString:LCNPSBLooseNameKey(job[@"appName"])];
                BOOL isNewExtra =
                    ![baseline containsObject:copy.folderName] &&
                    ![copy.folderName
                        isEqualToString:targetFolderName ?: @""] &&
                    (bundleMatches || nameMatches) &&
                    ((copy.installationDate != nil &&
                      copy.installationDate.timeIntervalSince1970 >
                          started - 2.0) ||
                     (targetVersion.length > 0 &&
                      LCNPCompareVersions(copy.versionString,
                                          targetVersion) !=
                          NSOrderedAscending));
                if (isOldTarget || isNewExtra) {
                    extraCopy = copy;
                    break;
                }
            }
        }
        if (installed != nil && extraCopy == nil) {
            // 兜底：安装太快、活动轮询没赶上时，成功落位
            // 本身也是已选新装/覆盖的证据，仍回桌面。
            if (manualPrompt &&
                !LCNPSBBool(
                    job[@"dispatchManualPromptReturnedToDesktop"], NO)) {
                [engine updateJob:job values:@{
                    @"dispatchManualPromptReturnedToDesktop": @YES,
                }];
                [[LCNPDesktopManager sharedManager]
                    showDesktopForManualImportInstallProgress];
            }
            // 终局才删改包、放行下一包。实际更新（含无 target
            // 但基线已有同名/同包）记最近更新，日期成功时刻
            // 由 Common 记 now。
            // 手动导入与商店/源更新同一套已装未打开标记：
            // 选覆盖、选新装、新装落位都记未打开记录，回
            // 桌面该软件标题左侧亮蓝点，打开后消失。旧口径
            // 选新装不记、新装首次对账只记基线，蓝点不亮。
            BOOL recordUpdate = manualImport
                ? YES
                : (LCNPSBBool(job[@"dispatchWasUpdate"], NO) ||
                   fromVersion.length > 0 || baseline.count > 0 ||
                   targetBundleID.length > 0);
            if (recordUpdate) {
                BOOL overwroteBaseline = installed.folderName.length > 0 &&
                    [baseline containsObject:installed.folderName];
                LCNPRecordInstalledUpdate(installed,
                    (manualImport && !overwroteBaseline)
                        ? @"" : fromVersion,
                    job[@"sourceName"]);
            }
            [_dispatchPayloads removeObjectForKey:jobID];
            [_dispatchQueue removeObject:jobID];
            [self removeDispatchFileForJob:job];
            NSMutableDictionary *values = [@{
                @"dispatchState": @"succeeded",
                @"dispatchMessage": [NSNull null],
                @"dispatchWasWaiting": @NO,
            } mutableCopy];
            if (installed.folderName.length > 0) {
                values[@"targetFolderName"] = installed.folderName;
            }
            [engine updateJob:job values:values];
            [self clearDispatchingIfJobID:jobID];
            [self refreshInstalled];
            [[LCNPDesktopManager sharedManager]
                showAppUpdatesPageAfterInstall];
            LCNPSBPostChanged();
            [self pumpDispatchQueue];
            continue;
        }
        if (pausedWaiting) {
            // 已暂停等待：只认成功收尾，不重发/不判失败/不判
            // 第二份，用户恢复后看门狗再接管。
            continue;
        }
        // 第二份判定加宽限：新文件夹同名但包名/原包名都不是
        // target，先记首次见到，宽限内目标成功优先；宽限后
        // 仍只有第二份才判失败。终局前不删改包。
        LCNPAppModel *duplicate = extraCopy;
        if (duplicate == nil && !manualPrompt &&
            targetBundleID.length > 0 && targetVersion.length > 0 &&
            !rewriting) {
            for (LCNPAppModel *copy in [self installedCopiesUnsorted]) {
                if ([copy.bundleId isEqualToString:targetBundleID] ||
                    [copy.originalBundleId
                        isEqualToString:targetBundleID]) {
                    continue;
                }
                if (copy.folderName.length == 0 ||
                    [baseline containsObject:copy.folderName] ||
                    [copy.folderName isEqualToString:targetFolderName]) {
                    continue;
                }
                if (!hasBaseline &&
                    (copy.installationDate == nil ||
                     copy.installationDate.timeIntervalSince1970 <=
                         started - 2.0)) {
                    continue;
                }
                if (![LCNPSBLooseNameKey(copy.displayName)
                        isEqualToString:
                            LCNPSBLooseNameKey(job[@"appName"])]) {
                    continue;
                }
                if (copy.versionString.length > 0 &&
                    LCNPCompareVersions(copy.versionString,
                                        targetVersion) ==
                        NSOrderedAscending &&
                    [self majorVersionOf:copy.versionString] <
                        [self majorVersionOf:targetVersion]) {
                    continue;
                }
                duplicate = copy;
                break;
            }
        }
        if (duplicate != nil) {
            NSTimeInterval duplicateSeenAt =
                [job[@"dispatchDuplicateSeenAt"] doubleValue];
            if (duplicateSeenAt <= 0 ||
                ![LCNPSBString(job[@"dispatchDuplicateFolder"])
                    isEqualToString:duplicate.folderName]) {
                [engine updateJob:job values:@{
                    @"dispatchDuplicateSeenAt": @(now),
                    @"dispatchDuplicateFolder":
                        duplicate.folderName ?: @"",
                    @"dispatchHostActive": @YES,
                }];
                continue;
            }
            BOOL duplicateFresh =
                duplicate.installationDate != nil &&
                duplicate.installationDate.timeIntervalSince1970 >
                    started - 2.0;
            BOOL duplicateVersionOK =
                LCNPCompareVersions(duplicate.versionString,
                                    targetVersion) !=
                    NSOrderedAscending;
            if (now - duplicateSeenAt >= 20.0 && idle >= 8.0 &&
                (extraCopy != nil || duplicateFresh ||
                 duplicateVersionOK)) {
                [_dispatchPayloads removeObjectForKey:jobID];
                [_dispatchQueue removeObject:jobID];
                [self removeDispatchFileForJob:job];
                [engine updateJob:job values:@{
                    @"dispatchState": @"failed",
                    @"dispatchMessage": extraCopy != nil
                        ? @"更新后旧应用/多余副本还在（装成了第二份），已停止等待；请删除桌面多余副本后点重试"
                        : @"更新装成了第二份（包名不一致没覆盖原应用），已停止等待；请删除桌面多余副本后点重试",
                }];
                [self clearDispatchingIfJobID:jobID];
                [self refreshInstalled];
                LCNPSBPostChanged();
                [self pumpDispatchQueue];
                continue;
            }
            // 宽限内继续等目标成功/签名落盘，不抢跑。
            continue;
        } else if ([job[@"dispatchDuplicateSeenAt"] doubleValue] > 0) {
            // 第二份消失（宿主清理/替换完成）：清标记。
            [engine updateJob:job values:@{
                @"dispatchDuplicateSeenAt": @0,
                @"dispatchDuplicateFolder": [NSNull null],
            }];
        }
        // 看门狗/超时收紧：无宿主活动 20 秒重发、55 秒再重发、
        // 90 秒判失败放行；有活动后静默 90 秒判失败；改包
        // 180 秒判失败；总等待硬上限 10 分钟。不再等 5-15 分
        // 堵住全部 deferred。
        BOOL shouldFail = NO;
        NSString *failMessage = nil;
        if (rewriting) {
            if (elapsed > 180.0) {
                shouldFail = YES;
                failMessage =
                    @"安装包解析/改包超时，已停止安装防装成第二份，点重试可重新发送安装";
            }
        } else if (!hostActive) {
            NSInteger resent =
                [job[@"dispatchResentCount"] integerValue];
            NSTimeInterval lastResentAt =
                [job[@"dispatchLastResentAt"] doubleValue];
            if (lastResentAt <= 0) lastResentAt = started;
            // 盲重发前先确认宿主无活动/无排队证据：本任务已
            // 见新文件夹/第二份、别的任务还在等宿主确认、派发
            // 占用在别的任务、本任务还挂在派发队列、已装名单
            // 正在重扫（证据未齐）——任一成立都说明首发可能
            // 已被宿主接住/排队，重发会弹第二个安装框，宁可
            // 继续等对账/超时，也不盲重发。活动证据本身已在
            // hostActive 排除（共享 Payload 残留不算，见上）。
            BOOL hostQueueEvidence =
                [job[@"dispatchSilentPromptSeenAt"] doubleValue] > 0 ||
                [job[@"dispatchSilentPromptHandledAt"] doubleValue] > 0 ||
                [job[@"dispatchSilentPromptMismatchAt"] doubleValue] > 0 ||
                silentPromptVisible == 1 ||
                [job[@"dispatchNewFolderSeenAt"] doubleValue] > 0 ||
                [job[@"dispatchDuplicateSeenAt"] doubleValue] > 0 ||
                _installedScanning ||
                [_dispatchQueue containsObject:jobID] ||
                (_dispatching && _dispatchingJobID.length > 0 &&
                 ![_dispatchingJobID isEqualToString:jobID]);
            if (!hostQueueEvidence) {
                for (NSDictionary *other in jobsSnapshot) {
                    if ([LCNPSBString(other[@"id"])
                            isEqualToString:jobID]) {
                        continue;
                    }
                    if ([other[@"dispatchState"]
                            isEqualToString:@"waitingResult"]) {
                        hostQueueEvidence = YES;
                        break;
                    }
                }
            }
            // 第二次重发与上次至少隔 35 秒：证据门把首发重发
            // 拖晚后，不在下一轮立刻连发第二次。
            // 手动导入等用户选选项时绝不盲重发：重发会在宿主
            // 队列里再排一份、弹第二个选项框。
            BOOL shouldResend = !manualPrompt && !hostQueueEvidence &&
                ((resent == 0 && elapsed > 20.0) ||
                 (resent == 1 && elapsed > 55.0 &&
                  now - lastResentAt >= 35.0));
            if (shouldResend) {
                [engine updateJob:job values:@{
                    @"dispatchRevealed": @YES,
                    @"dispatchResentCount": @(resent + 1),
                    @"dispatchLastResentAt": @(now),
                }];
                NSDictionary *payload = _dispatchPayloads[jobID];
                if (payload == nil) {
                    NSString *dispatchPath =
                        LCNPSBString(job[@"dispatchFilePath"]);
                    NSURL *fileURL = dispatchPath.length > 0
                        ? [NSURL fileURLWithPath:dispatchPath]
                        : [engine finalFileURLForJob:job];
                    if ([[NSFileManager defaultManager]
                            fileExistsAtPath:fileURL.path]) {
                        NSMutableDictionary *rebuilt = [@{
                            @"url": fileURL,
                            // 重建 payload 口径与首发一致：手动
                            // 导入不静默覆盖，其余静默覆盖。
                            @"autoReplace": @(!manualImport),
                        } mutableCopy];
                        if (LCNPSBString(job[@"appName"]).length > 0) {
                            rebuilt[@"name"] = job[@"appName"];
                        }
                        if (bundleID.length > 0 &&
                            ![bundleID hasPrefix:@"sb."]) {
                            rebuilt[@"bundleID"] = bundleID;
                        }
                        if (targetVersion.length > 0) {
                            rebuilt[@"version"] = targetVersion;
                        }
                        if (targetFolderName.length > 0) {
                            rebuilt[@"targetFolderName"] =
                                targetFolderName;
                        }
                        payload = rebuilt;
                        _dispatchPayloads[jobID] = [payload copy];
                    }
                }
                if (payload != nil) {
                    // 重发同口径：保商店窗口+盯守弹窗静默覆盖。
                    if (!manualImport) {
                        [[LCNPDesktopManager sharedManager]
                            reclaimKeyWindow];
                        [self startManualPromptWatcherIfNeeded];
                    }
                    [[NSNotificationCenter defaultCenter]
                        postNotificationName:@"InstallAppNotification"
                                      object:payload];
                }
                continue;
            }
            // 判失败同样给刚重发的那份留满窗口：证据门拖晚
            // 重发后不在 90 秒整点立刻判失败泵下一包，与宿主
            // 刚接住的重发撞出第二个安装框。
            if (elapsed > 90.0 &&
                (resent == 0 || now - lastResentAt > 35.0)) {
                shouldFail = YES;
                failMessage =
                    @"等待 LC 安装确认超时，已停止等待不堵后面的安装，点重试可重新发送";
            }
        } else if ((idle > 90.0 && elapsed > 90.0) ||
                   elapsed > 600.0 ||
                   (elapsed > 360.0 && idle > 30.0)) {
            shouldFail = YES;
            failMessage =
                @"等待 LC 安装确认超时，已停止等待不堵后面的安装，点重试可重新发送";
        }
        if (!manualImport && !rewriting &&
            [job[@"dispatchSilentPromptMismatchAt"] doubleValue] > 0) {
            // 静默覆盖认不准已回退弹窗：等用户选覆盖/新装/
            // 终止，90 秒短超时不适用。弹窗消失且宽限内无
            // 落位活动即用户终止，判失败放行队列不卡死。
            NSTimeInterval silentGoneAt =
                [job[@"dispatchSilentPromptGoneAt"] doubleValue];
            BOOL silentCancelled = silentGoneAt > 0 &&
                now - silentGoneAt >= 15.0 && !hostActive &&
                silentPromptVisible == 0;
            shouldFail = silentCancelled || elapsed > 300.0;
            if (shouldFail) {
                failMessage = silentCancelled
                    ? @"已终止安装，点安装可重新发送"
                    : @"等待选择安装方式超时（或已取消），已停止等待不堵后面的安装，点重试可重新发送";
            }
        }
        if (manualPrompt && !rewriting) {
            // 等用户选新装/覆盖/取消：90 秒短超时不适用，
            // 给满 5 分钟。选项框出现又消失、宽限内仍无
            // 落位活动（没选新装/覆盖）即用户选了终止：
            // 立刻判已终止放行队列，下载页/桌面不再一直
            // 显示安装中。宽限给选后落位+重扫认活动留
            // 时间，框重现（下一份排队选项）会清消失标记。
            NSTimeInterval goneAt =
                [job[@"dispatchManualPromptGoneAt"] doubleValue];
            BOOL promptCancelled = goneAt > 0 &&
                now - goneAt >= 15.0 && !hostActive &&
                manualPromptVisible == 0;
            shouldFail = promptCancelled || elapsed > 300.0;
            if (shouldFail) {
                failMessage = promptCancelled
                    ? @"已终止安装，点安装可重新发送"
                    : @"等待选择安装方式超时（或已取消），已停止等待不堵后面的安装，点重试可重新发送";
            }
        }
        if (shouldFail) {
            // 作废本轮：改包超时等判失败后用户点重试开新一轮，
            // 旧改包回调迟到不得再派发/写同一临时文件。
            [self invalidateDispatchGenerationForJobID:jobID];
            [_dispatchPayloads removeObjectForKey:jobID];
            [_dispatchQueue removeObject:jobID];
            [self removeDispatchFileForJob:job];
            [engine updateJob:job values:@{
                @"dispatchState": @"failed",
                @"dispatchMessage": failMessage,
            }];
            [self clearDispatchingIfJobID:jobID];
            [self refreshInstalled];
            LCNPSBPostChanged();
            [self pumpDispatchQueue];
        }
    }
    if (anyWaiting) {
        if (_dispatchTimer == nil) {
            _dispatchTimer = [NSTimer scheduledTimerWithTimeInterval:2.0
                                                              target:self
                                                            selector:@selector(checkPendingDispatches)
                                                            userInfo:nil repeats:YES];
        }
        // 等结果期间定时重扫已装名单（节流 4 秒）。
        if (now - _lastDispatchInstalledRefreshAt > 4.0) {
            _lastDispatchInstalledRefreshAt = now;
            [self refreshInstalled];
        }
    }
    // 恢复门：不管有没有 waiting（含孤儿 waiting），deferred
    // 都收回队列；派发位空就泵，位被占就排队等看门狗放行。
    [self recoverDeferredDispatches];
    if (!_dispatching && _dispatchQueue.count > 0) {
        [self pumpDispatchQueue];
    }
    if (!anyWaiting && _dispatchQueue.count == 0 && !_dispatching) {
        [_dispatchTimer invalidate];
        _dispatchTimer = nil;
    } else if (_dispatchTimer == nil) {
        _dispatchTimer = [NSTimer scheduledTimerWithTimeInterval:2.0
                                                          target:self
                                                        selector:@selector(checkPendingDispatches)
                                                        userInfo:nil repeats:YES];
    }
}

- (NSInteger)layoutModeForPage:(NSInteger)page {
    NSNumber *stored = LCNPSBNumber(
        [self storedObjectForKey:LCNPSBLayoutKeyForPage(page)]);
    if (stored == nil) {
        // 迁移：新键没存过先沿用旧共用键，各页起点与升级前一致。
        stored = LCNPSBNumber([self storedObjectForKey:LCNPSBLayoutKey]);
    }
    NSInteger mode = stored.integerValue;
    return mode == 1 ? 1 : 0; // 索引钳制：只有 0 横幅 / 1 网格
}
- (void)setLayoutMode:(NSInteger)mode forPage:(NSInteger)page {
    [self storeObject:@(mode == 1 ? 1 : 0)
               forKey:LCNPSBLayoutKeyForPage(page)];
    LCNPSBPostChanged();
}
- (NSArray<NSString *> *)sortModeNames {
    // 精简三种：默认顺序 / 最新发布 / 名称 A-Z。
    return @[@"默认顺序", @"最新发布", @"名称 A-Z"];
}
/// 旧七种存值（v1）映射：0/1/2 原样；
/// 已删的 3 更新时间 / 4 大小 / 5 版本 / 6 来源一律映射默认顺序。
- (NSInteger)legacySortMode {
    NSNumber *stored =
        LCNPSBNumber([self storedObjectForKey:LCNPSBLegacySortKey]);
    if (stored == nil) return 0;
    NSInteger legacy = stored.integerValue;
    return (legacy >= 0 && legacy <= 2) ? legacy : 0;
}
- (NSInteger)sortMode {
    NSNumber *stored =
        LCNPSBNumber([self storedObjectForKey:LCNPSBSortKey]);
    if (stored == nil) return [self legacySortMode];
    NSInteger mode = stored.integerValue;
    return (mode >= 0 && mode < (NSInteger)[self sortModeNames].count)
        ? mode : 0;
}
- (BOOL)sortAscending {
    // 升降序切换已删：各方式固定合理方向（默认顺序/名称 A-Z
    // 升序，最新发布降序新在前）。旧存的方向值一律忽略，
    // 存过降序的用户迁移到固定方向，不再跳变。
    return [self sortMode] != 1;
}
- (void)setSortMode:(NSInteger)mode {
    if (mode < 0 || mode >= (NSInteger)[self sortModeNames].count) mode = 0;
    [self storeObject:@(mode) forKey:LCNPSBSortKey];
    LCNPSBPostChanged();
}
/// 紧凑原生小菜单（UIMenu）：只留三种排序方式，无升降序切换，
/// 选中排序系统勾选，
/// 行高/宽度由系统菜单决定，不再用大弹窗。
- (UIMenu *)sortMenu {
    __weak typeof(self) weakSelf = self;
    NSMutableArray<UIMenuElement *> *children = [NSMutableArray array];
    NSArray<NSString *> *names = [self sortModeNames];
    for (NSInteger mode = 0; mode < (NSInteger)names.count; mode++) {
        UIAction *action = [UIAction actionWithTitle:names[mode]
            image:nil identifier:nil
            handler:^(__kindof UIAction *action) {
                [weakSelf setSortMode:mode];
            }];
        action.state = [self sortMode] == mode
            ? UIMenuElementStateOn : UIMenuElementStateOff;
        [children addObject:action];
    }
    return [UIMenu menuWithTitle:@"" children:children];
}
- (NSString *)sortTitle {
    // 无升降序状态，按钮只显示排序方式名，不带箭头。
    return [self sortModeNames][[self sortMode]];
}
- (NSArray<NSDictionary *> *)visibleSortedCatalog:(NSArray<NSDictionary *> *)catalog
                                          sortMode:(NSInteger)mode
                                         ascending:(BOOL)ascending
                                      showFiltered:(BOOL)showFiltered {
    NSMutableArray *visible = [NSMutableArray array];
    for (NSDictionary *entry in catalog ?: @[]) {
        if (!showFiltered && entry[@"junkReason"] != nil) {
            BOOL hasCleanMember = NO;
            for (NSDictionary *member in [self membersForEntry:entry]) {
                if (member[@"junkReason"] == nil) {
                    hasCleanMember = YES;
                    break;
                }
            }
            if (!hasCleanMember) continue;
        }
        [visible addObject:entry];
    }
    return [self sortedEntries:visible sortMode:mode ascending:ascending];
}
- (NSArray<NSDictionary *> *)catalogEntries {
    // 应用页入口：垃圾组默认不显示。目录重建时后台预计算排序
    // 缓存，点进应用页只读缓存；但切换排序必须立刻生效——
    // 旧实现缓存键一变就先返回上一份旧顺序、后台算完发通知
    // 才刷新，真机表现为排序不是马上生效。现改为：同一目录、
    // 同一过滤口径下只是排序变了时，对已缓存的可见列表当场
    // 同步重排（排序键预计算，几千条也在主线程预算内），
    // 按钮状态与列表顺序同帧一致；过滤口径变了仍走后台，
    // 先给上一份不卡首帧。
    BOOL showFiltered = [self showFilteredEntries];
    NSInteger mode = [self sortMode];
    BOOL ascending = [self sortAscending];
    NSString *key = [NSString stringWithFormat:@"%p|%ld|%d|%d",
        _catalog, (long)mode, ascending, showFiltered];
    if (_sortedCatalogCache != nil &&
        [_sortedCatalogKey isEqualToString:key]) {
        return _sortedCatalogCache;
    }
    NSString *catalogPrefix =
        [NSString stringWithFormat:@"%p|", _catalog];
    NSString *filterSuffix =
        [NSString stringWithFormat:@"|%d", showFiltered];
    BOOL onlySortChanged = _sortedCatalogCache != nil &&
        [_sortedCatalogKey hasPrefix:catalogPrefix] &&
        [_sortedCatalogKey hasSuffix:filterSuffix];
    if (onlySortChanged ||
        (_sortedCatalogCache == nil && _catalog.count > 0)) {
        // 切回默认顺序不能对已排序列表重排（sortedEntries 对
        // 默认升序是恒等返回，排不回原序），走全目录过滤重建，
        // 恒等排序不花时间。
        NSArray<NSDictionary *> *sorted = (onlySortChanged && mode != 0)
            ? [self sortedEntries:_sortedCatalogCache
                         sortMode:mode ascending:ascending]
            : [self visibleSortedCatalog:_catalog
                                sortMode:mode
                               ascending:ascending
                            showFiltered:showFiltered];
        _sortedCatalogCache = sorted;
        _sortedCatalogKey = key;
        _sortedCatalogComputingKey = nil;
        return sorted;
    }
    if (![_sortedCatalogComputingKey isEqualToString:key]) {
        _sortedCatalogComputingKey = key;
        NSArray<NSDictionary *> *catalog = _catalog;
        dispatch_async(_workQueue, ^{
            NSArray<NSDictionary *> *sorted =
                [self visibleSortedCatalog:catalog
                                  sortMode:mode
                                 ascending:ascending
                              showFiltered:showFiltered];
            dispatch_async(dispatch_get_main_queue(), ^{
                if ([self->_sortedCatalogComputingKey isEqualToString:key]) {
                    self->_sortedCatalogComputingKey = nil;
                }
                if (self->_catalog != catalog) return;
                // 期间用户又切了排序/过滤：这份已过期，不许覆盖
                // 同步重排好的新顺序。
                NSString *currentKey = [NSString stringWithFormat:
                    @"%p|%ld|%d|%d", self->_catalog,
                    (long)[self sortMode], [self sortAscending],
                    [self showFilteredEntries]];
                if (![currentKey isEqualToString:key]) return;
                self->_sortedCatalogCache = sorted;
                self->_sortedCatalogKey = key;
                LCNPSBPostChanged();
            });
        });
    }
    // 首帧先给上一份（或空）：页面立刻能滑，新顺序随后刷新。
    return _sortedCatalogCache ?: @[];
}

- (NSArray<NSDictionary *> *)allCatalogEntries {
    return _catalog ?: @[];
}
- (id)derivedRevisionToken {
    return _updateSummaryCache;
}
- (id)catalogRevisionToken {
    return _sortedCatalogCache ?: _catalog;
}
@end

#pragma mark - 界面组件（照 SourceBox Components）

static UIColor *LCNPSBCardColor(void) {
    // 自定义背景只给桌面应用列表，源管理四页一律系统分组底色，
    // 卡片不做壁纸半透明。
    return [UIColor secondarySystemGroupedBackgroundColor];
}

static void LCNPSBStyleCard(UIView *card) {
    card.backgroundColor = LCNPSBCardColor();
    card.layer.cornerRadius = 22.0;
    card.layer.cornerCurve = kCACornerCurveContinuous;
    card.layer.borderWidth = 0.5;
    card.layer.borderColor = [UIColor separatorColor].CGColor;
}

/// 状态胶囊：所有状态固定尺寸，进度填充在胶囊内，带百分比与速度。
@interface LCNPSBStatePill : UIControl
@property (nonatomic, strong) UIView *fillView;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, copy) void (^onTap)(void);
@property (nonatomic, copy) void (^onLongPress)(void);
- (void)configureWithState:(NSDictionary *)state compact:(BOOL)compact;
@end

@implementation LCNPSBStatePill

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self == nil) return nil;
    LCNPSBApplyFlatStyle(self, 15.0, [UIColor systemBlueColor]);
    _fillView = [[UIView alloc] initWithFrame:CGRectZero];
    _fillView.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.38];
    _fillView.userInteractionEnabled = NO;
    [self addSubview:_fillView];
    _titleLabel = LCNPSBLabel(@"", 13.0, UIFontWeightSemibold, [UIColor whiteColor]);
    _titleLabel.textAlignment = NSTextAlignmentCenter;
    _titleLabel.numberOfLines = 1;
    _titleLabel.lineBreakMode = NSLineBreakByClipping;
    _titleLabel.adjustsFontSizeToFitWidth = YES;
    _titleLabel.minimumScaleFactor = 0.70;
    _titleLabel.userInteractionEnabled = NO;
    [self addSubview:_titleLabel];
    [self addTarget:self action:@selector(handleTap)
   forControlEvents:UIControlEventTouchUpInside];
    UILongPressGestureRecognizer *longPress = [[UILongPressGestureRecognizer alloc]
        initWithTarget:self action:@selector(handleLongPress:)];
    longPress.minimumPressDuration = 0.45;
    [self addGestureRecognizer:longPress];
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    self.layer.cornerRadius = self.bounds.size.height / 2.0;
    _titleLabel.frame = CGRectInset(self.bounds, 6.0, 0);
    CGFloat fraction = [(NSNumber *)objc_getAssociatedObject(self, @"fraction") doubleValue];
    _fillView.frame = CGRectMake(0, 0, self.bounds.size.width * fraction,
                                 self.bounds.size.height);
}

- (void)handleTap {
    if (self.onTap != nil) self.onTap();
}

- (void)handleLongPress:(UILongPressGestureRecognizer *)recognizer {
    if (recognizer.state == UIGestureRecognizerStateBegan && self.onLongPress != nil) {
        self.onLongPress();
    }
}

- (void)configureWithState:(NSDictionary *)state compact:(BOOL)compact {
    NSString *kind = state[@"kind"] ?: state[@"state"] ?: @"notInstalled";
    if ([kind isEqualToString:@"preparing"]) kind = @"connecting";
    NSDictionary *job = state[@"job"];
    double stateProgress = state[@"progress"] != nil
        ? [state[@"progress"] doubleValue] : [job[@"progress"] doubleValue];
    long long stateSpeed = state[@"speed"] != nil
        ? [state[@"speed"] longLongValue] : [job[@"speed"] longLongValue];
    NSString *title = @"安装";
    UIColor *color = [UIColor systemBlueColor];
    double fraction = 0;
    if ([kind isEqualToString:@"installed"]) {
        title = @"打开"; color = [UIColor systemGreenColor];
    } else if ([kind isEqualToString:@"updateAvailable"]) {
        title = @"更新";
    } else if ([kind isEqualToString:@"locked"]) {
        title = @"需解锁"; color = [UIColor systemOrangeColor];
    } else if ([kind isEqualToString:@"connecting"]) {
        title = @"连接中…"; color = [UIColor systemGrayColor];
    } else if ([kind isEqualToString:@"downloading"]) {
        fraction = stateProgress;
        long long speed = stateSpeed;
        title = speed > 0
            ? [NSString stringWithFormat:@"%ld%% · %@",
                (long)llround(fraction * 100), LCNPSBSpeed(speed)]
            : [NSString stringWithFormat:@"下载中 %ld%%", (long)llround(fraction * 100)];
        if (compact && speed > 0) {
            title = [NSString stringWithFormat:@"%ld%%", (long)llround(fraction * 100)];
        }
    } else if ([kind isEqualToString:@"paused"]) {
        title = @"已暂停"; color = [UIColor systemGrayColor];
        fraction = stateProgress;
    } else if ([kind isEqualToString:@"queued"]) {
        // 自动重试退避中标轮次，用户知道在等自动续传、
        // 不是卡死；点按仍可暂停（暂停清自动重试）。
        if ([job[@"autoRetryNotBefore"] doubleValue] >
                [NSDate date].timeIntervalSince1970) {
            title = [NSString stringWithFormat:@"自动重试 %ld/3",
                (long)MAX(1, [job[@"autoRetryCount"] integerValue])];
            color = [UIColor systemOrangeColor];
        } else {
            title = @"等待中"; color = [UIColor systemGrayColor];
        }
        fraction = stateProgress;
    } else if ([kind isEqualToString:@"installing"]) {
        if ([job[@"dispatchState"] isEqualToString:@"pausedDispatch"] ||
            [state[@"dispatchState"] isEqualToString:@"pausedDispatch"] ||
            [state[@"message"] isEqualToString:@"已暂停安装"]) {
            title = @"已暂停安装"; color = [UIColor systemGrayColor];
            fraction = LCNPSBOverallWaitingProgress;
        } else if ([job[@"dispatchState"] isEqualToString:@"deferred"] ||
            [state[@"message"] isEqualToString:@"等待安装"]) {
            // 待发送还没交宿主：等待安装，停在下载段终点。
            title = @"等待安装"; color = [UIColor systemGrayColor];
            fraction = LCNPSBOverallWaitingProgress;
        } else {
            NSTimeInterval started = [job[@"dispatchStartedAt"] doubleValue];
            NSTimeInterval elapsed = started > 0
                ? [[NSDate date] timeIntervalSince1970] - started : 0;
            // state 已带全程进度时以它为准，与商店/桌面同数。
            fraction = state[@"progress"] != nil
                ? stateProgress
                : LCNPSBOverallInstallProgress(elapsed);
            title = [NSString stringWithFormat:@"安装中 %ld%%",
                (long)llround(fraction * 100)];
        }
    } else if ([kind isEqualToString:@"downloadFailed"]) {
        title = @"失败 · 重试"; color = [UIColor systemRedColor];
    } else if ([kind isEqualToString:@"installFailed"]) {
        // 全部暂停/单行暂停标的待重试不是真安装失败。
        NSString *message = state[@"message"] ?: job[@"dispatchMessage"];
        if ([message hasPrefix:@"已暂停"]) {
            title = @"待重试"; color = [UIColor systemGrayColor];
        } else {
            title = @"安装失败"; color = [UIColor systemRedColor];
        }
    }
    // 状态胶囊实色底（蓝/绿/橙/灰/红语义色）。
    LCNPSBApplyFlatStyle(self, self.bounds.size.height / 2.0, color);
    _titleLabel.text = title;
    _titleLabel.font = [UIFont systemFontOfSize:compact ? 12.0 : 13.0
                                         weight:UIFontWeightSemibold];
    objc_setAssociatedObject(self, @"fraction", @(fraction),
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [self setNeedsLayout];
}

@end

/// 图标下状态环：↓ 未装 / ↑ 有更新 / ✓ 已装 / 弧线进度 / ! 失败 / 锁 / 播放。
@interface LCNPSBStatusRing : UIView
@property (nonatomic, copy) NSString *kind;
@property (nonatomic, assign) double fraction;
@end

@implementation LCNPSBStatusRing

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self != nil) {
        self.backgroundColor = [UIColor clearColor];
        self.opaque = NO;
    }
    return self;
}

- (void)setKind:(NSString *)kind {
    _kind = [kind copy];
    [self setNeedsDisplay];
}

- (void)setFraction:(double)fraction {
    _fraction = fraction;
    [self setNeedsDisplay];
}

- (void)drawRect:(CGRect)rect {
    CGContextRef context = UIGraphicsGetCurrentContext();
    CGFloat line = 2.0;
    CGRect ring = CGRectInset(rect, line, line);
    UIColor *track = [UIColor tertiaryLabelColor];
    [track setStroke];
    CGContextSetLineWidth(context, line);
    CGContextStrokeEllipseInRect(context, ring);
    UIColor *color = [UIColor systemBlueColor];
    NSString *symbol = @"arrow.down";
    if ([_kind isEqualToString:@"installed"]) {
        color = [UIColor systemGreenColor]; symbol = @"checkmark";
    } else if ([_kind isEqualToString:@"updateAvailable"]) {
        symbol = @"arrow.up";
    } else if ([_kind isEqualToString:@"locked"]) {
        color = [UIColor systemOrangeColor]; symbol = @"lock.fill";
    } else if ([_kind isEqualToString:@"downloadFailed"] ||
               [_kind isEqualToString:@"installFailed"]) {
        color = [UIColor systemRedColor]; symbol = @"exclamationmark";
    } else if ([_kind isEqualToString:@"paused"]) {
        color = [UIColor systemGrayColor]; symbol = @"play.fill";
    } else if ([_kind isEqualToString:@"downloading"] ||
               [_kind isEqualToString:@"installing"] ||
               [_kind isEqualToString:@"preparing"] ||
               [_kind isEqualToString:@"connecting"] ||
               [_kind isEqualToString:@"queued"]) {
        symbol = nil;
        [color setStroke];
        CGContextSetLineCap(context, kCGLineCapRound);
        CGFloat start = -M_PI_2;
        CGFloat end = start + MAX(0.08, _fraction) * 2 * M_PI;
        CGContextAddArc(context, CGRectGetMidX(rect), CGRectGetMidY(rect),
                        ring.size.width / 2.0, start, end, NO);
        CGContextStrokePath(context);
    }
    if (symbol.length > 0) {
        UIImage *image = LCNPSBSymbol(symbol, 9.0, color);
        CGSize size = image.size;
        [image drawInRect:CGRectMake((rect.size.width - size.width) / 2.0,
                                     (rect.size.height - size.height) / 2.0,
                                     size.width, size.height)];
    }
}

@end


/// 已装包当前图标：绕开 LCNPAppModel 按包路径键的强缓存——
/// 覆盖更新后包路径不变，旧缓存会一直给旧图标，装完刷新也
/// 不同步。这里按 路径+版本+build+安装日期+深浅 键缓存，
/// 更新装完任一变化即重新生成/直读包内图标文件。
static UIImage *LCNPSBFreshInstalledIconImage(LCNPAppModel *app,
                                              NSInteger style) {
    if (app == nil) return nil;
    if (app.customIconImage != nil) return app.customIconImage;
    static NSMutableDictionary<NSString *, UIImage *> *cache = nil;
    static NSMutableArray<NSString *> *order = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        cache = [NSMutableDictionary dictionary];
        order = [NSMutableArray array];
    });
    NSString *key = [NSString stringWithFormat:@"%@|%@|%@|%@|%.0f|%ld",
        app.appURL.path ?: @"", app.folderName ?: @"",
        app.versionString ?: @"", app.buildVersion ?: @"",
        app.installationDate.timeIntervalSince1970, (long)style];
    @synchronized (cache) {
        UIImage *hit = cache[key];
        if (hit != nil) return hit;
    }
    UIImage *image = nil;
    @try {
        SEL selector =
            NSSelectorFromString(@"generateIconForBundleURL:style:hasBorder:");
        Method method = class_getClassMethod([UIImage class], selector);
        if (app.appURL != nil && method != NULL &&
            LCNPTypeEncodingMatches(method_getTypeEncoding(method),
                                    "@@:@qB|@@:@qc")) {
            id (*function)(id, SEL, NSURL *, NSInteger, BOOL) =
                (id (*)(id, SEL, NSURL *, NSInteger, BOOL))objc_msgSend;
            id result = function((id)[UIImage class], selector,
                                 app.appURL, style, NO);
            if ([result isKindOfClass:[UIImage class]] &&
                [(UIImage *)result size].width > 0) {
                image = result;
            }
        }
    } @catch (NSException *exception) {
        image = nil;
    }
    if (image == nil && app.appURL != nil) {
        // 私有生成不可用时直读当前包 Info.plist 图标文件，
        // 同样是装完后的新包内容，不吃旧缓存。
        NSString *infoPath =
            [[app.appURL URLByAppendingPathComponent:@"Info.plist"] path];
        NSDictionary *info =
            [NSDictionary dictionaryWithContentsOfFile:infoPath];
        NSMutableArray<NSString *> *names = [NSMutableArray array];
        NSDictionary *icons = [info[@"CFBundleIcons"]
            isKindOfClass:[NSDictionary class]]
            ? info[@"CFBundleIcons"] : nil;
        NSDictionary *primary = [icons[@"CFBundlePrimaryIcon"]
            isKindOfClass:[NSDictionary class]]
            ? icons[@"CFBundlePrimaryIcon"] : nil;
        if ([primary[@"CFBundleIconFiles"] isKindOfClass:[NSArray class]]) {
            [names addObjectsFromArray:primary[@"CFBundleIconFiles"]];
        }
        if ([info[@"CFBundleIconFiles"] isKindOfClass:[NSArray class]]) {
            [names addObjectsFromArray:info[@"CFBundleIconFiles"]];
        }
        if ([info[@"CFBundleIconFile"] isKindOfClass:[NSString class]]) {
            [names addObject:info[@"CFBundleIconFile"]];
        }
        CGFloat bestPixels = 0;
        for (NSString *name in
                 [names subarrayWithRange:
                     NSMakeRange(0, MIN(names.count, (NSUInteger)32))]) {
            if (![name isKindOfClass:[NSString class]] ||
                name.length == 0) continue;
            NSString *base = [name stringByDeletingPathExtension];
            for (NSString *candidate in @[
                     [NSString stringWithFormat:@"%@@3x.png", base],
                     [NSString stringWithFormat:@"%@@2x.png", base],
                     [NSString stringWithFormat:@"%@.png", base], name]) {
                NSString *path = [[app.appURL
                    URLByAppendingPathComponent:candidate] path];
                NSDictionary *attrs = [[NSFileManager defaultManager]
                    attributesOfItemAtPath:path error:NULL];
                if (attrs == nil || [attrs fileSize] > 8 * 1024 * 1024) {
                    continue;
                }
                UIImage *candidateImage =
                    [UIImage imageWithContentsOfFile:path];
                if (candidateImage == nil ||
                    candidateImage.size.width > 1024 ||
                    candidateImage.size.height > 1024) continue;
                CGFloat pixels =
                    candidateImage.size.width * candidateImage.scale;
                if (pixels > bestPixels) {
                    bestPixels = pixels;
                    image = candidateImage;
                }
                break;
            }
        }
    }
    if (image != nil) {
        @synchronized (cache) {
            if (cache[key] == nil) [order addObject:key];
            cache[key] = image;
            while (order.count > 200) {
                NSString *oldest = order.firstObject;
                [order removeObjectAtIndex:0];
                [cache removeObjectForKey:oldest];
            }
        }
    }
    return image;
}

/// 应用图标：远程图标异步加载，失败显示首字母+源色。
@interface LCNPSBIconView : UIView
@property (nonatomic, strong) UIImageView *imageView;
@property (nonatomic, strong) UILabel *letterLabel;
@property (nonatomic, assign) NSInteger loadToken;
- (void)configureWithURLString:(NSString *)urlString
                          name:(NSString *)name
                          tint:(UIColor *)tint
                   localPath:(NSString *)localPath;
/// 已是最新行：显示已装那份当前包图标，不用源 iconURL。
- (void)configureWithInstalledApp:(LCNPAppModel *)app
                             name:(NSString *)name
                             tint:(UIColor *)tint;
@end

@implementation LCNPSBIconView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self == nil) return nil;
    self.layer.cornerRadius = 14.0;
    self.layer.cornerCurve = kCACornerCurveContinuous;
    self.clipsToBounds = YES;
    _letterLabel = LCNPSBLabel(@"", 22.0, UIFontWeightBold, [UIColor whiteColor]);
    _letterLabel.textAlignment = NSTextAlignmentCenter;
    [self addSubview:_letterLabel];
    _imageView = [[UIImageView alloc] initWithFrame:CGRectZero];
    _imageView.contentMode = UIViewContentModeScaleAspectFill;
    _imageView.clipsToBounds = YES;
    [self addSubview:_imageView];
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    _letterLabel.frame = self.bounds;
    _imageView.frame = self.bounds;
    self.layer.cornerRadius = MIN(14.0, self.bounds.size.width * 0.25);
}

- (void)configureWithURLString:(NSString *)urlString
                          name:(NSString *)name
                          tint:(UIColor *)tint
                   localPath:(NSString *)localPath {
    _loadToken++;
    NSInteger token = _loadToken;
    self.backgroundColor = tint ?: [UIColor systemBlueColor];
    _letterLabel.text = name.length > 0 ? LCNPSBFirstGrapheme(name) : @"?";
    _imageView.image = nil;
    if (localPath.length > 0) {
        UIImage *image = [UIImage imageWithContentsOfFile:localPath];
        if (image != nil) {
            _imageView.image = image;
            return;
        }
    }
    if (urlString.length == 0) return;
    UIImage *cached = [[LCNPSBIconCache sharedCache]
        cachedImageForURLString:urlString];
    if (cached != nil) {
        _imageView.image = cached;
        return;
    }
    __weak typeof(self) weakSelf = self;
    [[LCNPSBIconCache sharedCache] loadImageForURLString:urlString
                                              completion:^(UIImage *image) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf == nil || strongSelf.loadToken != token || image == nil) return;
        strongSelf.imageView.image = image;
    }];
}

- (void)configureWithInstalledApp:(LCNPAppModel *)app
                             name:(NSString *)name
                             tint:(UIColor *)tint {
    _loadToken++;
    self.backgroundColor = tint ?: [UIColor systemBlueColor];
    _letterLabel.text = name.length > 0 ? LCNPSBFirstGrapheme(name) : @"?";
    NSInteger style =
        self.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark
            ? 1 : 0;
    _imageView.image = LCNPSBFreshInstalledIconImage(app, style) ?:
        app.iconImage;
}

@end

/// 通用卡片容器：点按 + 长按菜单 + 内部子视图由配置方填充。
@interface LCNPSBCardView : UIView <UIContextMenuInteractionDelegate,
    UIGestureRecognizerDelegate>
@property (nonatomic, copy) void (^onTap)(void);
@property (nonatomic, copy) UIMenu * (^menuProvider)(void);
/// 关掉后不挂 UIContextMenuInteraction，长按不弹菜单、不抢拖动手势
/// （源卡长按只拖动换位用）。
@property (nonatomic, assign) BOOL contextMenuEnabled;
@property (nonatomic, strong) UIContextMenuInteraction *contextMenuInteraction;
@end

@implementation LCNPSBCardView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self == nil) return nil;
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(handleTap:)];
    // 关键：默认 cancelsTouchesInView 会把卡片内安装胶囊/按钮的
    // TouchUpInside 取消掉，表现为点安装没反应。点到控件时手势
    // 直接不接收，控件自己处理。
    tap.cancelsTouchesInView = NO;
    tap.delegate = self;
    [self addGestureRecognizer:tap];
    _contextMenuEnabled = YES;
    _contextMenuInteraction =
        [[UIContextMenuInteraction alloc] initWithDelegate:self];
    [self addInteraction:_contextMenuInteraction];
    return self;
}

- (void)setContextMenuEnabled:(BOOL)contextMenuEnabled {
    if (_contextMenuEnabled == contextMenuEnabled) return;
    _contextMenuEnabled = contextMenuEnabled;
    if (contextMenuEnabled) {
        if (_contextMenuInteraction == nil) {
            _contextMenuInteraction =
                [[UIContextMenuInteraction alloc] initWithDelegate:self];
        }
        if (![self.interactions containsObject:_contextMenuInteraction]) {
            [self addInteraction:_contextMenuInteraction];
        }
    } else if (_contextMenuInteraction != nil) {
        [self removeInteraction:_contextMenuInteraction];
    }
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
       shouldReceiveTouch:(UITouch *)touch {
    UIView *view = touch.view;
    while (view != nil && view != self) {
        if ([view isKindOfClass:[UIControl class]]) return NO;
        view = view.superview;
    }
    return YES;
}

- (void)handleTap:(UITapGestureRecognizer *)recognizer {
    CGPoint point = [recognizer locationInView:self];
    UIView *hit = [self hitTest:point withEvent:nil];
    if ([hit isKindOfClass:[UIControl class]] && hit != self) return;
    if (self.onTap != nil) self.onTap();
}

- (UIContextMenuConfiguration *)contextMenuInteraction:
    (UIContextMenuInteraction *)interaction
    configurationForMenuAtLocation:(CGPoint)location {
    if (self.menuProvider == nil) return nil;
    UIView *hit = [self hitTest:location withEvent:nil];
    while (hit != nil && hit != self) {
        if ([hit isKindOfClass:[UIControl class]]) return nil;
        hit = hit.superview;
    }
    __weak typeof(self) weakSelf = self;
    return [UIContextMenuConfiguration configurationWithIdentifier:nil
        previewProvider:nil
        actionProvider:^UIMenu *(NSArray<UIMenuElement *> *suggested) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            return strongSelf.menuProvider != nil ? strongSelf.menuProvider() : nil;
        }];
}

@end

static UILabel *LCNPSBSourceChipLabel(NSString *text, UIColor *tint, BOOL compact) {
    UILabel *label = LCNPSBLabel([@"● " stringByAppendingString:text ?: @""],
                                 compact ? 10.5 : 11.5, UIFontWeightMedium,
                                 [UIColor secondaryLabelColor]);
    NSMutableAttributedString *attributed =
        [[NSMutableAttributedString alloc] initWithString:label.text];
    [attributed addAttribute:NSForegroundColorAttributeName
                       value:tint ?: [UIColor systemBlueColor]
                       range:NSMakeRange(0, 1)];
    label.attributedText = attributed;
    return label;
}

#pragma mark - 四页主界面（照 SourceBox RootView）

@class LCNPSBSourceDetailViewController;
@class LCNPSBAppDetailViewController;

@interface LCNPSourcesViewController (Sheets)
- (void)presentAddSource;
- (void)presentSourceError:(NSDictionary *)record;
- (void)openSourceDetail:(NSDictionary *)record;
- (void)openAppDetail:(NSDictionary *)entry;
- (void)presentUnlockForRecord:(NSDictionary *)record;
- (void)presentLinkDownload;
- (void)presentLinkDownloadWithText:(NSString *)text;
- (void)presentBindingPickerForEntry:(NSDictionary *)entry;
@end

@interface LCNPSourcesViewController () <UITableViewDataSource, UITableViewDelegate,
    UITextFieldDelegate, UIDocumentPickerDelegate,
    UIImagePickerControllerDelegate, UINavigationControllerDelegate>
@property (nonatomic, strong) LCNPSBStore *store;
@property (nonatomic, assign) NSInteger page;
@property (nonatomic, strong) NSMutableArray<UIView *> *pageViews;
@property (nonatomic, strong) NSMutableArray<UITableView *> *tables;
@property (nonatomic, strong) NSMutableArray<NSArray *> *rowsByPage;
@property (nonatomic, strong) UIView *dockView;
@property (nonatomic, strong) NSMutableArray<UIButton *> *dockButtons;
@property (nonatomic, strong) UILabel *dockBadge;
@property (nonatomic, assign) NSInteger dockSelectedPage;
@property (nonatomic, assign) BOOL editingSources;
@property (nonatomic, strong) NSIndexPath *sourceDragIndexPath;
@property (nonatomic, assign) CGPoint sourceDragStartPoint;
@property (nonatomic, assign) CGPoint sourceDragLastPoint;
@property (nonatomic, assign) BOOL sourceDragActive;
@property (nonatomic, strong) UIView *sourceDragSnapshot;
@property (nonatomic, strong) NSArray *sourceDragOriginalRows;
@property (nonatomic, assign) CGFloat sourceDragTouchOffsetY;
@property (nonatomic, assign) CGFloat sourceDragMinCenterY;
@property (nonatomic, assign) CGFloat sourceDragMaxCenterY;
@property (nonatomic, strong) CADisplayLink *sourceDragScrollLink;
@property (nonatomic, assign) BOOL selecting;
@property (nonatomic, strong) NSMutableSet<NSString *> *selectedKeys;
@property (nonatomic, copy) NSString *searchText;
@property (nonatomic, copy) NSString *sourceFilterID;
@property (nonatomic, assign) NSInteger revealLimit;
@property (nonatomic, assign) BOOL showRecentUpdates;
@property (nonatomic, assign) BOOL showUpToDate;
@property (nonatomic, assign) BOOL showIgnored;
@property (nonatomic, assign) BOOL clipboardDismissed;
@property (nonatomic, strong) UITextField *searchField;
@property (nonatomic, strong) UIScrollView *chipsScroll;
@property (nonatomic, strong) UIView *batchBar;
@property (nonatomic, strong) UILabel *batchLabel;
@property (nonatomic, strong) UIButton *editButton;
@property (nonatomic, strong) UIView *coverBannerView;
@property (nonatomic, strong) UIImageView *coverImageView;
@property (nonatomic, copy) NSString *coverHeaderFetchingURL;
@property (nonatomic, copy) NSString *coverIconSignature;
@property (nonatomic, strong) UIButton *selectButton;
@property (nonatomic, strong) NSMutableArray<UIButton *> *sortButtons;
@property (nonatomic, strong) NSMutableArray<UIButton *> *layoutButtons;
@property (nonatomic, strong) NSTimer *reloadTimer;
@property (nonatomic, strong) NSArray<NSDictionary *> *visibleCache;
@property (nonatomic, copy) NSString *visibleCacheKey;
@property (nonatomic, copy) NSString *chipsSignature;
@property (nonatomic, copy) NSString *headerSignature;
@property (nonatomic, copy) NSString *lastReloadSignature;
@property (nonatomic, strong) NSTimer *searchTimer;
- (LCNPSBCardView *)appCard:(NSDictionary *)entry
                      width:(CGFloat)width height:(CGFloat)height
                    compact:(BOOL)compact update:(BOOL)isUpdate;
- (LCNPSBCardView *)recentCard:(NSDictionary *)row
                         width:(CGFloat)width height:(CGFloat)height
                       compact:(BOOL)compact;
- (void)handlePillTapForEntry:(NSDictionary *)entry;
- (void)showToast:(NSString *)text;
- (void)showCopyToast:(NSString *)text;
- (void)finishSourceDragInTable:(UITableView *)table cancelled:(BOOL)cancelled;
- (void)updateSourceDragInTable:(UITableView *)table point:(CGPoint)point;
- (void)buildRow:(NSDictionary *)row inView:(UIView *)view
           width:(CGFloat)width height:(CGFloat)height page:(NSInteger)page;
- (BOOL)beginSourceDragInTable:(UITableView *)table point:(CGPoint)point;
- (void)sourceDragScrollTick;
@end

@implementation LCNPSourcesViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    [self lcnp_installEdgeSwipeBackWithTarget:self
                                       action:@selector(backToDesktop)];
    _store = [LCNPSBStore sharedStore];
    [_store loadIfNeeded];
    _page = 0;
    _dockSelectedPage = -1;
    _selectedKeys = [NSMutableSet set];
    _searchText = @"";
    _revealLimit = 120;
    // 最近更新默认展开（保持原样），点 disclosure 卡可收起，
    // 与下方已是最新/已忽略同款；后两者默认收起不变。
    _showRecentUpdates = YES;
    _pageViews = [NSMutableArray array];
    _tables = [NSMutableArray array];
    _rowsByPage = [@[@[], @[], @[], @[]] mutableCopy];
    _sortButtons = [NSMutableArray array];
    _layoutButtons = [NSMutableArray array];
    self.view.backgroundColor = [UIColor systemGroupedBackgroundColor];
    NSArray<NSString *> *titles = @[@"源页", @"应用", @"更新", @"下载"];
    for (NSInteger i = 0; i < 4; i++) {
        UIView *pageView = [self buildPage:i title:titles[i]];
        pageView.alpha = i == 0 ? 1.0 : 0.0;
        pageView.hidden = i != 0;
        [self.view addSubview:pageView];
        [_pageViews addObject:pageView];
    }
    [self buildDock];
    [self buildBatchBar];
    [[NSNotificationCenter defaultCenter] addObserver:self
        selector:@selector(storeChanged)
            name:LCNPSBChangedNotification object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
        selector:@selector(appDidBecomeActive)
            name:UIApplicationDidBecomeActiveNotification object:nil];
    [self reloadAll];
    [_store autoRefreshIfNeeded];
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [_reloadTimer invalidate];
}

- (void)traitCollectionDidChange:(UITraitCollection *)previous {
    [super traitCollectionDidChange:previous];
    // 日夜间切换：底部栏/批量栏是写死明暗色，手动跟上；
    // 其余系统动态色与卡片由 UIKit 自动适配，列表重刷一遍保底。
    if (previous == nil ||
        previous.userInterfaceStyle ==
            self.traitCollection.userInterfaceStyle) {
        return;
    }
    // 底部栏/批量栏实色系统动态色底，
    // 日夜间由动态色自动适配，不写死明暗底色。
    [self refreshDock];
    [self reloadAll];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self.navigationController setNavigationBarHidden:YES animated:animated];
    [self lcnp_installEdgeSwipeBackWithTarget:self
                                       action:@selector(backToDesktop)];
    [_store refreshInstalled];
    [_store autoRefreshIfNeeded];
    [self reloadAll];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    BOOL popping = self.isMovingFromParentViewController;
    if (popping) {
        [self.navigationController setNavigationBarHidden:NO animated:animated];
    }
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    for (UIView *pageView in _pageViews) pageView.frame = self.view.bounds;
    CGFloat width = self.view.bounds.size.width;
    CGFloat height = self.view.bounds.size.height;
    CGFloat dockWidth = MIN(width - 24.0, 420.0);
    CGFloat bottom = self.view.safeAreaInsets.bottom;
    // 底部栏收紧：距底 24→8→2（安全区外再留 2），栏高
    // 64→56，栏内按钮上下内边距 6→4、左右 4→3。
    _dockView.frame = CGRectMake((width - dockWidth) / 2.0,
                                 height - bottom - 2.0 - 56.0, dockWidth, 56.0);
    CGFloat itemWidth = dockWidth / 4.0;
    for (NSInteger i = 0; i < (NSInteger)_dockButtons.count; i++) {
        _dockButtons[i].frame = CGRectMake(i * itemWidth + 3.0, 4.0,
                                           itemWidth - 6.0, 48.0);
    }
    UIButton *updates = _dockButtons.count > 2 ? _dockButtons[2] : nil;
    if (updates != nil) {
        CGFloat badgeWidth = _dockBadge.text.length > 2 ? 26.0 : 20.0;
        _dockBadge.frame = CGRectMake(CGRectGetMaxX(updates.frame) - badgeWidth - 2.0,
                                      CGRectGetMinY(updates.frame) - 2.0, badgeWidth, 16.0);
    }
    _batchBar.frame = CGRectMake(16.0, CGRectGetMinY(_dockView.frame) - 62.0,
                                 width - 32.0, 52.0);
    [_dockView bringSubviewToFront:_dockBadge];
    // 四页列表滑到底时最后一行不被悬浮底部栏压住：底部
    // 内边距按栏实际占用（栏高 56 + 栏下间距 2 + 安全区，
    // 批量栏可见时再加 62）+ 16 间距动态算。旧写死 120
    // 小于旧栏占用（安全区 34 时为 122），最后一行胶囊按钮
    // 滑到底仍被栏遮住。contentInsetAdjustmentBehavior
    // 已关自动叠加，这里给多少就是多少，不重复算安全区。
    CGFloat occupied = height - CGRectGetMinY(_dockView.frame);
    if (!_batchBar.hidden) occupied += 62.0;
    CGFloat bottomInset = occupied + 16.0;
    for (UITableView *table in _tables) {
        if (fabs(table.contentInset.bottom - bottomInset) < 0.5) continue;
        UIEdgeInsets inset = table.contentInset;
        inset.bottom = bottomInset;
        table.contentInset = inset;
        table.verticalScrollIndicatorInsets = inset;
    }
    if (_tables.count > 0 && _coverBannerView != nil) {
        CGFloat bannerH = MIN(190.0, MAX(130.0, (width - 32.0) * 0.44)) + 12.0;
        if (fabs(_coverBannerView.frame.size.width - width) > 0.5 ||
            fabs(_coverBannerView.frame.size.height - bannerH) > 0.5) {
            _coverBannerView.frame = CGRectMake(0, 0, width, bannerH);
            _tables[0].tableHeaderView = _coverBannerView;
            [self layoutCoverBanner];
        }
    }
    [self layoutChips];
}

- (void)appDidBecomeActive {
    [_store refreshInstalled];
    [_store autoRefreshIfNeeded];
    [_store checkPendingDispatches];
}

- (void)lcnp_refreshPage {
    [_store loadIfNeeded];
    [_store refreshInstalled];
    [self reloadAll];
}

- (void)refreshAllSourcesWithCompletion:
    (void (^)(BOOL, NSString *))completion {
    [_store refreshAllForce:YES
                 withResult:^(BOOL success, NSString *errorMessage) {
        if (completion != nil) completion(success, errorMessage);
    }];
}

- (void)performUpdateActionForBundleID:(NSString *)bundleID
                               version:(NSString *)version
                            completion:(void (^)(NSDictionary *,
                                                 NSString *))completion {
    [self performUpdateActionForBundleID:bundleID
                                 version:version
                               updateKey:nil
                              folderName:nil
                              completion:completion];
}

/// 商店单行转交（带 updateKey/文件夹精确找条目）与状态查询、
/// 全部更新批量入队：商店页经此桥直达共享源管理，不逐行连点。
- (void)performUpdateActionForBundleID:(NSString *)bundleID
                               version:(NSString *)version
                             updateKey:(NSString *)updateKey
                            folderName:(NSString *)folderName
                            completion:(void (^)(NSDictionary *,
                                                 NSString *))completion {
    if (_store == nil) _store = [LCNPSBStore sharedStore];
    [_store performVisibleUpdateActionForBundleID:bundleID
                                          version:version
                                        updateKey:updateKey
                                       folderName:folderName
                                       completion:completion];
}

- (NSDictionary *)updateDownloadStateForBundleID:(NSString *)bundleID
                                         version:(NSString *)version {
    return [self updateDownloadStateForBundleID:bundleID
                                        version:version
                                      updateKey:nil
                                     folderName:nil];
}

- (NSDictionary *)updateDownloadStateForBundleID:(NSString *)bundleID
                                         version:(NSString *)version
                                       updateKey:(NSString *)updateKey
                                      folderName:(NSString *)folderName {
    if (_store == nil) _store = [LCNPSBStore sharedStore];
    return [_store visibleUpdateDownloadStateForBundleID:bundleID
                                                 version:version
                                               updateKey:updateKey
                                              folderName:folderName];
}

- (void)enqueueAllVisibleUpdatesWithCompletion:
    (void (^)(NSInteger, NSString *))completion {
    if (_store == nil) _store = [LCNPSBStore sharedStore];
    [_store enqueueAllVisibleUpdatesWithCompletion:completion];
}

- (void)pauseAllVisibleUpdatesWithCompletion:(nullable void (^)(NSInteger paused, NSString *_Nullable errorMessage))completion {
    if (_store == nil) _store = [LCNPSBStore sharedStore];
    [_store pauseAllVisibleUpdatesWithCompletion:completion];
}

- (NSDictionary *)visibleUpdateActivitySummary {
    if (_store == nil) _store = [LCNPSBStore sharedStore];
    return [_store visibleUpdateActivitySummary];
}

+ (NSArray<NSDictionary *> *)desktopInstallStatesSnapshot {
    return [[LCNPSBStore sharedStore] desktopInstallStatesSnapshot];
}

- (void)cancelUpdateJobID:(NSString *)jobID {
    if (_store == nil) _store = [LCNPSBStore sharedStore];
    [_store cancelUpdateJobID:jobID];
}

/// 商店长按「忽略此应用/跳过此版本」桥：与源页同一可见
/// 候选快照定位、同一身份键记录，商店行与源页更新行
/// 同轮一起消失。completion 回 nil 表示已生效。
- (void)ignoreVisibleUpdateForBundleID:(NSString *)bundleID
                               version:(NSString *)version
                             updateKey:(NSString *)updateKey
                            folderName:(NSString *)folderName
                            completion:(void (^)(NSString *))completion {
    if (_store == nil) _store = [LCNPSBStore sharedStore];
    [_store ignoreVisibleUpdateForBundleID:bundleID
                                   version:version
                                 updateKey:updateKey
                                folderName:folderName
                                completion:completion];
}
- (void)skipVisibleUpdateForBundleID:(NSString *)bundleID
                             version:(NSString *)version
                           updateKey:(NSString *)updateKey
                          folderName:(NSString *)folderName
                          completion:(void (^)(NSString *))completion {
    if (_store == nil) _store = [LCNPSBStore sharedStore];
    [_store skipVisibleUpdateForBundleID:bundleID
                                 version:version
                               updateKey:updateKey
                              folderName:folderName
                              completion:completion];
}

- (void)toggleUpdateJobID:(NSString *)jobID {
    if (_store == nil) _store = [LCNPSBStore sharedStore];
    [_store toggleUpdateJobID:jobID];
}

#pragma mark 页面骨架

- (UIButton *)circleButton:(NSString *)symbol action:(SEL)action {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeCustom];
    LCNPSBStyleNeutralButton(button, 19.0);
    button.tintColor = [UIColor labelColor];
    [button setImage:LCNPSBSymbol(symbol, 17.0, nil)
            forState:UIControlStateNormal];
    if (action != NULL) {
        [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    }
    return button;
}

- (UIButton *)capsuleButton:(NSString *)title action:(SEL)action {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeCustom];
    LCNPSBStyleNeutralButton(button, 19.0);
    button.contentEdgeInsets = UIEdgeInsetsMake(0, 12, 0, 12);
    [button setTitle:title forState:UIControlStateNormal];
    [button setTitleColor:[UIColor labelColor] forState:UIControlStateNormal];
    button.titleLabel.font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightSemibold];
    if (action != NULL) {
        [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    }
    return button;
}

- (UIView *)buildPage:(NSInteger)page title:(NSString *)title {
    UIView *pageView = [[UIView alloc] initWithFrame:CGRectZero];
    pageView.backgroundColor = [UIColor clearColor];
    CGFloat top = 54.0;
    // 顶栏（固定 42 高，四页大标题基线对齐）
    UIButton *back = [self circleButton:@"chevron.left"
                                      action:@selector(backToDesktop)];
    back.frame = CGRectMake(16.0, top, 38.0, 38.0);
    [pageView addSubview:back];
    CGFloat titleY = top + 46.0;
    UILabel *titleLabel = LCNPSBLabel(title, 38.0, UIFontWeightBold,
                                      [UIColor labelColor]);
    titleLabel.frame = CGRectMake(20.0, titleY, 260.0, 46.0);
    titleLabel.adjustsFontSizeToFitWidth = YES;
    titleLabel.minimumScaleFactor = 0.75;
    [pageView addSubview:titleLabel];
    CGFloat extraY = titleY + 52.0;
    CGFloat tableY = extraY;
    if (page == 0) {
        _editButton = [self capsuleButton:@"编辑" action:@selector(toggleEditSources)];
        _editButton.frame = CGRectMake(0, top, 64.0, 38.0);
        _editButton.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
        [pageView addSubview:_editButton];
        UIButton *plus = [self circleButton:@"plus" action:NULL];
        plus.frame = CGRectMake(0, top, 38.0, 38.0);
        plus.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
        plus.showsMenuAsPrimaryAction = YES;
        __weak typeof(self) weakSelf = self;
        plus.menu = [UIMenu menuWithTitle:@"" children:@[
            [UIAction actionWithTitle:@"添加源" image:LCNPSBSymbol(@"plus", 14, nil)
                           identifier:nil handler:^(__kindof UIAction *action) {
                [weakSelf presentAddSource];
            }],
            [UIAction actionWithTitle:@"导入已添加的源"
                                image:LCNPSBSymbol(@"square.and.arrow.down", 14, nil)
                           identifier:nil handler:^(__kindof UIAction *action) {
                [weakSelf importHostSources];
            }],
        ]];
        [pageView addSubview:plus];
        objc_setAssociatedObject(pageView, @"plusButton", plus,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    } else if (page == 1 || page == 2 || page == 3) {
        if (page == 1) {
            UIButton *sort = [self capsuleButton:@"默认顺序"
                                               action:NULL];
            sort.showsMenuAsPrimaryAction = YES;
            sort.menu = [_store sortMenu];
            sort.frame = CGRectMake(0, top, 96.0, 38.0);
            sort.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
            [pageView addSubview:sort];
            [_sortButtons addObject:sort];
            _selectButton = [UIButton buttonWithType:UIButtonTypeCustom];
            LCNPSBStyleNeutralButton(_selectButton, 18.0);
            _selectButton.tintColor = [UIColor labelColor];
            [_selectButton setImage:LCNPSBSymbol(@"circle", 24.0, nil)
                forState:UIControlStateNormal];
            _selectButton.frame = CGRectMake(0, titleY + 8.0, 36.0, 36.0);
            _selectButton.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
            [_selectButton addTarget:self action:@selector(toggleSelecting)
                    forControlEvents:UIControlEventTouchUpInside];
            [pageView addSubview:_selectButton];
            // 搜索框 + 源筛选 chips
            UIView *searchBox = [[UIView alloc] initWithFrame:CGRectZero];
            LCNPSBApplyFlatStyle(searchBox, 14.0,
                [UIColor secondarySystemGroupedBackgroundColor]);
            searchBox.tag = 9001;
            [pageView addSubview:searchBox];
            UIImageView *magnifier = [[UIImageView alloc]
                initWithImage:LCNPSBSymbol(@"magnifyingglass", 15.0, nil)];
            magnifier.tintColor = [UIColor secondaryLabelColor];
            magnifier.frame = CGRectMake(12.0, 14.0, 18.0, 18.0);
            [searchBox addSubview:magnifier];
            _searchField = [[UITextField alloc] initWithFrame:CGRectZero];
            _searchField.placeholder = @"搜索应用";
            _searchField.font = [UIFont systemFontOfSize:16.0];
            _searchField.clearButtonMode = UITextFieldViewModeWhileEditing;
            _searchField.returnKeyType = UIReturnKeySearch;
            _searchField.delegate = self;
            _searchField.tag = 9002;
            [_searchField addTarget:self action:@selector(searchChanged)
                   forControlEvents:UIControlEventEditingChanged];
            [searchBox addSubview:_searchField];
            _chipsScroll = [[UIScrollView alloc] initWithFrame:CGRectZero];
            _chipsScroll.showsHorizontalScrollIndicator = NO;
            // 源导航只在默认对齐范围（左右各留 16，同搜索框/下方卡片）内横滑：
            // 视口本身内缩并裁剪，关回弹，标签不贴边、不滑出界。
            _chipsScroll.clipsToBounds = YES;
            _chipsScroll.bounces = NO;
            _chipsScroll.alwaysBounceHorizontal = NO;
            _chipsScroll.contentInset = UIEdgeInsetsZero;
            _chipsScroll.tag = 9003;
            [pageView addSubview:_chipsScroll];
            tableY = extraY + 46.0 + 8.0 + 42.0 + 6.0;
        }
        if (page == 3) {
            UIButton *importButton = LCNPSBBlueCapsule(@"导入安装", @"square.and.arrow.down");
            // 导入/链接两按钮跟随主题色（同导航选中色），白字白图标不变。
            importButton.backgroundColor = LCNPSBNavigationAccentColor();
            importButton.tag = 9006;
            [importButton addTarget:self action:@selector(importLocalFiles)
                   forControlEvents:UIControlEventTouchUpInside];
            [pageView addSubview:importButton];
            UIButton *linkButton = LCNPSBBlueCapsule(@"链接下载", @"link");
            linkButton.backgroundColor = LCNPSBNavigationAccentColor();
            linkButton.tag = 9007;
            [linkButton addTarget:self action:@selector(presentLinkDownload)
                 forControlEvents:UIControlEventTouchUpInside];
            [pageView addSubview:linkButton];
            UIButton *clearButton = [self capsuleButton:@"清除已完成"
                                                      action:@selector(clearFinished)];
            clearButton.tag = 9008;
            [pageView addSubview:clearButton];
            tableY = extraY + 46.0;
        }
        UIButton *layout = [self circleButton:@"square.grid.2x2"
                                            action:@selector(toggleLayout:)];
        layout.tag = page; // 按钮认自己那页，切换只动该页存值
        layout.frame = CGRectMake(0, top, 38.0, 38.0);
        layout.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
        [pageView addSubview:layout];
        [_layoutButtons addObject:layout];
    }
    UITableView *table = [[UITableView alloc] initWithFrame:CGRectZero
                                                      style:UITableViewStylePlain];
    table.backgroundColor = [UIColor clearColor];
    table.separatorStyle = UITableViewCellSeparatorStyleNone;
    table.dataSource = self;
    table.delegate = self;
    table.tag = page;
    // 底部内边距在 viewDidLayoutSubviews 按底部栏实际占用
    // 动态设置；关自动安全区叠加防重复计算，120 仅作
    // 首次布局前的兜底值。
    table.contentInsetAdjustmentBehavior =
        UIScrollViewContentInsetAdjustmentNever;
    table.contentInset = UIEdgeInsetsMake(0, 0, 120.0, 0);
    table.verticalScrollIndicatorInsets = table.contentInset;
    table.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    UIRefreshControl *refresh = [[UIRefreshControl alloc] init];
    [refresh addTarget:self action:@selector(pullRefresh:)
      forControlEvents:UIControlEventValueChanged];
    table.refreshControl = refresh;
    table.frame = CGRectMake(0, tableY, 0, 0);
    table.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                             UIViewAutoresizingFlexibleHeight;
    [pageView addSubview:table];
    if (page == 0) {
        // 长按源卡只拖动换位，不弹菜单（源卡已关 context menu）。
        UILongPressGestureRecognizer *drag = [[UILongPressGestureRecognizer alloc]
            initWithTarget:self action:@selector(handleSourceDrag:)];
        drag.minimumPressDuration = 0.3;
        drag.allowableMovement = 1000.0;
        drag.cancelsTouchesInView = NO;
        [table addGestureRecognizer:drag];
    }
    if (page == 0) table.tableHeaderView = [self buildCoverBanner];
    [_tables addObject:table];
    // 顶部按钮靠右定位（autoresizing 左边距配合初始 frame 在 layout 时修正）
    objc_setAssociatedObject(pageView, @"tableY", @(tableY),
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return pageView;
}

/// 底部四项图标在上文字在下，逐项按实际图标/文字尺寸居中对齐。
- (void)centerDockButton:(UIButton *)button {
    CGSize imageSize = button.currentImage.size;
    NSString *title = [button titleForState:UIControlStateNormal] ?: @"";
    CGSize titleSize = [title sizeWithAttributes:
        @{NSFontAttributeName: button.titleLabel.font}];
    CGFloat spacing = 6.0;
    button.imageEdgeInsets = UIEdgeInsetsMake(
        -(titleSize.height + spacing), 0, 0, -titleSize.width);
    button.titleEdgeInsets = UIEdgeInsetsMake(
        0, -imageSize.width, -(imageSize.height + spacing), 0);
}


#pragma mark - 源首页封面横幅

- (NSURL *)coverBannerURL {
    NSURL *base = LCNPSBBaseDirectory();
    return base ? [base URLByAppendingPathComponent:@"CoverBanner.jpg"] : nil;
}

- (CGFloat)coverCornerRadius {
    // 圆角固定标准 20，旧圆角风格存值忽略。
    return 20.0;
}

- (UIView *)buildCoverBanner {
    UIView *container = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 320, 160)];
    container.backgroundColor = [UIColor clearColor];
    UIView *card = [[UIView alloc] initWithFrame:CGRectZero];
    card.tag = 9101;
    card.clipsToBounds = YES;
    card.layer.cornerRadius = [self coverCornerRadius];
    card.layer.cornerCurve = kCACornerCurveContinuous;
    card.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                            UIViewAutoresizingFlexibleHeight;
    [container addSubview:card];
    // 默认封面：照大哥截图同款观感自己程序绘制（深紫底+左大字
    // +三行卖点+右侧透明宝箱与漂浮应用图标光效），不复制原图素材。
    CAGradientLayer *gradient = [CAGradientLayer layer];
    gradient.colors = @[(id)[UIColor colorWithRed:0.10 green:0.02 blue:0.24 alpha:1].CGColor,
                        (id)[UIColor colorWithRed:0.27 green:0.05 blue:0.55 alpha:1].CGColor,
                        (id)[UIColor colorWithRed:0.45 green:0.10 blue:0.80 alpha:1].CGColor];
    gradient.locations = @[@0.0, @0.55, @1.0];
    gradient.startPoint = CGPointMake(0, 0);
    gradient.endPoint = CGPointMake(1, 1);
    gradient.name = @"coverGradient";
    [card.layer addSublayer:gradient];
    for (NSInteger i = 0; i < 3; i++) {
        CAShapeLayer *glow = [CAShapeLayer layer];
        glow.name = [NSString stringWithFormat:@"coverGlow%ld", (long)i];
        glow.fillColor = [UIColor colorWithRed:0.75 green:0.35 blue:1.0
                                          alpha:0.16].CGColor;
        [card.layer addSublayer:glow];
    }
    // 实体透明玻璃宝箱（照原图）：厚边亚克力箱体，箱口内腔
    // 深紫发光、盖子向右上掀开，前面/侧面/盖面各有玻璃填充
    // 与折射高光条，不是线框。十片顺序即绘制顺序：
    // 0 箱口内腔辉光椭圆 1 盖外板 2 盖内板 3 盖侧厚边
    // 4 箱口内腔 5 箱身右侧面 6 箱身前面 7 前面高光条
    // 8 盖面高光条 9 箱口厚边框。路径在 layoutCoverBanner
    // 按卡片尺寸计算。
    NSArray<UIColor *> *chestFills = @[
        [UIColor colorWithRed:0.85 green:0.40 blue:1.0 alpha:0.38],
        [UIColor colorWithRed:0.62 green:0.38 blue:1.0 alpha:0.34],
        [UIColor colorWithRed:0.45 green:0.22 blue:0.85 alpha:0.30],
        [UIColor colorWithRed:0.75 green:0.60 blue:1.0 alpha:0.42],
        [UIColor colorWithRed:0.30 green:0.08 blue:0.55 alpha:0.72],
        [UIColor colorWithRed:0.38 green:0.55 blue:1.0 alpha:0.34],
        [UIColor colorWithRed:0.58 green:0.40 blue:1.0 alpha:0.30],
        [UIColor colorWithWhite:1.0 alpha:0.30],
        [UIColor colorWithWhite:1.0 alpha:0.24],
        [UIColor clearColor],
    ];
    NSArray<UIColor *> *chestStrokes = @[
        [UIColor clearColor],
        [UIColor colorWithRed:0.92 green:0.85 blue:1.0 alpha:0.98],
        [UIColor colorWithRed:0.85 green:0.75 blue:1.0 alpha:0.75],
        [UIColor colorWithRed:0.95 green:0.90 blue:1.0 alpha:0.95],
        [UIColor colorWithRed:0.80 green:0.65 blue:1.0 alpha:0.65],
        [UIColor colorWithRed:0.88 green:0.80 blue:1.0 alpha:0.95],
        [UIColor colorWithRed:0.94 green:0.88 blue:1.0 alpha:0.98],
        [UIColor clearColor],
        [UIColor clearColor],
        [UIColor colorWithRed:0.96 green:0.90 blue:1.0 alpha:0.98],
    ];
    NSArray<NSNumber *> *chestWidths = @[@0.0, @2.6, @1.4, @2.0, @1.2,
                                         @2.4, @2.8, @0.0, @0.0, @3.0];
    for (NSInteger i = 0; i < (NSInteger)chestFills.count; i++) {
        CAShapeLayer *piece = [CAShapeLayer layer];
        piece.name = [NSString stringWithFormat:@"coverChest%ld", (long)i];
        piece.fillColor = chestFills[i].CGColor;
        piece.strokeColor = chestStrokes[i].CGColor;
        piece.lineWidth = chestWidths[i].doubleValue;
        piece.lineJoin = kCALineJoinRound;
        piece.shadowColor = [UIColor colorWithRed:0.70 green:0.30 blue:1.0
                                            alpha:1].CGColor;
        piece.shadowOpacity = i == 0 ? 0.95 : 0.65;
        piece.shadowRadius = i == 0 ? 16.0 : 9.0;
        piece.shadowOffset = CGSizeZero;
        [card.layer addSublayer:piece];
    }
    for (NSInteger i = 0; i < 10; i++) {
        CAShapeLayer *spark = [CAShapeLayer layer];
        spark.name = [NSString stringWithFormat:@"coverSpark%ld", (long)i];
        spark.fillColor = [UIColor colorWithWhite:1.0 alpha:0.75].CGColor;
        [card.layer addSublayer:spark];
    }
    // 漂浮应用图标：优先源里真实热门应用图标（iconURL 缓存），
    // 无图才用通用符号小方块兜底；位置/大小/倾角照原图从
    // 箱口漂浮散开，在 layoutCoverBanner 按比例排布。
    NSArray<NSString *> *iconSymbols = @[@"message.fill", @"music.note",
        @"bag.fill", @"play.fill", @"camera.fill", @"cloud.fill",
        @"heart.fill", @"gamecontroller.fill"];
    NSArray<UIColor *> *iconColors = @[
        [UIColor colorWithRed:0.15 green:0.75 blue:0.35 alpha:1],
        [UIColor colorWithRed:0.95 green:0.25 blue:0.35 alpha:1],
        [UIColor colorWithRed:0.98 green:0.55 blue:0.10 alpha:1],
        [UIColor colorWithRed:0.55 green:0.30 blue:0.95 alpha:1],
        [UIColor colorWithRed:0.98 green:0.80 blue:0.15 alpha:1],
        [UIColor colorWithRed:0.20 green:0.60 blue:0.98 alpha:1],
        [UIColor colorWithRed:0.95 green:0.35 blue:0.65 alpha:1],
        [UIColor colorWithRed:0.15 green:0.15 blue:0.20 alpha:1],
    ];
    for (NSInteger i = 0; i < (NSInteger)iconSymbols.count; i++) {
        UIView *icon = [[UIView alloc] initWithFrame:CGRectZero];
        icon.tag = 9200 + i;
        icon.backgroundColor = iconColors[i];
        icon.layer.cornerCurve = kCACornerCurveContinuous;
        icon.layer.shadowColor = [UIColor blackColor].CGColor;
        icon.layer.shadowOpacity = 0.35;
        icon.layer.shadowRadius = 6.0;
        icon.layer.shadowOffset = CGSizeMake(0, 3.0);
        UIImageView *glyph = [[UIImageView alloc]
            initWithImage:LCNPSBSymbol(iconSymbols[i], 18,
                                       [UIColor whiteColor])];
        glyph.contentMode = UIViewContentModeScaleAspectFit;
        [icon addSubview:glyph];
        // 真实应用图标盖在通用符号之上（refreshCoverIcons 从源
        // 热门应用 iconURL 走图标缓存加载）；无图/加载失败时
        // 露出下面的通用符号兜底。圆角裁切在 layoutCoverBanner。
        UIImageView *realIcon = [[UIImageView alloc] initWithFrame:CGRectZero];
        realIcon.contentMode = UIViewContentModeScaleAspectFill;
        realIcon.clipsToBounds = YES;
        realIcon.hidden = YES;
        [icon addSubview:realIcon];
        objc_setAssociatedObject(icon, @"coverFallbackColor",
                                 iconColors[i],
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [card addSubview:icon];
    }
    _coverImageView = [[UIImageView alloc] initWithFrame:CGRectZero];
    _coverImageView.contentMode = UIViewContentModeScaleAspectFill;
    _coverImageView.clipsToBounds = YES;
    _coverImageView.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                                       UIViewAutoresizingFlexibleHeight;
    [card addSubview:_coverImageView];
    // 只留一层 scrim：默认封面底部轻微渐隐，有图时随默认封面隐藏。
    CAGradientLayer *topScrim = [CAGradientLayer layer];
    topScrim.name = @"coverScrim";
    topScrim.colors = @[(id)[UIColor clearColor].CGColor,
                        (id)[UIColor colorWithWhite:0.0 alpha:0.18].CGColor];
    topScrim.startPoint = CGPointMake(0.5, 0.35);
    topScrim.endPoint = CGPointMake(0.5, 1.0);
    [card.layer addSublayer:topScrim];
    UILabel *name = LCNPSBLabel(@"好软件\n一站更新", 30.0, UIFontWeightBold,
                                [UIColor whiteColor]);
    name.tag = 9102;
    name.numberOfLines = 2;
    // 两行完整显示绝不省略号截断：按词换行 + 窄处自动缩字，
    // 字号与行高在 layoutCoverBanner 按卡片尺寸适配。
    name.lineBreakMode = NSLineBreakByWordWrapping;
    name.adjustsFontSizeToFitWidth = YES;
    name.minimumScaleFactor = 0.65;
    name.baselineAdjustment = UIBaselineAdjustmentAlignCenters;
    [card addSubview:name];
    UILabel *sub = LCNPSBLabel(@"· 多源聚合\n· 自动更新\n· 高速下载",
        13.0, UIFontWeightMedium,
        [UIColor colorWithWhite:1.0 alpha:0.92]);
    sub.tag = 9103;
    sub.numberOfLines = 3;
    sub.lineBreakMode = NSLineBreakByWordWrapping;
    sub.adjustsFontSizeToFitWidth = YES;
    sub.minimumScaleFactor = 0.70;
    [card addSubview:sub];
    // 点横幅换图/恢复默认（菜单），不挤压列表卡片规格。
    UIButton *tap = [UIButton buttonWithType:UIButtonTypeCustom];
    tap.tag = 9104;
    tap.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                           UIViewAutoresizingFlexibleHeight;
    tap.showsMenuAsPrimaryAction = YES;
    __weak typeof(self) weakSelf = self;
    tap.menu = [UIMenu menuWithTitle:@"封面横幅" children:@[
        [UIAction actionWithTitle:@"更换封面图片"
                            image:LCNPSBSymbol(@"photo", 14, nil)
                       identifier:nil
                          handler:^(__kindof UIAction *action) {
            [weakSelf pickCoverBannerImage];
        }],
        [UIAction actionWithTitle:@"恢复默认封面"
                            image:LCNPSBSymbol(@"arrow.counterclockwise", 14, nil)
                       identifier:nil
                          handler:^(__kindof UIAction *action) {
            [weakSelf restoreDefaultCoverBanner];
        }],
    ]];
    [card addSubview:tap];
    _coverBannerView = container;
    [self refreshCoverBanner];
    return container;
}

- (void)layoutCoverBanner {
    UIView *card = [_coverBannerView viewWithTag:9101];
    if (card == nil) return;
    CGFloat w = _coverBannerView.bounds.size.width;
    CGFloat h = _coverBannerView.bounds.size.height;
    card.frame = CGRectMake(16.0, 4.0, MAX(0, w - 32.0), MAX(0, h - 12.0));
    card.layer.cornerRadius = [self coverCornerRadius];
    CGFloat cw = CGRectGetWidth(card.bounds);
    CGFloat ch = CGRectGetHeight(card.bounds);
    for (CALayer *layer in card.layer.sublayers) {
        if ([layer.name isEqualToString:@"coverGradient"] ||
            [layer.name isEqualToString:@"coverScrim"]) {
            layer.frame = card.bounds;
        } else if ([layer.name hasPrefix:@"coverGlow"]) {
            NSInteger i = [[layer.name substringFromIndex:9] integerValue];
            CGFloat d = ch * (0.75 + i * 0.45);
            layer.frame = CGRectMake(cw * 0.72 - d * 0.5,
                                     ch * 0.42 - d * 0.5, d, d);
            ((CAShapeLayer *)layer).path =
                [UIBezierPath bezierPathWithOvalInRect:layer.bounds].CGPath;
        } else if ([layer.name hasPrefix:@"coverChest"]) {
            NSInteger i = [[layer.name substringFromIndex:10] integerValue];
            // 实体玻璃宝箱照原图透视：前面四角 A/B/C/D，纵深
            // 向右上偏移 v 得后四角 A'/B'/C'/D'；盖子铰链在
            // 后上边 A'-B'，向右上掀开，远边再偏移 u。
            // 坐标按卡片比例（iPhone 约 361x159），iPad 自适应。
            CGPoint A = CGPointMake(cw * 0.605, ch * 0.545);
            CGPoint B = CGPointMake(cw * 0.855, ch * 0.625);
            CGPoint C = CGPointMake(cw * 0.845, ch * 0.900);
            CGPoint D = CGPointMake(cw * 0.618, ch * 0.822);
            CGPoint v = CGPointMake(cw * 0.078, -ch * 0.085);
            CGPoint Ap = CGPointMake(A.x + v.x, A.y + v.y);
            CGPoint Bp = CGPointMake(B.x + v.x, B.y + v.y);
            CGPoint Cp = CGPointMake(C.x + v.x, C.y + v.y);
            CGPoint u = CGPointMake(cw * 0.040, -ch * 0.365);
            CGPoint App = CGPointMake(Ap.x + u.x, Ap.y + u.y);
            CGPoint Bpp = CGPointMake(Bp.x + u.x, Bp.y + u.y);
            // 盖内板：外板四角向重心内缩 12%，做出厚边层次。
            CGPoint lidCenter = CGPointMake(
                (Ap.x + Bp.x + Bpp.x + App.x) / 4.0,
                (Ap.y + Bp.y + Bpp.y + App.y) / 4.0);
            CGPoint (^inset)(CGPoint, CGFloat) =
                ^CGPoint(CGPoint point, CGFloat ratio) {
                return CGPointMake(point.x + (lidCenter.x - point.x) * ratio,
                                   point.y + (lidCenter.y - point.y) * ratio);
            };
            // 盖侧厚边：远边与铰链边各外推一小段。
            CGPoint t = CGPointMake(cw * 0.014, ch * 0.016);
            CGPoint BppT = CGPointMake(Bpp.x + t.x, Bpp.y + t.y);
            CGPoint BpT = CGPointMake(Bp.x + t.x, Bp.y + t.y);
            NSArray<NSArray<NSValue *> *> *polys = @[
                // 0 箱口内腔辉光（椭圆，下方单独处理）
                @[],
                // 1 盖外板
                @[[NSValue valueWithCGPoint:Ap], [NSValue valueWithCGPoint:Bp],
                  [NSValue valueWithCGPoint:Bpp], [NSValue valueWithCGPoint:App]],
                // 2 盖内板
                @[[NSValue valueWithCGPoint:inset(Ap, 0.14)],
                  [NSValue valueWithCGPoint:inset(Bp, 0.14)],
                  [NSValue valueWithCGPoint:inset(Bpp, 0.14)],
                  [NSValue valueWithCGPoint:inset(App, 0.14)]],
                // 3 盖侧厚边
                @[[NSValue valueWithCGPoint:Bp], [NSValue valueWithCGPoint:Bpp],
                  [NSValue valueWithCGPoint:BppT], [NSValue valueWithCGPoint:BpT]],
                // 4 箱口内腔（深紫，图标从这里漂出）
                @[[NSValue valueWithCGPoint:A], [NSValue valueWithCGPoint:B],
                  [NSValue valueWithCGPoint:Bp], [NSValue valueWithCGPoint:Ap]],
                // 5 箱身右侧面
                @[[NSValue valueWithCGPoint:B], [NSValue valueWithCGPoint:C],
                  [NSValue valueWithCGPoint:Cp], [NSValue valueWithCGPoint:Bp]],
                // 6 箱身前面
                @[[NSValue valueWithCGPoint:A], [NSValue valueWithCGPoint:B],
                  [NSValue valueWithCGPoint:C], [NSValue valueWithCGPoint:D]],
                // 7 前面折射高光条（斜向窄带）
                @[[NSValue valueWithCGPoint:CGPointMake(cw * 0.660, ch * 0.575)],
                  [NSValue valueWithCGPoint:CGPointMake(cw * 0.700, ch * 0.588)],
                  [NSValue valueWithCGPoint:CGPointMake(cw * 0.665, ch * 0.855)],
                  [NSValue valueWithCGPoint:CGPointMake(cw * 0.632, ch * 0.842)]],
                // 8 盖面折射高光条
                @[[NSValue valueWithCGPoint:CGPointMake(cw * 0.760, ch * 0.155)],
                  [NSValue valueWithCGPoint:CGPointMake(cw * 0.792, ch * 0.168)],
                  [NSValue valueWithCGPoint:CGPointMake(cw * 0.765, ch * 0.430)],
                  [NSValue valueWithCGPoint:CGPointMake(cw * 0.738, ch * 0.418)]],
                // 9 箱口厚边框（只描边）
                @[[NSValue valueWithCGPoint:A], [NSValue valueWithCGPoint:B],
                  [NSValue valueWithCGPoint:Bp], [NSValue valueWithCGPoint:Ap]],
            ];
            layer.frame = card.bounds;
            if (i == 0) {
                CGRect glowRect = CGRectMake(cw * 0.615, ch * 0.400,
                                             cw * 0.300, ch * 0.300);
                ((CAShapeLayer *)layer).path =
                    [UIBezierPath bezierPathWithOvalInRect:glowRect].CGPath;
            } else {
                UIBezierPath *path = [UIBezierPath bezierPath];
                NSArray<NSValue *> *points = polys[MIN(i, 9)];
                [path moveToPoint:points[0].CGPointValue];
                for (NSUInteger p = 1; p < points.count; p++) {
                    [path addLineToPoint:points[p].CGPointValue];
                }
                [path closePath];
                ((CAShapeLayer *)layer).path = path.CGPath;
            }
        } else if ([layer.name hasPrefix:@"coverSpark"]) {
            NSInteger i = [[layer.name substringFromIndex:10] integerValue];
            // 固定伪随机散布在右半光效区，避免每次布局跳动。
            CGFloat fx = 0.52 + ((i * 37) % 44) / 100.0;
            CGFloat fy = 0.08 + ((i * 53) % 78) / 100.0;
            CGFloat d = 2.0 + (i % 3);
            layer.frame = CGRectMake(cw * fx, ch * fy, d, d);
            ((CAShapeLayer *)layer).path =
                [UIBezierPath bezierPathWithOvalInRect:layer.bounds].CGPath;
        }
    }
    // 漂浮图标照原图：从箱口漂出向左上散开，大图标压箱口
    // 左侧与前面左下，小图标沿弧线拖尾到左上，大小/倾角各异。
    NSArray<NSArray<NSNumber *> *> *iconLayout = @[
        @[@0.538, @0.488, @0.300, @-0.10], @[@0.622, @0.672, @0.258, @0.12],
        @[@0.652, @0.332, @0.208, @0.06],  @[@0.722, @0.208, @0.168, @-0.08],
        @[@0.664, @0.142, @0.138, @0.10],  @[@0.596, @0.202, @0.118, @-0.14],
        @[@0.550, @0.302, @0.098, @0.08],  @[@0.708, @0.642, @0.152, @0.14],
    ];
    for (NSInteger i = 0; i < (NSInteger)iconLayout.count; i++) {
        UIView *icon = [card viewWithTag:9200 + i];
        if (icon == nil) continue;
        CGFloat size = ch * iconLayout[i][2].doubleValue;
        icon.transform = CGAffineTransformIdentity;
        icon.frame = CGRectMake(cw * iconLayout[i][0].doubleValue - size / 2,
                                ch * iconLayout[i][1].doubleValue - size / 2,
                                size, size);
        icon.layer.cornerRadius = size * 0.24;
        icon.transform = CGAffineTransformMakeRotation(
            iconLayout[i][3].doubleValue);
        UIImageView *glyph = icon.subviews.firstObject;
        glyph.frame = CGRectInset(icon.bounds, size * 0.22, size * 0.22);
        if (icon.subviews.count > 1) {
            UIImageView *realIcon = icon.subviews[1];
            realIcon.frame = icon.bounds;
            realIcon.layer.cornerRadius = size * 0.24;
            realIcon.layer.cornerCurve = kCACornerCurveContinuous;
        }
    }
    _coverImageView.frame = card.bounds;
    UILabel *name = [card viewWithTag:9102];
    UILabel *sub = [card viewWithTag:9103];
    // 标题两行完整显示：字号同时受卡高与文本宽约束（最长行
    // 「一站更新」四字全角宽），框高按两行行高+行距给足，
    // 不再因框高不足被截成一行省略号。
    CGFloat textW = cw * 0.40;
    CGFloat titleSize = MIN(MIN(32.0, ch * 0.178), textW / 4.08);
    UIFont *titleFont = [UIFont systemFontOfSize:titleSize
                                          weight:UIFontWeightBold];
    name.font = titleFont;
    NSMutableParagraphStyle *titleStyle =
        [[NSMutableParagraphStyle alloc] init];
    titleStyle.lineSpacing = titleSize * 0.16;
    titleStyle.lineBreakMode = NSLineBreakByWordWrapping;
    name.attributedText = [[NSAttributedString alloc]
        initWithString:@"好软件\n一站更新"
            attributes:@{NSFontAttributeName: titleFont,
                         NSForegroundColorAttributeName: [UIColor whiteColor],
                         NSParagraphStyleAttributeName: titleStyle}];
    CGFloat titleH = titleFont.lineHeight * 2.0 + titleStyle.lineSpacing + 2.0;
    name.frame = CGRectMake(20.0, ch * 0.065, textW, titleH);
    CGFloat subSize = MIN(13.5, ch * 0.080);
    UIFont *subFont = [UIFont systemFontOfSize:subSize
                                        weight:UIFontWeightMedium];
    sub.font = subFont;
    NSMutableParagraphStyle *subStyle =
        [[NSMutableParagraphStyle alloc] init];
    subStyle.lineSpacing = subSize * 0.42;
    subStyle.lineBreakMode = NSLineBreakByWordWrapping;
    sub.attributedText = [[NSAttributedString alloc]
        initWithString:@"· 多源聚合\n· 自动更新\n· 高速下载"
            attributes:@{NSFontAttributeName: subFont,
                         NSForegroundColorAttributeName:
                             [UIColor colorWithWhite:1.0 alpha:0.92],
                         NSParagraphStyleAttributeName: subStyle}];
    CGFloat subH = subFont.lineHeight * 3.0 + subStyle.lineSpacing * 2.0 + 2.0;
    CGFloat subY = MIN(ch - subH - ch * 0.055,
                       CGRectGetMaxY(name.frame) + ch * 0.045);
    sub.frame = CGRectMake(20.0, subY, textW, subH);
    UIButton *tap = [card viewWithTag:9104];
    tap.frame = card.bounds;
}

/// 封面下采样到横幅尺寸（最长边 1200px）：原图全尺寸
/// 落盘/解码浪费磁盘与内存，横幅显示用不到。
- (UIImage *)downsampledCoverImageFromData:(NSData *)data {
    if (data.length == 0) return nil;
    CGImageSourceRef source =
        CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    if (source == NULL) return [UIImage imageWithData:data];
    NSDictionary *options = @{
        (id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
        (id)kCGImageSourceThumbnailMaxPixelSize: @1200,
        (id)kCGImageSourceCreateThumbnailWithTransform: @YES,
    };
    CGImageRef imageRef = CGImageSourceCreateThumbnailAtIndex(
        source, 0, (__bridge CFDictionaryRef)options);
    CFRelease(source);
    if (imageRef == NULL) return [UIImage imageWithData:data];
    UIImage *image = [UIImage imageWithCGImage:imageRef];
    CFRelease(imageRef);
    return image;
}

/// 封面优先级：自定义图 > 第一个启用源的 headerImage
/// （源自带封面，缓存落盘）> 程序绘制默认封面。
- (NSString *)coverHeaderImageURLString {
    for (NSDictionary *record in _store.records ?: @[]) {
        if (!LCNPSBBool(record[@"enabled"], YES)) continue;
        NSString *header = LCNPSBString(
            _store.metadata[record[@"id"]][@"headerImage"]);
        if (header.length > 0) return header;
    }
    return nil;
}

- (NSURL *)coverHeaderCacheURLForURLString:(NSString *)urlString {
    NSURL *base = LCNPSBBaseDirectory();
    if (base == nil || urlString.length == 0) return nil;
    NSString *name = [NSString stringWithFormat:@"CoverHeader-%@.jpg",
        LCNPSBHashID(@"", urlString)];
    return [base URLByAppendingPathComponent:name];
}

/// 有自定义/header 图时隐藏程序绘制的默认封面（深紫底/大字/宝箱），
/// 只显示图片本身；无图才露出默认封面。
- (void)setDefaultCoverVisible:(BOOL)visible {
    UIView *card = [_coverBannerView viewWithTag:9101];
    if (card == nil) return;
    for (CALayer *layer in card.layer.sublayers) {
        if ([layer.name hasPrefix:@"cover"]) layer.hidden = !visible;
    }
    for (UIView *subview in card.subviews) {
        if (subview.tag == 9102 || subview.tag == 9103 ||
            (subview.tag >= 9200 && subview.tag < 9210)) {
            subview.hidden = !visible;
        }
    }
}

/// 漂浮图标取源里真实热门应用图标：目录条目按知名应用名
/// 优先、多源都有（alternates 多）加权排序，去重后取前 8
/// 个 iconURL 走现有图标缓存（内存+磁盘）加载；无图/加载
/// 失败保留通用符号兜底。目录未就绪时先兜底，reloadAll
/// 每次刷新封面时重选，签名不变不重复加载。
- (void)refreshCoverIcons {
    UIView *card = [_coverBannerView viewWithTag:9101];
    if (card == nil) return;
    NSArray<NSString *> *famous = @[
        @"微信", @"抖音", @"支付宝", @"QQ", @"淘宝", @"拼多多",
        @"小红书", @"哔哩哔哩", @"bilibili", @"京东", @"微博",
        @"网易云音乐", @"QQ音乐", @"美团", @"高德地图", @"百度",
        @"快手", @"知乎", @"闲鱼", @"王者荣耀", @"和平精英",
        @"原神", @"爱奇艺", @"腾讯视频", @"优酷", @"芒果TV",
        @"饿了么", @"得物", @"夸克", @"UC浏览器", @"滴滴",
        @"携程", @"同程", @"链家", @"贝壳", @"豆瓣", @"虎扑",
        @"Keep", @"薄荷", @"醒图", @"剪映", @"美图秀秀",
    ];
    NSMutableArray<NSDictionary *> *scored = [NSMutableArray array];
    for (NSDictionary *entry in _store.catalog ?: @[]) {
        if (entry[@"junkReason"] != nil) continue;
        NSDictionary *app = entry[@"app"];
        NSString *iconURL = LCNPSBString(app[@"iconURL"]);
        NSString *name = LCNPSBString(app[@"name"]);
        if (iconURL.length == 0 || name.length == 0) continue;
        NSURL *url = [NSURL URLWithString:iconURL];
        NSString *scheme = url.scheme.lowercaseString;
        if (![scheme isEqualToString:@"https"] &&
            ![scheme isEqualToString:@"http"]) continue;
        NSInteger score = (NSInteger)[entry[@"alternates"] count] * 30;
        NSString *famousKey = nil;
        for (NSUInteger f = 0; f < famous.count; f++) {
            if ([name rangeOfString:famous[f]
                            options:NSCaseInsensitiveSearch].location !=
                NSNotFound) {
                score += 1000 - (NSInteger)f * 10;
                famousKey = famous[f];
                break;
            }
        }
        [scored addObject:@{@"score": @(score),
                            @"iconURL": iconURL,
                            @"bundleID": app[@"bundleIdentifier"] ?: @"",
                            @"famousKey": famousKey ?: @""}];
    }
    [scored sortUsingComparator:
        ^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [b[@"score"] compare:a[@"score"]];
    }];
    NSMutableArray<NSString *> *urls = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (NSDictionary *item in scored) {
        if (urls.count >= 8) break;
        NSString *bundleID = item[@"bundleID"];
        NSString *famousKey = item[@"famousKey"];
        if ([seen containsObject:item[@"iconURL"]] ||
            (bundleID.length > 0 && [seen containsObject:bundleID]) ||
            (famousKey.length > 0 && [seen containsObject:famousKey])) {
            continue;
        }
        [seen addObject:item[@"iconURL"]];
        if (bundleID.length > 0) [seen addObject:bundleID];
        if (famousKey.length > 0) [seen addObject:famousKey];
        [urls addObject:item[@"iconURL"]];
    }
    NSString *signature = [urls componentsJoinedByString:@"|"];
    if ([signature isEqualToString:_coverIconSignature ?: @""]) return;
    _coverIconSignature = signature;
    for (NSInteger i = 0; i < 8; i++) {
        UIView *icon = [card viewWithTag:9200 + i];
        if (icon == nil || icon.subviews.count < 2) continue;
        UIImageView *glyph = icon.subviews.firstObject;
        UIImageView *realIcon = icon.subviews[1];
        UIColor *fallback = objc_getAssociatedObject(icon,
                                                     @"coverFallbackColor");
        // 先回兜底，真实图标到手再盖上，防旧图串位。
        realIcon.image = nil;
        realIcon.hidden = YES;
        glyph.hidden = NO;
        icon.backgroundColor = fallback;
        if (i >= (NSInteger)urls.count) continue;
        NSString *iconURL = urls[i];
        __weak typeof(self) weakSelf = self;
        __weak UIView *weakIcon = icon;
        [[LCNPSBIconCache sharedCache] loadImageForURLString:iconURL
                                                  completion:^(UIImage *image) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            UIView *strongIcon = weakIcon;
            if (strongSelf == nil || strongIcon == nil || image == nil) return;
            if (![strongSelf.coverIconSignature isEqualToString:signature]) return;
            if (strongIcon.subviews.count < 2) return;
            UIImageView *strongGlyph = strongIcon.subviews.firstObject;
            UIImageView *strongReal = strongIcon.subviews[1];
            strongReal.image = image;
            strongReal.hidden = NO;
            strongGlyph.hidden = YES;
            strongIcon.backgroundColor = [UIColor clearColor];
        }];
    }
}

- (void)refreshCoverBanner {
    [self refreshCoverIcons];
    // 1) 自定义图最高优先。
    NSURL *url = [self coverBannerURL];
    NSData *data = url ? [NSData dataWithContentsOfURL:url] : nil;
    UIImage *custom = [self downsampledCoverImageFromData:data];
    if (custom != nil) {
        _coverImageView.image = custom;
        _coverImageView.hidden = NO;
        [self setDefaultCoverVisible:NO];
        [self layoutCoverBanner];
        return;
    }
    // 2) 第一个启用源的 headerImage，缓存命中直接显示。
    NSString *header = [self coverHeaderImageURLString];
    NSURL *cacheURL = [self coverHeaderCacheURLForURLString:header];
    NSData *cached = cacheURL ? [NSData dataWithContentsOfURL:cacheURL] : nil;
    UIImage *headerImage = [self downsampledCoverImageFromData:cached];
    _coverImageView.image = headerImage;
    _coverImageView.hidden = headerImage == nil;
    [self setDefaultCoverVisible:headerImage == nil];
    [self layoutCoverBanner];
    if (headerImage != nil || header.length == 0 ||
        [_coverHeaderFetchingURL isEqualToString:header]) return;
    NSURL *remote = [NSURL URLWithString:header];
    NSString *scheme = remote.scheme.lowercaseString;
    if (![scheme isEqualToString:@"https"] &&
        ![scheme isEqualToString:@"http"]) return;
    _coverHeaderFetchingURL = header;
    __weak typeof(self) weakSelf = self;
    NSMutableURLRequest *request =
        [NSMutableURLRequest requestWithURL:remote];
    request.timeoutInterval = 20.0;
    [request setValue:@"LC-iOSNative/1 SourceBox"
        forHTTPHeaderField:@"User-Agent"];
    [[[NSURLSession sharedSession] dataTaskWithRequest:request
        completionHandler:^(NSData *taskData, NSURLResponse *response,
                            NSError *error) {
        NSInteger status = [response isKindOfClass:[NSHTTPURLResponse class]]
            ? ((NSHTTPURLResponse *)response).statusCode : 0;
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) self = weakSelf;
            if (self == nil) return;
            self->_coverHeaderFetchingURL = nil;
            if (error != nil || status < 200 || status >= 300 ||
                taskData.length == 0 ||
                taskData.length > 12 * 1024 * 1024) return;
            UIImage *image = [self downsampledCoverImageFromData:taskData];
            if (image == nil) return;
            NSData *jpeg = UIImageJPEGRepresentation(image, 0.85);
            NSURL *target = [self coverHeaderCacheURLForURLString:header];
            if (jpeg != nil && target != nil) {
                [jpeg writeToURL:target atomically:YES];
            }
            // 自定义图期间被换上则不覆盖，refresh 内优先级兜底。
            [self refreshCoverBanner];
        });
    }] resume];
}

- (void)pickCoverBannerImage {
    if (![UIImagePickerController isSourceTypeAvailable:
            UIImagePickerControllerSourceTypePhotoLibrary]) return;
    UIImagePickerController *picker = [[UIImagePickerController alloc] init];
    picker.sourceType = UIImagePickerControllerSourceTypePhotoLibrary;
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)restoreDefaultCoverBanner {
    NSURL *url = [self coverBannerURL];
    if (url) [[NSFileManager defaultManager] removeItemAtURL:url error:NULL];
    [self refreshCoverBanner];
}

- (void)imagePickerController:(UIImagePickerController *)picker
    didFinishPickingMediaWithInfo:(NSDictionary *)info {
    UIImage *image = info[UIImagePickerControllerOriginalImage];
    NSURL *url = [self coverBannerURL];
    if (image != nil && url != nil) {
        // 存插件 SourceBox 目录（非缓存目录，清缓存不误删）。
        // 先下采样再落盘，不存相机原图全尺寸。
        UIImage *scaled = [self downsampledCoverImageFromData:
            UIImageJPEGRepresentation(image, 0.9)] ?: image;
        NSData *data = UIImageJPEGRepresentation(scaled, 0.85);
        [data writeToURL:url atomically:YES];
    }
    [picker dismissViewControllerAnimated:YES completion:^{
        [self refreshCoverBanner];
    }];
}

- (void)imagePickerControllerDidCancel:(UIImagePickerController *)picker {
    [picker dismissViewControllerAnimated:YES completion:nil];
}

- (void)buildDock {
    _dockView = [[UIView alloc] initWithFrame:CGRectZero];
    // 源页底部 Dock 与桌面 Dock 同一套液态玻璃：清透底+
    // 边缘高光描边，固定默认液态玻璃。
    _dockView.backgroundColor = [UIColor clearColor];
    _dockView.layer.cornerRadius = LCNPStyleCorner(28.0);
    _dockView.layer.cornerCurve = kCACornerCurveContinuous;
    UIVisualEffectView *dockGlass =
        LCNPStyleGlass(LCNPCreateLiquidGlassViewOuterBorderOnly(LCNPStyleCorner(28.0)));
    dockGlass.tag = 991003;
    dockGlass.userInteractionEnabled = NO;
    dockGlass.autoresizingMask =
        UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [_dockView addSubview:dockGlass];
    _dockView.layer.shadowColor = [UIColor blackColor].CGColor;
    _dockView.layer.shadowOpacity = 0.14;
    _dockView.layer.shadowRadius = 16.0;
    _dockView.layer.shadowOffset = CGSizeMake(0, 6.0);
    [self.view addSubview:_dockView];
    NSArray<NSString *> *titles = @[@"源页", @"应用", @"更新", @"下载"];
    NSArray<NSString *> *symbols = @[@"books.vertical", @"square.grid.3x3",
                                     @"arrow.up.circle", @"icloud.and.arrow.down"];
    _dockButtons = [NSMutableArray array];
    for (NSInteger i = 0; i < 4; i++) {
        UIButton *button = [UIButton buttonWithType:UIButtonTypeCustom];
        button.tag = i;
        LCNPSBApplyFlatStyle(button, 24.0, [UIColor clearColor]);
        button.contentEdgeInsets = UIEdgeInsetsMake(0, 4, 0, 4);
        [button setTitle:titles[i] forState:UIControlStateNormal];
        button.titleLabel.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightMedium];
        [button setImage:LCNPSBSymbol(symbols[i], 20.0, [UIColor labelColor])
                forState:UIControlStateNormal];
        button.tintColor = [UIColor labelColor];
        button.contentHorizontalAlignment = UIControlContentHorizontalAlignmentCenter;
        button.contentVerticalAlignment = UIControlContentVerticalAlignmentCenter;
        button.titleLabel.textAlignment = NSTextAlignmentCenter;
        [self centerDockButton:button];
        [button addTarget:self action:@selector(dockTapped:)
         forControlEvents:UIControlEventTouchUpInside];
        [_dockView addSubview:button];
        [_dockButtons addObject:button];
    }
    _dockBadge = LCNPSBLabel(@"", 10.0, UIFontWeightBold, [UIColor whiteColor]);
    _dockBadge.backgroundColor = [UIColor systemRedColor];
    _dockBadge.layer.cornerRadius = 8.0;
    _dockBadge.clipsToBounds = YES;
    _dockBadge.textAlignment = NSTextAlignmentCenter;
    _dockBadge.hidden = YES;
    // 角标 frame 按 dock 内坐标算，必须挂 dockView：旧实现挂
    // self.view 却用 dock 内坐标，角标跑到屏幕顶部看不见。
    [_dockView addSubview:_dockBadge];
    [_dockView bringSubviewToFront:_dockBadge];
    [self refreshDock];
}

- (void)refreshDock {
    // 底部 Dock 玻璃固定默认样式，刷新时重套。
    UIVisualEffectView *dockGlass =
        (UIVisualEffectView *)[_dockView viewWithTag:991003];
    if ([dockGlass isKindOfClass:[UIVisualEffectView class]]) {
        dockGlass.frame = _dockView.bounds;
        CGFloat radius = LCNPStyleCorner(28.0);
        _dockView.layer.cornerRadius = radius;
        dockGlass.layer.cornerRadius = radius;
        @try {
            [dockGlass setValue:@(radius) forKey:@"glassCornerRadius"];
        } @catch (NSException *exception) {
        }
        LCNPStyleGlass(dockGlass);
    }
    NSArray<NSString *> *symbols = @[@"books.vertical", @"square.grid.3x3",
                                     @"arrow.up.circle", @"icloud.and.arrow.down"];
    NSArray<NSString *> *filled = @[@"books.vertical.fill", @"square.grid.3x3.fill",
                                    @"arrow.up.circle.fill",
                                    @"icloud.and.arrow.down.fill"];
    BOOL pageChanged = _dockSelectedPage != _page;
    _dockSelectedPage = _page;
    void (^apply)(void) = ^{
        for (NSInteger i = 0; i < (NSInteger)_dockButtons.count; i++) {
            UIButton *button = _dockButtons[i];
            BOOL selected = i == _page;
            // 选中底色跟随主题色白字/白图标，未选中透明底原图标色。
            LCNPSBApplyFlatStyle(button, 24.0,
                selected ? LCNPSBNavigationAccentColor()
                         : [UIColor clearColor]);
            UIColor *color = selected ? [UIColor whiteColor]
                                      : [UIColor labelColor];
            [button setTitleColor:color forState:UIControlStateNormal];
            button.titleLabel.font = [UIFont systemFontOfSize:11.0
                weight:selected ? UIFontWeightBold : UIFontWeightSemibold];
            [button setImage:LCNPSBSymbol(selected ? filled[i] : symbols[i],
                                          20.0, color)
                    forState:UIControlStateNormal];
            button.tintColor = color;
            [self centerDockButton:button];
        }
    };
    if (pageChanged && !UIAccessibilityIsReduceMotionEnabled()) {
        // 切换动画保持：选中底随切页渐变移动观感，页内容仍渐隐切换。
        [UIView animateWithDuration:0.25
                              delay:0
                            options:UIViewAnimationOptionBeginFromCurrentState |
                                    UIViewAnimationOptionAllowUserInteraction
                         animations:apply completion:nil];
    } else {
        apply();
    }
    NSInteger badge = [_store badgeUpdateCount];
    [_dockView bringSubviewToFront:_dockBadge];
    _dockBadge.hidden = badge <= 0;
    _dockBadge.text = badge > 99 ? @"99+" : [NSString stringWithFormat:@"%ld", (long)badge];
}

- (void)dockTapped:(UIButton *)sender {
    NSInteger target = sender.tag;
    if (target == _page) {
        UITableView *table = _tables[_page];
        [table setContentOffset:CGPointMake(0, -table.adjustedContentInset.top)
                       animated:YES];
        return;
    }
    UIView *from = _pageViews[_page];
    UIView *to = _pageViews[target];
    _page = target;
    to.hidden = NO;
    to.alpha = 0.0;
    [UIView animateWithDuration:0.25 animations:^{
        from.alpha = 0.0;
        to.alpha = 1.0;
    } completion:^(BOOL finished) {
        from.hidden = YES;
    }];
    [self refreshDock];
    if (target == 1 || target == 2) [_store autoRefreshIfNeeded];
    [self reloadAll];
}

- (void)buildBatchBar {
    _batchBar = [[UIView alloc] initWithFrame:CGRectZero];
    LCNPSBApplyFlatStyle(_batchBar, 26.0,
        [UIColor secondarySystemGroupedBackgroundColor]);
    _batchBar.hidden = YES;
    UIButton *all = [UIButton buttonWithType:UIButtonTypeCustom];
    LCNPSBStyleNeutralButton(all, 20.0);
    [all setTitle:@"全选" forState:UIControlStateNormal];
    [all setTitleColor:[UIColor systemBlueColor] forState:UIControlStateNormal];
    all.titleLabel.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightSemibold];
    all.frame = CGRectMake(8.0, 6.0, 56.0, 40.0);
    [all addTarget:self action:@selector(selectAllVisible)
  forControlEvents:UIControlEventTouchUpInside];
    [_batchBar addSubview:all];
    _batchLabel = LCNPSBLabel(@"已选 0 个", 15.0, UIFontWeightMedium,
                              [UIColor labelColor]);
    _batchLabel.textAlignment = NSTextAlignmentCenter;
    _batchLabel.frame = CGRectMake(70.0, 6.0, 120.0, 40.0);
    _batchLabel.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [_batchBar addSubview:_batchLabel];
    UIButton *install = LCNPSBBlueCapsule(@"批量安装", nil);
    install.frame = CGRectMake(0, 7.0, 104.0, 38.0);
    install.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
    [install addTarget:self action:@selector(batchInstall)
      forControlEvents:UIControlEventTouchUpInside];
    [_batchBar addSubview:install];
    objc_setAssociatedObject(_batchBar, @"installButton", install,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [self.view addSubview:_batchBar];
}

- (void)backToDesktop {
    // 桌面「源」伪应用进入：直接回桌面，不回设置。
    if (self.onBackToDesktop != nil) {
        self.onBackToDesktop();
        return;
    }
    [self.navigationController popViewControllerAnimated:YES];
}

- (void)layoutPages {
    CGFloat width = self.view.bounds.size.width;
    CGFloat height = self.view.bounds.size.height;
    for (NSInteger i = 0; i < (NSInteger)_pageViews.count; i++) {
        UIView *pageView = _pageViews[i];
        CGFloat tableY = [objc_getAssociatedObject(pageView, @"tableY") doubleValue];
        UITableView *table = _tables[i];
        table.frame = CGRectMake(0, tableY, width, height - tableY);
    }
    if (_pageViews.count < 4) return;
    UIButton *plus = objc_getAssociatedObject(_pageViews[0], @"plusButton");
    plus.frame = CGRectMake(width - 16.0 - 38.0, 54.0, 38.0, 38.0);
    _editButton.frame = CGRectMake(width - 16.0 - 38.0 - 8.0 - 64.0, 54.0, 64.0, 38.0);
    for (UIButton *layout in _layoutButtons) {
        layout.frame = CGRectMake(width - 16.0 - 38.0, 54.0, 38.0, 38.0);
    }
    for (UIButton *sort in _sortButtons) {
        sort.frame = CGRectMake(width - 16.0 - 38.0 - 8.0 - 96.0, 54.0, 96.0, 38.0);
    }
    _selectButton.frame = CGRectMake(width - 16.0 - 36.0, 108.0, 36.0, 36.0);
    UIView *searchBox = [_pageViews[1] viewWithTag:9001];
    searchBox.frame = CGRectMake(16.0, 152.0, width - 32.0, 46.0);
    _searchField.frame = CGRectMake(38.0, 0, width - 32.0 - 48.0, 46.0);
    // 左右各留 16 间距：横滑范围与搜索框、下方卡片左右对齐，滑到头
    // 首/末标签也停在间距内侧，不贴屏幕边。
    _chipsScroll.frame = CGRectMake(16.0, 206.0,
                                    MAX(0.0, width - 32.0), 42.0);
    CGFloat chipsMaxOffset = MAX(0.0, _chipsScroll.contentSize.width -
                                       _chipsScroll.bounds.size.width);
    if (_chipsScroll.contentOffset.x < 0 ||
        _chipsScroll.contentOffset.x > chipsMaxOffset) {
        _chipsScroll.contentOffset = CGPointMake(
            MIN(MAX(0.0, _chipsScroll.contentOffset.x), chipsMaxOffset), 0);
    }
    UIButton *importButton = [_pageViews[3] viewWithTag:9006];
    UIButton *linkButton = [_pageViews[3] viewWithTag:9007];
    // 换主题后回源页布局即刷新两按钮主题色。
    UIColor *downloadAccent = LCNPSBNavigationAccentColor();
    importButton.backgroundColor = downloadAccent;
    linkButton.backgroundColor = downloadAccent;
    UIButton *clearButton = [_pageViews[3] viewWithTag:9008];
    // 一行两个自适应宽度：均分可用宽度，文字完整显示；
    // 有已完成时右侧留清除按钮，两蓝按钮均分剩余宽度。
    // 清除按钮按标题实宽（带数量时更长），不截断文字；
    // 两个蓝按钮均分剩余宽度，窄屏靠自动缩字完整显示。
    CGFloat clearTitleWidth = [[clearButton titleForState:UIControlStateNormal]
        sizeWithAttributes:@{NSFontAttributeName:
            clearButton.titleLabel.font ?: [UIFont systemFontOfSize:14.0]}].width;
    CGFloat clearWidth = clearButton.hidden ? 0
        : MIN(width - 180.0, MAX(118.0, ceil(clearTitleWidth) + 28.0));
    CGFloat gap = 12.0;
    CGFloat pairWidth = width - 32.0 - clearWidth -
        (clearButton.hidden ? gap : gap * 2.0);
    CGFloat eachWidth = floor(pairWidth / 2.0);
    importButton.frame = CGRectMake(16.0, 152.0, eachWidth, 38.0);
    linkButton.frame = CGRectMake(16.0 + eachWidth + gap, 152.0,
                                  pairWidth - eachWidth, 38.0);
    clearButton.frame = CGRectMake(width - 16.0 - clearWidth, 152.0, clearWidth, 38.0);
    UIButton *batchInstall = objc_getAssociatedObject(_batchBar, @"installButton");
    batchInstall.frame = CGRectMake(_batchBar.bounds.size.width - 112.0, 7.0, 104.0, 38.0);
    _batchLabel.frame = CGRectMake(70.0, 6.0,
                                   _batchBar.bounds.size.width - 190.0, 40.0);
}

- (void)layoutChips {
    [self layoutPages];
}

#pragma mark 数据刷新与行构建

- (void)storeChanged {
    if (_reloadTimer != nil) return;
    _reloadTimer = [NSTimer scheduledTimerWithTimeInterval:0.35
                                                    target:self
                                                  selector:@selector(reloadTimerFired)
                                                  userInfo:nil repeats:NO];
}

- (NSString *)reloadSignature {
    // 目录/源/刷新状态没变时，通知多半只是下载进度：只刷
    // 可见格，不整页重建（旧实现每 0.35 秒全目录遍历+整表
    // reloadData，应用页永远在重建中点不动）。
    // 签名必须带派生汇总令牌：派生在后台算完只换汇总、
    // 目录指针不变，签名不变就会走只刷可见格，更新页行
    // 数据停在旧的空列表——应用页按钮（查候选表）已显示
    // 更新、更新页却空白，真机断点就在这。
    // 排序方式/方向也进签名：搜索结果按相关性+用户排序现排，
    // 签名不带排序时切排序只刷可见格、顺序纹丝不动，
    // 看起来就是排序失效（搜「果」真机断点之一）。
    // 下载页再带 jobs 状态摘要（id:state:dispatchState，
    // 不带进度）：任务状态跃迁（进行中→失败/已完成、待
    // 发送→等待确认等）改变分组与按钮，必须整页重建行
    // 数据；只刷可见格会停在旧分组。进度变化不改摘要，
    // 仍只刷可见格。只读已发布快照，不扫目录。
    NSString *jobsSummary = @"";
    if (_page == 2) {
        // 最近更新记录变了（装完记一条）也要整页重建，
        // 不只靠派生令牌（桌面侧对账记的记录不换派生）。
        NSArray<NSDictionary *> *recent = LCNPUpdateRecords() ?: @[];
        NSDictionary *first = recent.firstObject;
        jobsSummary = [NSString stringWithFormat:@"recent:%lu:%@:%@",
            (unsigned long)recent.count,
            LCNPSBString(first[@"key"]) ?: @"",
            [first[@"date"] isKindOfClass:[NSDate class]]
                ? @([first[@"date"] timeIntervalSince1970]) : @0];
    }
    if (_page == 3) {
        NSMutableString *summary = [NSMutableString string];
        for (NSDictionary *job in
             [[LCNPSBDownloadEngine sharedEngine] jobsSnapshot]) {
            [summary appendFormat:@"%@:%@:%@;",
                job[@"id"] ?: @"", job[@"state"] ?: @"",
                job[@"dispatchState"] ?: @""];
        }
        jobsSummary = summary;
    }
    return [NSString stringWithFormat:
        @"%p|%p|%p|%lu|%lu|%ld|%@|%@|%ld|%d|%ld|%ld|%d|%@",
        _store.catalog, [_store catalogRevisionToken],
        [_store derivedRevisionToken],
        (unsigned long)_store.records.count,
        (unsigned long)_store.refreshing.count, (long)_page,
        _searchText ?: @"", _sourceFilterID ?: @"",
        (long)_revealLimit, _selecting,
        (long)[_store layoutModeForPage:_page],
        (long)[_store sortMode], [_store sortAscending],
        jobsSummary];
}
- (void)refreshVisibleCells {
    if (_page < 0 || _page >= (NSInteger)_tables.count) return;
    UITableView *table = _tables[_page];
    for (UITableViewCell *cell in [table visibleCells]) {
        NSIndexPath *indexPath = [table indexPathForCell:cell];
        if (indexPath == nil ||
            indexPath.row >= (NSInteger)_rowsByPage[_page].count) continue;
        for (UIView *subview in [cell.contentView.subviews copy]) {
            [subview removeFromSuperview];
        }
        NSDictionary *row = _rowsByPage[_page][indexPath.row];
        CGFloat height =
            [self tableView:table heightForRowAtIndexPath:indexPath];
        [self buildRow:row inView:cell.contentView
                 width:table.bounds.size.width height:height page:_page];
    }
    [self refreshDock];
}
- (void)reloadTimerFired {
    _reloadTimer = nil;
    if (_sourceDragActive) return; // 拖动结束时统一刷新，避免打断换位
    if (_page > 0 &&
        [_lastReloadSignature isEqualToString:[self reloadSignature]]) {
        [self refreshVisibleCells];
        return;
    }
    [self reloadAll];
}

- (NSArray<NSDictionary *> *)groupedRows:(NSArray<NSDictionary *> *)entries
                                     kind:(NSString *)kind
                                     page:(NSInteger)page {
    NSMutableArray *rows = [NSMutableArray array];
    // 各页布局独立：只看本页开关，网格时双列，下载卡走
    // compact 紧凑排版，避免半宽时元素重叠。
    if ([_store layoutModeForPage:page] == 1) {
        for (NSUInteger i = 0; i < entries.count; i += 2) {
            NSUInteger length = MIN((NSUInteger)2, entries.count - i);
            [rows addObject:@{@"kind": kind,
                              @"entries": [entries subarrayWithRange:
                                  NSMakeRange(i, length)]}];
        }
    } else {
        for (NSDictionary *entry in entries) {
            [rows addObject:@{@"kind": kind, @"entries": @[entry]}];
        }
    }
    return rows;
}

- (void)reloadAll {
    if (_sourceDragActive) return; // 拖动结束时统一刷新，避免打断换位
    if (_tables.count < 4) return;
    // 源启用/排序/刷新变化后封面 headerImage 可能换源，同步重选。
    if (_coverBannerView != nil) [self refreshCoverBanner];
    // 源页
    NSMutableArray *sourceRows = [NSMutableArray array];
    if (_store.globalError.length > 0) {
        [sourceRows addObject:@{@"kind": @"banner", @"text": _store.globalError,
                                @"icon": @"exclamationmark.triangle.fill",
                                @"color": [UIColor systemRedColor]}];
    }
    if (_store.records.count == 0) {
        [sourceRows addObject:@{@"kind": @"empty", @"icon": @"books.vertical",
                                @"title": @"还没有源",
                                @"message": @"点右上角 + 添加一个 AltSource 源地址"}];
    } else {
        for (NSDictionary *record in _store.records) {
            [sourceRows addObject:@{@"kind": @"source", @"record": record}];
        }
        [sourceRows addObject:@{@"kind": @"footer",
            @"text": _editingSources
                ? @"拖动右侧手柄调整顺序 · 点「完成」保存"
                : @"点按源查看应用 · 开关可暂停使用该源 · 长按拖动调整顺序 · 左滑删除"}];
    }
    if (_page == 0) _rowsByPage[0] = sourceRows;
    NSInteger refreshing = 0;
    for (NSDictionary *record in _store.records) {
        if ([_store.refreshing containsObject:record[@"id"]]) refreshing++;
    }
    // 应用页（只建当前页，其余切页时再建）
    if (_page == 1) {
    NSMutableArray *appRows = [NSMutableArray array];
    if (refreshing > 0) {
        [appRows addObject:@{@"kind": @"banner",
            @"text": [NSString stringWithFormat:@"正在刷新 %ld 个源…", (long)refreshing],
            @"icon": @"arrow.triangle.2.circlepath",
            @"color": [UIColor systemBlueColor]}];
    }
    NSArray<NSDictionary *> *visible = [self visibleAppEntries];
    if (visible.count == 0) {
        NSString *message = @"添加源后，这里会汇总全部应用";
        if (_searchText.length > 0) {
            message = [NSString stringWithFormat:@"没有找到“%@”", _searchText];
        } else if (_sourceFilterID.length > 0) {
            message = @"这个源里暂时没有应用";
        }
        [appRows addObject:@{@"kind": @"empty", @"icon": @"square.grid.3x3",
                             @"title": @"没有应用", @"message": message}];
    } else {
        NSArray<NSDictionary *> *limited = visible.count > (NSUInteger)_revealLimit
            ? [visible subarrayWithRange:NSMakeRange(0, _revealLimit)] : visible;
        [appRows addObjectsFromArray:[self groupedRows:limited kind:@"app" page:1]];
        if (visible.count > (NSUInteger)_revealLimit) {
            [appRows addObject:@{@"kind": @"more",
                @"text": [NSString stringWithFormat:@"显示更多（还剩 %lu 个）",
                    (unsigned long)(visible.count - _revealLimit)]}];
        }
    }
    _rowsByPage[1] = appRows;
    }
    // 更新页
    if (_page == 2) {
    NSMutableArray *updateRows = [NSMutableArray array];
    if (refreshing > 0) {
        [updateRows addObject:@{@"kind": @"banner",
            @"text": [NSString stringWithFormat:@"正在刷新 %ld 个源…", (long)refreshing],
            @"icon": @"arrow.triangle.2.circlepath",
            @"color": [UIColor systemBlueColor]}];
    }
    NSArray<NSDictionary *> *updates = [_store visibleUpdates];
    NSArray<NSDictionary *> *upToDate = [_store upToDateEntries];
    NSArray<NSDictionary *> *ignored = [_store ignoredEntries];
    if (updates.count == 0) {
        [updateRows addObject:@{@"kind": @"empty", @"icon": @"checkmark.circle",
                                @"title": @"已是最新",
                                @"message": @"容器里已安装的应用没有可用更新"}];
    } else {
        // 全部更新只入队可下载：计数只算可下载候选，
        // 锁定需解锁行留在列表里但不进批量。全锁定时
        // 不显示全部更新按钮。
        NSInteger downloadableUpdates = 0;
        for (NSDictionary *entry in updates) {
            NSDictionary *candidate =
                [_store updateCandidateForEntry:entry];
            if (candidate != nil &&
                ![candidate[@"locked"] boolValue]) {
                downloadableUpdates++;
            }
        }
        // paused-only（全锁定但有暂停任务）也显示全部更新
        // 续传，与商店同一作用域；计数不重复算已在可下载
        // 候选里的暂停任务。
        NSInteger pausedUpdates =
            [[_store visibleUpdateActivitySummary][@"paused"]
                integerValue];
        if (downloadableUpdates > 0 || pausedUpdates > 0) {
            [updateRows addObject:@{@"kind": @"allUpdate",
                @"count": @(MAX(downloadableUpdates,
                                 pausedUpdates))}];
        }
        [updateRows addObjectsFromArray:[self groupedRows:updates kind:@"update" page:2]];
    }
    // 最近更新与商店同步：同一记录/去重/排序（recentUpdateRows），
    // 装完从可用更新移出后这里立刻出现，不等商店页才看得到。
    NSArray<NSDictionary *> *recentRows = [_store recentUpdateRows];
    if (recentRows.count > 0) {
        // 与下方已是最新/已忽略同款 disclosure 卡：带个数与
        // chevron，点按收起/展开，收起时不建最近更新行。
        [updateRows addObject:@{@"kind": @"disclosure",
            @"text": [NSString stringWithFormat:@"最近更新（%lu）",
                (unsigned long)recentRows.count],
            @"expanded": @(_showRecentUpdates), @"which": @"recent"}];
        if (_showRecentUpdates) {
            [updateRows addObjectsFromArray:
                [self groupedRows:recentRows kind:@"recent" page:2]];
        }
    }
    if (upToDate.count > 0) {
        [updateRows addObject:@{@"kind": @"disclosure",
            @"text": [NSString stringWithFormat:@"已是最新（%lu）",
                (unsigned long)upToDate.count],
            @"expanded": @(_showUpToDate), @"which": @"uptodate"}];
        if (_showUpToDate) {
            [updateRows addObjectsFromArray:[self groupedRows:upToDate kind:@"app" page:2]];
        }
    }
    if (ignored.count > 0) {
        [updateRows addObject:@{@"kind": @"disclosure",
            @"text": [NSString stringWithFormat:@"已忽略（%lu）",
                (unsigned long)ignored.count],
            @"expanded": @(_showIgnored), @"which": @"ignored"}];
        if (_showIgnored) {
            [updateRows addObjectsFromArray:[self groupedRows:ignored kind:@"ignored" page:2]];
        }
    }
    _rowsByPage[2] = updateRows;
    }
    // 下载页（只建当前页：旧实现每轮通知都拼下载行+查剪贴板）
    if (_page == 3) {
    NSMutableArray *downloadRows = [NSMutableArray array];
    if (!_clipboardDismissed && [self clipboardHasProbableLink]) {
        [downloadRows addObject:@{@"kind": @"clipboard"}];
    }
    NSDictionary *batch = [self batchSummary];
    if (batch != nil) [downloadRows addObject:@{@"kind": @"batch", @"batch": batch}];
    NSArray<NSDictionary *> *jobs = [[LCNPSBDownloadEngine sharedEngine] jobsSnapshot];
    NSMutableArray *active = [NSMutableArray array];
    NSMutableArray *failed = [NSMutableArray array];
    NSMutableArray *completed = [NSMutableArray array];
    for (NSDictionary *job in jobs) {
        NSString *state = job[@"state"];
        if ([state isEqualToString:@"failed"]) [failed addObject:job];
        else if ([state isEqualToString:@"completed"]) [completed addObject:job];
        else [active addObject:job];
    }
    if (jobs.count == 0) {
        [downloadRows addObject:@{@"kind": @"empty",
            @"icon": @"icloud.and.arrow.down", @"title": @"暂无下载",
            @"message": @"在应用页点安装，或点上方「链接下载」粘贴 IPA 链接"}];
    } else {
        if (active.count > 0) {
            [downloadRows addObject:@{@"kind": @"section", @"text": @"进行中"}];
            [downloadRows addObjectsFromArray:[self groupedRows:active kind:@"download" page:3]];
        }
        if (failed.count > 0) {
            [downloadRows addObject:@{@"kind": @"section", @"text": @"失败"}];
            [downloadRows addObjectsFromArray:[self groupedRows:failed kind:@"download" page:3]];
        }
        if (completed.count > 0) {
            [downloadRows addObject:@{@"kind": @"section", @"text": @"已完成"}];
            [downloadRows addObjectsFromArray:[self groupedRows:completed kind:@"download" page:3]];
        }
    }
    _rowsByPage[3] = downloadRows;
    UIButton *clearButton = [_pageViews[3] viewWithTag:9008];
    // 按可清数显隐/标数：待发送/等待确认的已完成任务不清，
    // 只按 completed 总数会显示按钮却清掉 0 个。
    NSInteger clearable =
        [[LCNPSBDownloadEngine sharedEngine] clearableFinishedCount];
    clearButton.hidden = clearable == 0;
    [clearButton setTitle:clearable > 0
        ? [NSString stringWithFormat:@"清除已完成（%ld）", (long)clearable]
        : @"清除已完成" forState:UIControlStateNormal];
    }
    if (_page >= 0 && _page < (NSInteger)_tables.count) [_tables[_page] reloadData];
    [self refreshHeaderState];
    [self refreshDock];
    [self rebuildChips];
    [self layoutPages];
    _lastReloadSignature = [self reloadSignature];
}

- (void)refreshHeaderState {
    NSString *signature = [NSString stringWithFormat:@"%d|%ld|%d|%ld|%ld|%ld|%d|%lu",
        _editingSources, (long)[_store sortMode], [_store sortAscending],
        (long)[_store layoutModeForPage:1],
        (long)[_store layoutModeForPage:2],
        (long)[_store layoutModeForPage:3], _selecting,
        (unsigned long)_selectedKeys.count];
    if ([_headerSignature isEqualToString:signature]) return;
    _headerSignature = signature;
    [_editButton setTitle:_editingSources ? @"完成" : @"编辑"
                 forState:UIControlStateNormal];
    NSString *sortTitle = [_store sortTitle];
    for (UIButton *sort in _sortButtons) {
        [sort setTitle:sortTitle forState:UIControlStateNormal];
        sort.menu = [_store sortMenu];
    }
    for (UIButton *layout in _layoutButtons) {
        NSString *layoutSymbol = [_store layoutModeForPage:layout.tag] == 1
            ? @"rectangle.grid.1x2" : @"square.grid.2x2";
        layout.tintColor = [UIColor labelColor];
        [layout setImage:LCNPSBSymbol(layoutSymbol, 17.0, nil)
                forState:UIControlStateNormal];
    }
    _selectButton.tintColor = [UIColor labelColor];
    [_selectButton setImage:LCNPSBSymbol(
        _selecting ? @"checkmark.circle.fill" : @"circle", 24.0, nil)
                   forState:UIControlStateNormal];
    _batchBar.hidden = !(_selecting && _page == 1);
    // 批量栏显隐改变列表底部内边距，触发重新布局重算。
    [self.view setNeedsLayout];
    _batchLabel.text = [NSString stringWithFormat:@"已选 %lu 个",
        (unsigned long)_selectedKeys.count];
}

- (NSArray<NSDictionary *> *)visibleAppEntries {
    // 搜索时走全目录（含已过滤组）：垃圾过滤只管默认列表
    // 藏不藏，用户明确输入关键词搜的条目不能被它挡掉——
    // 搜「果」比旧截图少很多，残包/推广判定误杀的就是这批。
    NSArray<NSDictionary *> *catalog = _searchText.length > 0
        ? [_store allCatalogEntries] : [_store catalogEntries];
    if (_searchText.length == 0 && _sourceFilterID.length == 0) {
        return catalog;
    }
    // 缓存键带排序方式/方向：旧键只有目录+搜索词+源筛选，
    // 搜索中切排序命中旧缓存直接返回，排序按钮像失效。
    NSString *cacheKey = [NSString stringWithFormat:@"%p|%@|%@|%ld|%d",
        catalog, _searchText ?: @"", _sourceFilterID ?: @"",
        (long)[_store sortMode], [_store sortAscending]];
    if ([_visibleCacheKey isEqualToString:cacheKey] &&
        _visibleCache != nil) {
        return _visibleCache;
    }
    NSMutableArray *visible = [NSMutableArray array];
    NSString *query = [_searchText lowercaseString];
    // 搜索变体：原文 + 规范化 + 拼音。搜「果」拼音 guo 能
    // 命中 GuoDuo 条目，搜 guoduo 靠 searchText 里的别名键
    // 命中果多；单字中文不被规范化剥掉。
    NSMutableArray<NSString *> *variants = [NSMutableArray array];
    if (query.length > 0) [variants addObject:query];
    NSString *normalized = LCNPSBNormalizedName(_searchText);
    if (normalized.length > 0 && ![variants containsObject:normalized]) {
        [variants addObject:normalized];
    }
    NSMutableString *pinyin = [(_searchText ?: @"") mutableCopy];
    CFStringTransform((CFMutableStringRef)pinyin, NULL,
                      kCFStringTransformMandarinLatin, NO);
    CFStringTransform((CFMutableStringRef)pinyin, NULL,
                      kCFStringTransformStripDiacritics, NO);
    NSString *pinyinKey = LCNPSBNormalizedName(pinyin);
    if (pinyinKey.length >= 2 && ![variants containsObject:pinyinKey]) {
        [variants addObject:pinyinKey];
    }
    NSMutableSet *seenSearchCards = [NSMutableSet set];
    for (NSDictionary *entry in catalog) {
        if (query.length == 0) {
            NSDictionary *visibleEntry = entry;
            if (_sourceFilterID.length > 0) {
                NSDictionary *filteredMember = nil;
                for (NSDictionary *member in [_store membersForEntry:entry]) {
                    if ([member[@"sourceID"] isEqualToString:_sourceFilterID]) {
                        filteredMember = member;
                        break;
                    }
                }
                if (filteredMember == nil) continue;
                // 源筛选时卡片按该源成员显示（preferredMemberID
                // 口径），不拿别源的名称/版本/链接冒充筛选源的。
                NSMutableDictionary *copy = [entry mutableCopy];
                copy[@"preferredMemberID"] = filteredMember[@"id"];
                visibleEntry = copy;
            }
            [visible addObject:visibleEntry];
            continue;
        }
        // 搜索按源条目分别出卡（同旧截图）：分组把多源同名
        // 合并成一张，搜「果」看起来越来越少。默认列表仍
        // 合并，搜索时每个命中成员一张卡、各按该成员显示。
        for (NSDictionary *member in [_store membersForEntry:entry]) {
            if (_sourceFilterID.length > 0 &&
                ![member[@"sourceID"] isEqualToString:_sourceFilterID]) {
                continue;
            }
            BOOL matches = NO;
            for (NSString *variant in variants) {
                if ([member[@"searchText"] containsString:variant]) {
                    matches = YES;
                    break;
                }
            }
            if (!matches) continue;
            NSString *cardKey = [NSString stringWithFormat:@"%@|%@|%@",
                member[@"id"] ?: @"", member[@"app"][@"name"] ?: @"",
                member[@"sourceID"] ?: @""];
            if ([seenSearchCards containsObject:cardKey]) continue;
            [seenSearchCards addObject:cardKey];
            NSMutableDictionary *copy = [entry mutableCopy];
            copy[@"preferredMemberID"] = member[@"id"];
            [visible addObject:copy];
        }
    }
    if (query.length > 0 && visible.count > 1) {
        // 搜索排序：旧实现直接按全目录原始顺序出卡（搜索走
        // allCatalogEntries 未排序目录，按源分卡后更明显），
        // 搜「果」果多排不到前面、切排序也不生效。现按
        // 相关性分层在前、同层再按用户排序模式：
        // 0 名称精确（宽松键/别名与搜索词相等）
        // 1 名称前缀（果多、GuoDuo 对「果」/guo）
        // 2 名称包含（有个果、红果短剧）
        // 3 包名/开发者命中
        // 4 副标题/简介命中（ApexDrama 靠简介命中靠后）
        NSString *queryLoose = LCNPSBLooseNameKey(_searchText);
        NSInteger sortMode = [_store sortMode];
        BOOL ascending = [_store sortAscending];
        NSMutableArray<NSDictionary *> *scored =
            [NSMutableArray arrayWithCapacity:visible.count];
        for (NSDictionary *card in visible) {
            NSDictionary *member = card;
            for (NSDictionary *candidate in
                     [_store membersForEntry:card]) {
                if ([candidate[@"id"]
                        isEqualToString:card[@"preferredMemberID"]]) {
                    member = candidate;
                    break;
                }
            }
            NSDictionary *app = member[@"app"];
            NSString *name = app[@"name"] ?: @"";
            NSString *loose = LCNPSBLooseNameKey(name);
            NSArray<NSString *> *aliasKeys =
                LCNPSBLooseNameAliasKeys(name);
            NSInteger tier = 4;
            for (NSString *variant in variants) {
                // 别名精确相等（如搜 guoduo 命中果多/GuoDuo）
                // 也算名称精确；短变体（果→guo）只算前缀，
                // 防拼音短键把一堆应用抬到最前。
                if ([loose isEqualToString:variant] ||
                    (variant.length >= 4 &&
                     [aliasKeys containsObject:variant])) {
                    tier = 0;
                    break;
                }
            }
            if (tier > 0 && queryLoose.length > 0 &&
                [loose isEqualToString:queryLoose]) {
                tier = 0;
            }
            if (tier > 1) {
                for (NSString *variant in variants) {
                    if ([loose hasPrefix:variant] ||
                        [member[@"nameKey"] hasPrefix:variant]) {
                        tier = 1;
                        break;
                    }
                    for (NSString *alias in aliasKeys) {
                        if ([alias hasPrefix:variant]) {
                            tier = 1;
                            break;
                        }
                    }
                    if (tier == 1) break;
                }
            }
            if (tier > 2) {
                for (NSString *variant in variants) {
                    if ([loose containsString:variant] ||
                        [member[@"nameKey"] containsString:variant]) {
                        tier = 2;
                        break;
                    }
                    for (NSString *alias in aliasKeys) {
                        if ([alias containsString:variant]) {
                            tier = 2;
                            break;
                        }
                    }
                    if (tier == 2) break;
                }
            }
            if (tier > 3) {
                NSString *bundle = [app[@"bundleIdentifier"]
                    lowercaseString] ?: @"";
                NSString *developer = LCNPSBNormalizedName(
                    app[@"developerName"] ?: @"");
                for (NSString *variant in variants) {
                    if ([bundle containsString:variant] ||
                        [developer containsString:variant]) {
                        tier = 3;
                        break;
                    }
                }
            }
            // 排序键预计算：比较器只读键，不逐次查字典链。
            [scored addObject:@{@"card": card, @"member": member,
                                @"tier": @(tier),
                                @"flatIndex": member[@"flatIndex"] ?: @0,
                                @"latestDate": @([member[@"latestDate"]
                                    doubleValue]),
                                @"name": name,
                                @"nameKey": member[@"nameKey"] ?: @"",
                                @"sourceRank": member[@"sourceRank"] ?: @0}];
        }
        [scored sortUsingComparator:
            ^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            NSComparisonResult byTier =
                [a[@"tier"] compare:b[@"tier"]];
            if (byTier != NSOrderedSame) return byTier;
            NSComparisonResult primary = NSOrderedSame;
            if (sortMode == 0) {
                primary = [a[@"flatIndex"] compare:b[@"flatIndex"]];
            } else if (sortMode == 1) {
                NSTimeInterval da = [a[@"latestDate"] doubleValue];
                NSTimeInterval db = [b[@"latestDate"] doubleValue];
                if (da != db) {
                    primary = da < db ? NSOrderedAscending
                                      : NSOrderedDescending;
                }
            } else if (sortMode == 2) {
                primary = [a[@"name"]
                    localizedStandardCompare:b[@"name"]];
            }
            if (primary != NSOrderedSame) {
                return ascending ? primary
                    : (primary == NSOrderedAscending
                           ? NSOrderedDescending
                           : NSOrderedAscending);
            }
            NSComparisonResult byName =
                [a[@"nameKey"] compare:b[@"nameKey"]];
            if (byName != NSOrderedSame) return byName;
            NSComparisonResult byRank =
                [a[@"sourceRank"] compare:b[@"sourceRank"]];
            if (byRank != NSOrderedSame) return byRank;
            return [a[@"flatIndex"] compare:b[@"flatIndex"]];
        }];
        [visible removeAllObjects];
        for (NSDictionary *item in scored) {
            [visible addObject:item[@"card"]];
        }
    }
    _visibleCache = [visible copy];
    _visibleCacheKey = cacheKey;
    return _visibleCache;
}

- (void)rebuildChips {
    if (_chipsScroll == nil) return;
    NSMutableString *signature = [NSMutableString stringWithFormat:@"%@|%@",
        _sourceFilterID ?: @"",
        [LCNPSettings selectedWallpaperThemeID] ?: @""];
    for (NSDictionary *record in _store.records) {
        [signature appendFormat:@"|%@:%d:%@",
            record[@"id"], LCNPSBBool(record[@"enabled"], YES),
            [_store sourceNameForRecord:record] ?: @""];
    }
    if ([_chipsSignature isEqualToString:signature] &&
        _chipsScroll.subviews.count > 0) return;
    _chipsSignature = [signature copy];
    for (UIView *subview in [_chipsScroll.subviews copy]) {
        [subview removeFromSuperview];
    }
    NSMutableArray<NSDictionary *> *chips = [NSMutableArray array];
    [chips addObject:@{@"id": @"", @"name": @"全部"}];
    for (NSDictionary *record in _store.records) {
        if (!LCNPSBBool(record[@"enabled"], YES)) continue;
        [chips addObject:@{@"id": record[@"id"],
                           @"name": [_store sourceNameForRecord:record],
                           @"urlString": record[@"urlString"] ?: @""}];
    }
    // 视口已内缩 16，内容从 0 起排，首标签正好落在左间距内侧。
    CGFloat x = 0;
    for (NSDictionary *chip in chips) {
        BOOL selected = [_sourceFilterID ?: @"" isEqualToString:chip[@"id"]];
        UIButton *button = [UIButton buttonWithType:UIButtonTypeCustom];
        [button setTitle:chip[@"name"] forState:UIControlStateNormal];
        button.titleLabel.font = [UIFont systemFontOfSize:14.0
            weight:selected ? UIFontWeightBold : UIFontWeightMedium];
        [button setTitleColor:selected ? [UIColor whiteColor] : [UIColor labelColor]
                     forState:UIControlStateNormal];
        if (selected) {
            LCNPSBApplyFlatStyle(button, 21.0,
                                 LCNPSBNavigationAccentColor());
        } else {
            LCNPSBStyleNeutralButton(button, 21.0);
        }
        button.contentEdgeInsets = UIEdgeInsetsMake(0, 15, 0, 15);
        CGSize size = [chip[@"name"] sizeWithAttributes:
            @{NSFontAttributeName: button.titleLabel.font}];
        // 源名多长 chip 多宽（横向滚动），不封顶截断。
        CGFloat chipWidth = ceil(size.width) + 32.0;
        button.frame = CGRectMake(x, 0, chipWidth, 42.0);
        objc_setAssociatedObject(button, @"chipID", chip[@"id"],
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [button addTarget:self action:@selector(chipTapped:)
         forControlEvents:UIControlEventTouchUpInside];
        if ([chip[@"urlString"] length] > 0) {
            objc_setAssociatedObject(button, @"chipURL", chip[@"urlString"],
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            UILongPressGestureRecognizer *copyLink =
                [[UILongPressGestureRecognizer alloc]
                    initWithTarget:self action:@selector(chipLongPressed:)];
            copyLink.minimumPressDuration = 0.45;
            [button addGestureRecognizer:copyLink];
        }
        [_chipsScroll addSubview:button];
        x += chipWidth + 8.0;
    }
    // x 已含末标签后的 8 间隔，扣掉后末标签右缘与内容尾齐平：
    // 滑到头时末标签停在右间距内侧，不多滑出一段空白。
    CGFloat chipsContentWidth = MAX(0.0, x - 8.0);
    _chipsScroll.contentSize = CGSizeMake(chipsContentWidth, 42.0);
    CGFloat chipsMaxOffset = MAX(0.0, chipsContentWidth -
                                       _chipsScroll.bounds.size.width);
    if (_chipsScroll.contentOffset.x > chipsMaxOffset) {
        _chipsScroll.contentOffset = CGPointMake(chipsMaxOffset, 0);
    }
}

- (void)chipTapped:(UIButton *)sender {
    _sourceFilterID = objc_getAssociatedObject(sender, @"chipID");
    _revealLimit = 120;
    [self reloadAll];
}

/// 应用页源导航栏长按复制该源链接（「全部」无链接，不挂手势）。
- (void)chipLongPressed:(UILongPressGestureRecognizer *)recognizer {
    if (recognizer.state != UIGestureRecognizerStateBegan) return;
    NSString *urlString = objc_getAssociatedObject(recognizer.view, @"chipURL");
    if (urlString.length == 0) return;
    [UIPasteboard generalPasteboard].string = urlString;
    UIImpactFeedbackGenerator *feedback = [[UIImpactFeedbackGenerator alloc]
        initWithStyle:UIImpactFeedbackStyleMedium];
    [feedback impactOccurred];
    [self showCopyToast:@"已复制源链接"];
}

- (BOOL)clipboardHasProbableLink {
    if (![UIPasteboard generalPasteboard].hasURLs &&
        ![UIPasteboard generalPasteboard].hasStrings) return NO;
    // 只看类型不读内容，点「查看」才真正读剪贴板（照 SourceBox 隐私口径）。
    return [UIPasteboard generalPasteboard].hasURLs;
}

- (NSDictionary *)batchSummary {
    NSMutableDictionary<NSString *, NSMutableArray *> *batches =
        [NSMutableDictionary dictionary];
    for (NSDictionary *job in [[LCNPSBDownloadEngine sharedEngine] jobsSnapshot]) {
        NSString *batchID = job[@"batchID"];
        if (batchID.length == 0) continue;
        if (batches[batchID] == nil) batches[batchID] = [NSMutableArray array];
        [batches[batchID] addObject:job];
    }
    for (NSString *batchID in batches) {
        NSArray *jobs = batches[batchID];
        NSInteger done = 0, failedCount = 0;
        for (NSDictionary *job in jobs) {
            if ([job[@"state"] isEqualToString:@"completed"]) done++;
            if ([job[@"state"] isEqualToString:@"failed"]) failedCount++;
        }
        if (done + failedCount < (NSInteger)jobs.count) {
            return @{@"done": @(done), @"total": @(jobs.count),
                     @"failed": @(failedCount)};
        }
    }
    return nil;
}

#pragma mark 表格

- (NSInteger)tableView:(UITableView *)tableView
 numberOfRowsInSection:(NSInteger)section {
    return [_rowsByPage[tableView.tag] count];
}

- (CGFloat)tableView:(UITableView *)tableView
heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    NSDictionary *row = _rowsByPage[tableView.tag][indexPath.row];
    NSString *kind = row[@"kind"];
    BOOL grid = [_store layoutModeForPage:tableView.tag] == 1;
    if ([kind isEqualToString:@"source"]) return 106.0;
    // 网格卡收紧（截图反馈按钮距上方太远）：应用/更新/
    // 已忽略网格行 112→104，下载网格行 150→136，卡内
    // 按钮上距同步减小（见 appCard/downloadCard compact）。
    if (grid && ([kind isEqualToString:@"app"] ||
                 [kind isEqualToString:@"update"])) return 104.0;
    if ([kind isEqualToString:@"app"] ||
        [kind isEqualToString:@"update"]) {
        // 列表卡简介/失败行在来源行下方（y=71 起）：简介两行
        // 高 32、失败两行高 30，旧行高 104（卡高 96）装不下，
        // 第二行溢到卡外（真机截图）。按实际有的行加高，
        // 简介尾部省略号收在卡内；都没有保持原行高。
        NSDictionary *entry = [row[@"entries"] firstObject];
        NSDictionary *snapshot = entry != nil
            ? [_store cardStateForEntry:entry] : nil;
        BOOL hasNotes = [kind isEqualToString:@"update"] &&
            LCNPSBString(snapshot[@"latest"]
                [@"localizedDescription"]).length > 0;
        BOOL hasFailure =
            LCNPSBString(snapshot[@"state"][@"message"]).length > 0;
        CGFloat base = [kind isEqualToString:@"update"] ? 104.0 : 88.0;
        CGFloat needed = 71.0 + (hasNotes ? 34.0 : 0.0) +
            (hasFailure ? 30.0 : 0.0) + 8.0 + 8.0;
        return MAX(base, needed);
    }
    // 已忽略卡要同时放状态胶囊（打开）与恢复按钮并排/上下，
    // 还要一行忽略原因，行高比普通卡多留一截防重叠。
    if ([kind isEqualToString:@"ignored"]) return grid ? 120.0 : 96.0;
    if ([kind isEqualToString:@"recent"]) return grid ? 104.0 : 88.0;
    if ([kind isEqualToString:@"download"]) {
        if (!grid) {
            // 列表卡高自适应：无提示行卡高 100，有失败/
            // 限流提示行卡高 117，上下留白同为 10，
            // 下方大片留白收起。
            for (NSDictionary *job in row[@"entries"]) {
                if ([job[@"state"] isEqualToString:@"failed"] ||
                    [LCNPSBString(job[@"errorMessage"])
                        hasPrefix:@"服务器限流"]) {
                    return 125.0;
                }
            }
            return 108.0;
        }
        // 网格卡高自适应：已完成且无提示行时收起下方
        // 留白（卡高 108，上下留白同为 10）；进行中/
        // 失败要给速度/错误提示行留位，卡高 124。
        for (NSDictionary *job in row[@"entries"]) {
            if (![job[@"state"] isEqualToString:@"completed"] ||
                [LCNPSBString(job[@"errorMessage"])
                    hasPrefix:@"服务器限流"]) {
                return 132.0;
            }
        }
        return 116.0;
    }
    if ([kind isEqualToString:@"empty"]) return 240.0;
    if ([kind isEqualToString:@"banner"]) return 52.0;
    if ([kind isEqualToString:@"clipboard"]) return 64.0;
    if ([kind isEqualToString:@"batch"]) return 64.0;
    if ([kind isEqualToString:@"allUpdate"]) return 64.0;
    if ([kind isEqualToString:@"disclosure"]) return 52.0;
    if ([kind isEqualToString:@"section"]) return 38.0;
    if ([kind isEqualToString:@"more"]) return 52.0;
    if ([kind isEqualToString:@"footer"]) return 44.0;
    return 60.0;
}

- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *identifier = @"LCNPSBCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:identifier];
    if (cell == nil) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault
                                      reuseIdentifier:identifier];
        cell.backgroundColor = [UIColor clearColor];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    }
    for (UIView *subview in [cell.contentView.subviews copy]) {
        [subview removeFromSuperview];
    }
    NSDictionary *row = _rowsByPage[tableView.tag][indexPath.row];
    CGFloat width = tableView.bounds.size.width;
    CGFloat height = [self tableView:tableView heightForRowAtIndexPath:indexPath];
    [self buildRow:row inView:cell.contentView width:width height:height
              page:tableView.tag];
    return cell;
}

- (void)tableView:(UITableView *)tableView
didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    NSDictionary *row = _rowsByPage[tableView.tag][indexPath.row];
    NSString *kind = row[@"kind"];
    if ([kind isEqualToString:@"disclosure"]) {
        if ([row[@"which"] isEqualToString:@"recent"]) _showRecentUpdates = !_showRecentUpdates;
        else if ([row[@"which"] isEqualToString:@"uptodate"]) _showUpToDate = !_showUpToDate;
        else if ([row[@"which"] isEqualToString:@"ignored"]) _showIgnored = !_showIgnored;
        [self reloadAll];
    } else if ([kind isEqualToString:@"more"]) {
        _revealLimit += 240;
        [self reloadAll];
    } else if ([kind isEqualToString:@"allUpdate"]) {
        [self updateAll];
    }
}

- (BOOL)tableView:(UITableView *)tableView
canEditRowAtIndexPath:(NSIndexPath *)indexPath {
    // 源行常开可编辑：普通模式左滑出删除按钮，编辑模式出删除圈+手柄。
    if (tableView.tag != 0) return NO;
    if (indexPath.row >= (NSInteger)_rowsByPage[0].count) return NO;
    return [_rowsByPage[0][indexPath.row][@"kind"] isEqualToString:@"source"];
}

- (BOOL)tableView:(UITableView *)tableView
canMoveRowAtIndexPath:(NSIndexPath *)indexPath {
    // 手柄排序只在编辑模式；普通模式长按拖动走自实现手势。
    return _editingSources &&
        [self tableView:tableView canEditRowAtIndexPath:indexPath];
}

/// 源行左滑删除按钮（普通模式）；全滑不直接删，必须点按钮。
- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView
trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (tableView.tag != 0 || _editingSources || _sourceDragActive) return nil;
    if (indexPath.row >= (NSInteger)_rowsByPage[0].count) return nil;
    NSDictionary *row = _rowsByPage[0][indexPath.row];
    if (![row[@"kind"] isEqualToString:@"source"]) return nil;
    NSDictionary *record = row[@"record"];
    __weak typeof(self) weakSelf = self;
    UIContextualAction *delete = [UIContextualAction
        contextualActionWithStyle:UIContextualActionStyleDestructive
        title:@"删除"
        handler:^(UIContextualAction *action, UIView *sourceView,
                  void (^completionHandler)(BOOL)) {
            completionHandler(NO);
            [weakSelf confirmDeleteRecord:record];
        }];
    delete.image = LCNPSBSymbol(@"trash", 18.0, [UIColor whiteColor]);
    UISwipeActionsConfiguration *config =
        [UISwipeActionsConfiguration configurationWithActions:@[delete]];
    config.performsFirstActionWithFullSwipe = NO;
    return config;
}

- (void)tableView:(UITableView *)tableView
commitEditingStyle:(UITableViewCellEditingStyle)editingStyle
forRowAtIndexPath:(NSIndexPath *)indexPath {
    if (editingStyle != UITableViewCellEditingStyleDelete) return;
    NSDictionary *record = _rowsByPage[0][indexPath.row][@"record"];
    [self confirmDeleteRecord:record];
}

- (NSInteger)sourceRecordIndexForRow:(NSInteger)row {
    NSInteger index = -1;
    for (NSInteger i = 0; i <= row && i < (NSInteger)_rowsByPage[0].count; i++) {
        if ([_rowsByPage[0][i][@"kind"] isEqualToString:@"source"]) index++;
    }
    return index;
}

- (NSIndexPath *)tableView:(UITableView *)tableView
targetIndexPathForMoveFromRowAtIndexPath:(NSIndexPath *)sourceIndexPath
      toProposedIndexPath:(NSIndexPath *)proposedDestinationIndexPath {
    if (tableView.tag != 0) return proposedDestinationIndexPath;
    NSInteger first = -1, last = -1;
    for (NSInteger i = 0; i < (NSInteger)_rowsByPage[0].count; i++) {
        if ([_rowsByPage[0][i][@"kind"] isEqualToString:@"source"]) {
            if (first < 0) first = i;
            last = i;
        }
    }
    if (first < 0) return sourceIndexPath;
    NSInteger row = MAX(first, MIN(last, proposedDestinationIndexPath.row));
    return [NSIndexPath indexPathForRow:row inSection:0];
}

- (void)tableView:(UITableView *)tableView
moveRowAtIndexPath:(NSIndexPath *)sourceIndexPath
      toIndexPath:(NSIndexPath *)destinationIndexPath {
    if (_sourceDragActive) {
        // 长按拖动的行数据已在 updateSourceDragInTable 里同步
        // （程序调 moveRow 不走这里）；这里若被调到也不能再挪一次，
        // 否则会把已换好的顺序再错一位。松手时统一写入存储。
        return;
    }
    NSMutableArray<NSString *> *ids = [NSMutableArray array];
    for (NSDictionary *record in _store.records) [ids addObject:record[@"id"]];
    NSInteger from = [self sourceRecordIndexForRow:sourceIndexPath.row];
    NSInteger to = [self sourceRecordIndexForRow:destinationIndexPath.row];
    if (from < 0 || from >= (NSInteger)ids.count || to < 0) return;
    NSString *moved = ids[from];
    [ids removeObjectAtIndex:from];
    to = MAX(0, MIN(to, (NSInteger)ids.count));
    [ids insertObject:moved atIndex:to];
    [_store applyRecordOrder:ids];
}

/// 长按源卡拖动换位：长按只拖动、不弹菜单，移动超过阈值开始拖。
/// UITableView 没有 UICollectionView 的 interactive movement，
/// 这里自实现：快照跟手 + moveRowAtIndexPath 逐行换位，松手保存顺序。
- (void)handleSourceDrag:(UILongPressGestureRecognizer *)recognizer {
    UITableView *table = _tables.count > 0 ? _tables[0] : nil;
    if (table == nil) return;
    CGPoint point = [recognizer locationInView:table];
    switch (recognizer.state) {
        case UIGestureRecognizerStateBegan: {
            NSIndexPath *indexPath = [table indexPathForRowAtPoint:point];
            if (indexPath == nil ||
                indexPath.row >= (NSInteger)_rowsByPage[0].count ||
                ![_rowsByPage[0][indexPath.row][@"kind"]
                    isEqualToString:@"source"]) {
                _sourceDragIndexPath = nil;
                return;
            }
            _sourceDragIndexPath = indexPath;
            _sourceDragStartPoint = point;
            _sourceDragLastPoint = point;
            _sourceDragActive = NO;
            table.panGestureRecognizer.enabled = NO;
            break;
        }
        case UIGestureRecognizerStateChanged: {
            if (_sourceDragIndexPath == nil) return;
            _sourceDragLastPoint = point;
            if (!_sourceDragActive) {
                if (hypot(point.x - _sourceDragStartPoint.x,
                          point.y - _sourceDragStartPoint.y) < 14.0) return;
                if (![self beginSourceDragInTable:table point:point]) {
                    [self finishSourceDragInTable:table cancelled:YES];
                    return;
                }
            }
            [self updateSourceDragInTable:table point:point];
            break;
        }
        case UIGestureRecognizerStateEnded:
            [self finishSourceDragInTable:table cancelled:NO];
            break;
        case UIGestureRecognizerStateCancelled:
        case UIGestureRecognizerStateFailed:
            [self finishSourceDragInTable:table cancelled:YES];
            break;
        default:
            break;
    }
}

- (BOOL)beginSourceDragInTable:(UITableView *)table point:(CGPoint)point {
    UITableViewCell *cell =
        [table cellForRowAtIndexPath:_sourceDragIndexPath];
    if (cell == nil) return NO;
    NSInteger first = -1, last = -1;
    for (NSInteger i = 0; i < (NSInteger)_rowsByPage[0].count; i++) {
        if ([_rowsByPage[0][i][@"kind"] isEqualToString:@"source"]) {
            if (first < 0) first = i;
            last = i;
        }
    }
    if (first < 0) return NO;
    CGRect firstRect = [table rectForRowAtIndexPath:
        [NSIndexPath indexPathForRow:first inSection:0]];
    CGRect lastRect = [table rectForRowAtIndexPath:
        [NSIndexPath indexPathForRow:last inSection:0]];
    _sourceDragMinCenterY = CGRectGetMidY(firstRect);
    _sourceDragMaxCenterY = CGRectGetMidY(lastRect);
    _sourceDragOriginalRows = [_rowsByPage[0] copy];
    _rowsByPage[0] = [_rowsByPage[0] mutableCopy];
    UIView *snapshot = [cell snapshotViewAfterScreenUpdates:NO];
    if (snapshot == nil) return NO;
    snapshot.frame = cell.frame;
    snapshot.layer.shadowColor = [UIColor blackColor].CGColor;
    snapshot.layer.shadowOpacity = 0.18;
    snapshot.layer.shadowRadius = 12.0;
    snapshot.layer.shadowOffset = CGSizeMake(0, 6.0);
    snapshot.alpha = 0.97;
    _sourceDragSnapshot = snapshot;
    _sourceDragTouchOffsetY = point.y - CGRectGetMidY(cell.frame);
    [table addSubview:snapshot];
    cell.hidden = YES;
    _sourceDragActive = YES;
    [UIView animateWithDuration:0.18 animations:^{
        snapshot.transform = CGAffineTransformMakeScale(1.02, 1.02);
    }];
    UIImpactFeedbackGenerator *feedback =
        [[UIImpactFeedbackGenerator alloc]
            initWithStyle:UIImpactFeedbackStyleMedium];
    [feedback impactOccurred];
    _sourceDragScrollLink =
        [CADisplayLink displayLinkWithTarget:self
                                    selector:@selector(sourceDragScrollTick)];
    [_sourceDragScrollLink addToRunLoop:[NSRunLoop mainRunLoop]
                                forMode:NSRunLoopCommonModes];
    return YES;
}

- (void)updateSourceDragInTable:(UITableView *)table point:(CGPoint)point {
    if (!_sourceDragActive || _sourceDragSnapshot == nil) return;
    CGFloat centerY = point.y - _sourceDragTouchOffsetY;
    centerY = MAX(_sourceDragMinCenterY, MIN(_sourceDragMaxCenterY, centerY));
    CGPoint center = _sourceDragSnapshot.center;
    center.y = centerY;
    _sourceDragSnapshot.center = center;
    NSIndexPath *target = [table indexPathForRowAtPoint:
        CGPointMake(CGRectGetMidX(table.bounds), centerY)];
    if (target == nil || target.row == _sourceDragIndexPath.row ||
        target.row >= (NSInteger)_rowsByPage[0].count ||
        ![_rowsByPage[0][target.row][@"kind"] isEqualToString:@"source"]) {
        return;
    }
    NSIndexPath *from = _sourceDragIndexPath;
    _sourceDragIndexPath = target;
    // 程序调 moveRowAtIndexPath 不会回调数据源的
    // tableView:moveRowAtIndexPath:toIndexPath:（那只在编辑模式
    // 用户拖手柄时由系统调），必须自己先同步行数据；否则松手时
    // finish 按未变的 _rowsByPage 收集 id，存回的还是原顺序，
    // reloadAll 一刷就弹回原位，看起来移动了却不生效。
    NSMutableArray *rows = [_rowsByPage[0] mutableCopy];
    if (from.row >= 0 && from.row < (NSInteger)rows.count &&
        target.row >= 0 && target.row < (NSInteger)rows.count) {
        NSDictionary *movedRow = rows[from.row];
        [rows removeObjectAtIndex:from.row];
        [rows insertObject:movedRow atIndex:target.row];
        _rowsByPage[0] = rows;
    }
    [table moveRowAtIndexPath:from toIndexPath:target];
    // moveRow 后隐藏的原 cell 已移到目标槽位，继续隐藏；
    // 快照保持在最上层跟手。
    [table cellForRowAtIndexPath:target].hidden = YES;
    [table bringSubviewToFront:_sourceDragSnapshot];
}

/// 手指停在列表上下边缘时自动滚动，长列表也能拖到底。
- (void)sourceDragScrollTick {
    if (!_sourceDragActive || _tables.count == 0) return;
    UITableView *table = _tables[0];
    UIEdgeInsets insets = table.adjustedContentInset;
    CGFloat visibleMinY = table.contentOffset.y + insets.top;
    CGFloat visibleMaxY = table.contentOffset.y + table.bounds.size.height -
        insets.bottom;
    CGFloat edge = 70.0;
    CGFloat delta = 0;
    if (_sourceDragLastPoint.y < visibleMinY + edge) {
        delta = -MAX(2.0, (visibleMinY + edge - _sourceDragLastPoint.y) / 6.0);
    } else if (_sourceDragLastPoint.y > visibleMaxY - edge) {
        delta = MAX(2.0, (_sourceDragLastPoint.y - (visibleMaxY - edge)) / 6.0);
    }
    if (delta == 0) return;
    CGFloat minOffsetY = -insets.top;
    CGFloat maxOffsetY = MAX(minOffsetY, table.contentSize.height -
        table.bounds.size.height + insets.bottom);
    CGFloat newOffsetY = MAX(minOffsetY,
        MIN(maxOffsetY, table.contentOffset.y + delta));
    CGFloat applied = newOffsetY - table.contentOffset.y;
    if (applied == 0) return;
    table.contentOffset = CGPointMake(table.contentOffset.x, newOffsetY);
    _sourceDragLastPoint.y += applied;
    [self updateSourceDragInTable:table point:_sourceDragLastPoint];
}

- (void)finishSourceDragInTable:(UITableView *)table cancelled:(BOOL)cancelled {
    BOOL wasActive = _sourceDragActive;
    [_sourceDragScrollLink invalidate];
    _sourceDragScrollLink = nil;
    [_sourceDragSnapshot removeFromSuperview];
    _sourceDragSnapshot = nil;
    if (wasActive && _sourceDragIndexPath != nil) {
        [table cellForRowAtIndexPath:_sourceDragIndexPath].hidden = NO;
    }
    _sourceDragActive = NO;
    _sourceDragIndexPath = nil;
    table.panGestureRecognizer.enabled = YES;
    if (!wasActive) {
        _sourceDragOriginalRows = nil;
        return;
    }
    if (cancelled) {
        if (_sourceDragOriginalRows != nil) {
            _rowsByPage[0] = _sourceDragOriginalRows;
        }
    } else {
        NSMutableArray<NSString *> *ids = [NSMutableArray array];
        for (NSDictionary *row in _rowsByPage[0]) {
            if ([row[@"kind"] isEqualToString:@"source"]) {
                [ids addObject:row[@"record"][@"id"]];
            }
        }
        [_store applyRecordOrder:ids];
    }
    _sourceDragOriginalRows = nil;
    [self reloadAll];
}

- (void)buildRow:(NSDictionary *)row
          inView:(UIView *)container
           width:(CGFloat)width
          height:(CGFloat)height
            page:(NSInteger)page {
    NSString *kind = row[@"kind"];
    if ([kind isEqualToString:@"empty"]) {
        UIImageView *icon = [[UIImageView alloc]
            initWithImage:LCNPSBSymbol(row[@"icon"], 44.0,
                                       [UIColor tertiaryLabelColor])];
        icon.frame = CGRectMake((width - 52.0) / 2.0, 52.0, 52.0, 52.0);
        icon.contentMode = UIViewContentModeCenter;
        [container addSubview:icon];
        UILabel *title = LCNPSBLabel(row[@"title"], 19.0, UIFontWeightSemibold,
                                     [UIColor labelColor]);
        title.textAlignment = NSTextAlignmentCenter;
        title.frame = CGRectMake(24.0, 116.0, width - 48.0, 26.0);
        [container addSubview:title];
        UILabel *message = LCNPSBLabel(row[@"message"], 14.0, UIFontWeightRegular,
                                       [UIColor secondaryLabelColor]);
        message.textAlignment = NSTextAlignmentCenter;
        message.numberOfLines = 2;
        message.frame = CGRectMake(32.0, 146.0, width - 64.0, 40.0);
        [container addSubview:message];
        return;
    }
    if ([kind isEqualToString:@"banner"]) {
        UIView *banner = [[UIView alloc]
            initWithFrame:CGRectMake(16.0, 4.0, width - 32.0, height - 8.0)];
        banner.backgroundColor = LCNPSBCardColor();
        banner.layer.cornerRadius = 16.0;
        banner.layer.cornerCurve = kCACornerCurveContinuous;
        UIImageView *icon = [[UIImageView alloc]
            initWithImage:LCNPSBSymbol(row[@"icon"], 16.0, row[@"color"])];
        icon.frame = CGRectMake(14.0, (height - 8.0 - 20.0) / 2.0, 20.0, 20.0);
        [banner addSubview:icon];
        UILabel *label = LCNPSBLabel(row[@"text"], 14.0, UIFontWeightMedium,
                                     [UIColor labelColor]);
        label.numberOfLines = 2;
        label.frame = CGRectMake(42.0, 4.0, width - 32.0 - 54.0, height - 16.0);
        [banner addSubview:label];
        [container addSubview:banner];
        return;
    }
    if ([kind isEqualToString:@"footer"]) {
        UILabel *label = LCNPSBLabel(row[@"text"], 12.5, UIFontWeightRegular,
                                     [UIColor secondaryLabelColor]);
        label.textAlignment = NSTextAlignmentCenter;
        label.numberOfLines = 2;
        label.frame = CGRectMake(24.0, 6.0, width - 48.0, height - 12.0);
        [container addSubview:label];
        return;
    }
    if ([kind isEqualToString:@"section"]) {
        UILabel *label = LCNPSBLabel(row[@"text"], 17.0, UIFontWeightBold,
                                     [UIColor labelColor]);
        label.frame = CGRectMake(20.0, 8.0, width - 40.0, 24.0);
        [container addSubview:label];
        return;
    }
    if ([kind isEqualToString:@"disclosure"] || [kind isEqualToString:@"more"]) {
        UIView *card = [[UIView alloc]
            initWithFrame:CGRectMake(16.0, 4.0, width - 32.0, height - 8.0)];
        LCNPSBStyleCard(card);
        UILabel *label = LCNPSBLabel(row[@"text"], 15.0, UIFontWeightSemibold,
                                     [UIColor labelColor]);
        label.frame = CGRectMake(16.0, 0, width - 90.0, height - 8.0);
        [card addSubview:label];
        if ([kind isEqualToString:@"disclosure"]) {
            // 原生 chevron 圆钮：30pt 圆形实色底，
            // 展开朝下、收起旋转朝右；不拦截点击，整卡点按照旧。
            UIView *chevronButton = [[UIView alloc] initWithFrame:
                CGRectMake(width - 32.0 - 40.0,
                           (height - 8.0 - 30.0) / 2.0, 30.0, 30.0)];
            chevronButton.userInteractionEnabled = NO;
            LCNPSBApplyFlatStyle(chevronButton, 15.0,
                [UIColor tertiarySystemFillColor]);
            UIImageSymbolConfiguration *chevronConfiguration =
                [UIImageSymbolConfiguration
                    configurationWithPointSize:11.0
                                        weight:UIImageSymbolWeightSemibold];
            UIImageView *chevron = [[UIImageView alloc] initWithImage:
                [[UIImage systemImageNamed:@"chevron.down"
                         withConfiguration:chevronConfiguration]
                    imageWithTintColor:[UIColor secondaryLabelColor]
                         renderingMode:UIImageRenderingModeAlwaysOriginal]];
            chevron.contentMode = UIViewContentModeCenter;
            chevron.frame = chevronButton.bounds;
            chevron.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                                       UIViewAutoresizingFlexibleHeight;
            if (!LCNPSBBool(row[@"expanded"], NO)) {
                chevron.transform =
                    CGAffineTransformMakeRotation(-M_PI_2);
            }
            [chevronButton addSubview:chevron];
            [card addSubview:chevronButton];
        }
        [container addSubview:card];
        return;
    }
    if ([kind isEqualToString:@"allUpdate"]) {
        UIButton *button = [UIButton buttonWithType:UIButtonTypeCustom];
        LCNPSBApplyFlatStyle(button, 18.0, [UIColor systemBlueColor]);
        button.contentEdgeInsets = UIEdgeInsetsMake(0, 16, 0, 16);
        [button setTitle:[NSString stringWithFormat:@"全部更新（%@）", row[@"count"]]
                forState:UIControlStateNormal];
        [button setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        button.titleLabel.font = [UIFont systemFontOfSize:17.0 weight:UIFontWeightBold];
        button.frame = CGRectMake(16.0, 6.0, width - 32.0, height - 12.0);
        [button addTarget:self action:@selector(updateAll)
         forControlEvents:UIControlEventTouchUpInside];
        [container addSubview:button];
        return;
    }
    if ([kind isEqualToString:@"clipboard"]) {
        UIView *card = [[UIView alloc]
            initWithFrame:CGRectMake(16.0, 4.0, width - 32.0, height - 8.0)];
        LCNPSBStyleCard(card);
        UILabel *label = LCNPSBLabel(@"剪贴板里可能有下载链接", 15.0,
                                     UIFontWeightSemibold, [UIColor labelColor]);
        label.frame = CGRectMake(16.0, 0, width - 180.0, height - 8.0);
        [card addSubview:label];
        UIButton *view = LCNPSBBlueCapsule(@"查看", nil);
        view.frame = CGRectMake(width - 32.0 - 112.0, (height - 8.0 - 34.0) / 2.0,
                                64.0, 34.0);
        [view addTarget:self action:@selector(viewClipboardLink)
       forControlEvents:UIControlEventTouchUpInside];
        [card addSubview:view];
        UIButton *dismiss = [UIButton buttonWithType:UIButtonTypeCustom];
        LCNPSBStyleNeutralButton(dismiss, 17.0);
        dismiss.tintColor = [UIColor labelColor];
        [dismiss setImage:LCNPSBSymbol(@"xmark", 12.0, nil)
                 forState:UIControlStateNormal];
        dismiss.frame = CGRectMake(width - 32.0 - 40.0, (height - 8.0 - 34.0) / 2.0,
                                   34.0, 34.0);
        [dismiss addTarget:self action:@selector(dismissClipboard)
          forControlEvents:UIControlEventTouchUpInside];
        [card addSubview:dismiss];
        [container addSubview:card];
        return;
    }
    if ([kind isEqualToString:@"batch"]) {
        NSDictionary *batch = row[@"batch"];
        UIView *card = [[UIView alloc]
            initWithFrame:CGRectMake(16.0, 4.0, width - 32.0, height - 8.0)];
        LCNPSBStyleCard(card);
        NSString *text = [NSString stringWithFormat:@"批量安装：已完成 %@/%@",
            batch[@"done"], batch[@"total"]];
        if ([batch[@"failed"] integerValue] > 0) {
            text = [text stringByAppendingFormat:@" · 失败 %@ 个", batch[@"failed"]];
        }
        UILabel *label = LCNPSBLabel(text, 14.0, UIFontWeightSemibold,
                                     [UIColor labelColor]);
        label.frame = CGRectMake(16.0, 8.0, width - 64.0, 22.0);
        [card addSubview:label];
        UIProgressView *progress = [[UIProgressView alloc]
            initWithProgressViewStyle:UIProgressViewStyleDefault];
        progress.progress = [batch[@"total"] floatValue] > 0
            ? [batch[@"done"] floatValue] / [batch[@"total"] floatValue] : 0;
        progress.frame = CGRectMake(16.0, height - 24.0, width - 64.0, 4.0);
        [card addSubview:progress];
        [container addSubview:card];
        return;
    }
    if ([kind isEqualToString:@"source"]) {
        LCNPSBCardView *card = [self sourceCard:row[@"record"]
                                          width:width - 36.0 height:96.0];
        card.frame = CGRectMake(18.0, 5.0, width - 36.0, 96.0);
        [container addSubview:card];
        return;
    }
    NSArray *entries = row[@"entries"];
    BOOL grid = entries.count > 1 || [_store layoutModeForPage:page] == 1;
    CGFloat cardWidth = grid ? (width - 32.0 - 10.0) / 2.0 : width - 32.0;
    for (NSUInteger i = 0; i < entries.count; i++) {
        CGFloat x = 16.0 + i * (cardWidth + 10.0);
        LCNPSBCardView *card = nil;
        if ([kind isEqualToString:@"app"]) {
            card = [self appCard:entries[i] width:cardWidth
                          height:height - 8.0 compact:grid update:NO];
        } else if ([kind isEqualToString:@"update"]) {
            card = [self appCard:entries[i] width:cardWidth
                          height:height - 8.0 compact:grid update:YES];
        } else if ([kind isEqualToString:@"ignored"]) {
            card = [self ignoredCard:entries[i] width:cardWidth
                              height:height - 8.0 compact:grid];
        } else if ([kind isEqualToString:@"recent"]) {
            card = [self recentCard:entries[i] width:cardWidth
                             height:height - 8.0 compact:grid];
        } else if ([kind isEqualToString:@"download"]) {
            card = [self downloadCard:entries[i] width:cardWidth
                               height:height - 8.0 compact:grid];
        }
        if (card != nil) {
            card.frame = CGRectMake(x, 4.0, cardWidth, height - 8.0);
            [container addSubview:card];
        }
    }
}

#pragma mark 卡片

- (NSString *)sourceStatusText:(NSDictionary *)record {
    NSString *recordID = record[@"id"];
    if ([_store.refreshing containsObject:recordID]) {
        NSNumber *progress = _store.refreshProgress[recordID];
        if (progress != nil && progress.doubleValue > 0) {
            return [NSString stringWithFormat:@"正在刷新 %ld%%",
                (long)llround(progress.doubleValue * 100)];
        }
        return @"正在刷新…";
    }
    NSString *cooldown = [_store blacklistCooldownTextForRecord:record];
    if (cooldown.length > 0) return cooldown;
    if (LCNPSBString(record[@"lastError"]).length > 0) {
        return [NSString stringWithFormat:@"刷新失败 · %@", record[@"lastError"]];
    }
    NSInteger locked = [_store lockedCountForRecord:record];
    NSInteger filtered = [_store filteredCountForRecord:record];
    NSMutableArray *parts = [NSMutableArray array];
    NSTimeInterval fetched = [record[@"lastFetchedAt"] doubleValue];
    if (fetched > 0) {
        [parts addObject:[NSString stringWithFormat:@"%@更新",
            LCNPSBRelativeDate([NSDate dateWithTimeIntervalSince1970:fetched], YES, NO)]];
    } else {
        [parts addObject:@"尚未刷新"];
    }
    if (locked > 0) [parts addObject:[NSString stringWithFormat:@"%ld 个待解锁", (long)locked]];
    if (filtered > 0) [parts addObject:[NSString stringWithFormat:@"已过滤 %ld 个", (long)filtered]];
    return [parts componentsJoinedByString:@" · "];
}

- (LCNPSBCardView *)sourceCard:(NSDictionary *)record
                         width:(CGFloat)width height:(CGFloat)height {
    LCNPSBCardView *card = [[LCNPSBCardView alloc]
        initWithFrame:CGRectMake(0, 0, width, height)];
    // 源长按只拖动换位，不弹菜单；删除走左滑按钮。
    card.contextMenuEnabled = NO;
    NSDictionary *payload = _store.payloads[record[@"id"]];
    UIColor *tint = LCNPSBColorFromHex(payload[@"tintColor"] ?:
        _store.metadata[record[@"id"]][@"tintColor"]);
    BOOL enabled = LCNPSBBool(record[@"enabled"], YES);
    card.backgroundColor = [tint colorWithAlphaComponent:0.16];
    card.layer.cornerRadius = 28.0;
    card.layer.cornerCurve = kCACornerCurveContinuous;
    card.alpha = enabled ? 1.0 : 0.55;
    LCNPSBIconView *icon = [[LCNPSBIconView alloc]
        initWithFrame:CGRectMake(16.0, (height - 56.0) / 2.0, 56.0, 56.0)];
    icon.layer.cornerRadius = 28.0;
    [icon configureWithURLString:payload[@"iconURL"] ?:
            _store.metadata[record[@"id"]][@"iconURL"]
                            name:[_store sourceNameForRecord:record]
                            tint:tint localPath:nil];
    [card addSubview:icon];
    CGFloat textX = 86.0;
    CGFloat textWidth = width - textX - 92.0;
    UILabel *name = LCNPSBLabel([_store sourceNameForRecord:record], 19.0,
                                UIFontWeightSemibold, [UIColor labelColor]);
    name.frame = CGRectMake(textX, 16.0, textWidth, 24.0);
    [card addSubview:name];
    UILabel *status = LCNPSBLabel([self sourceStatusText:record], 13.0,
                                  UIFontWeightRegular, [UIColor secondaryLabelColor]);
    status.frame = CGRectMake(textX, 42.0, textWidth, 18.0);
    [card addSubview:status];
    UILabel *url = LCNPSBLabel(record[@"urlString"], 11.0, UIFontWeightRegular,
                               [UIColor tertiaryLabelColor]);
    url.frame = CGRectMake(textX, 62.0, textWidth, 16.0);
    [card addSubview:url];
    NSNumber *count = [_store appCountForRecord:record];
    UILabel *countLabel = LCNPSBLabel(
        count != nil ? [NSString stringWithFormat:@"%@ 个应用", count] : @"—",
        12.0, UIFontWeightSemibold, [UIColor labelColor]);
    countLabel.textAlignment = NSTextAlignmentCenter;
    countLabel.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.55];
    countLabel.layer.cornerRadius = 12.0;
    countLabel.clipsToBounds = YES;
    countLabel.frame = CGRectMake(width - 86.0, 14.0, 70.0, 24.0);
    [card addSubview:countLabel];
    UISwitch *toggle = [[UISwitch alloc] initWithFrame:CGRectZero];
    toggle.on = enabled;
    toggle.transform = CGAffineTransformMakeScale(0.78, 0.78);
    toggle.frame = CGRectMake(width - 70.0, 48.0, 51.0, 31.0);
    objc_setAssociatedObject(toggle, @"recordID", record[@"id"],
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [toggle addTarget:self action:@selector(sourceToggleChanged:)
     forControlEvents:UIControlEventValueChanged];
    [card addSubview:toggle];
    __weak typeof(self) weakSelf = self;
    card.onTap = ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf.editingSources) return;
        if (!LCNPSBBool(record[@"enabled"], YES)) {
            [strongSelf showToast:@"这个源已暂停，先打开开关"];
            return;
        }
        [strongSelf openSourceDetail:record];
    };
    return card;
}

- (void)sourceToggleChanged:(UISwitch *)sender {
    NSString *recordID = objc_getAssociatedObject(sender, @"recordID");
    for (NSDictionary *record in _store.records) {
        if ([record[@"id"] isEqualToString:recordID]) {
            [_store setRecord:record enabled:sender.on];
            break;
        }
    }
}

- (void)handlePillTapForEntry:(NSDictionary *)entry {
    NSDictionary *state = [_store installStateForEntry:entry];
    NSString *kind = state[@"kind"] ?: state[@"state"];
    NSDictionary *job = state[@"job"];
    LCNPSBDownloadEngine *engine = [LCNPSBDownloadEngine sharedEngine];
    if ([kind isEqualToString:@"notInstalled"] ||
        [kind isEqualToString:@"updateAvailable"]) {
        NSDictionary *queued = [_store enqueueEntry:entry version:nil];
        NSString *state = queued[@"state"];
        if (queued == nil) {
            [self showToast:_store.globalError.length > 0
                ? _store.globalError
                : @"这个应用没有可下载的安装包"];
        } else if ([state isEqualToString:@"downloading"] ||
                   [state isEqualToString:@"preparing"]) {
            [self showToast:@"开始下载"];
        } else if ([state isEqualToString:@"queued"]) {
            [self showToast:@"已加入下载，排队中"];
        } else if ([state isEqualToString:@"paused"]) {
            [self showToast:@"继续下载"];
        } else {
            [self showToast:@"已加入下载"];
        }
        [self reloadAll];
    } else if ([kind isEqualToString:@"queued"]) {
        // 排队点按与商店/桌面同一口径：真暂停（旧口径源页
        // 点排队是优先下载，看着像点暂停没反应，三边不一致）；
        // 再点续传走 paused 分支，优先走下载页/全部更新。
        [engine pauseJob:job];
        [self showToast:@"已暂停"];
        [self reloadAll];
    } else if ([kind isEqualToString:@"installing"]) {
        // 与商店同一口径：待发送点按催派发、已暂停点按恢复、
        // 等待确认点按暂停等待（不打失败）。
        NSString *dispatch = LCNPSBString(state[@"dispatchState"]) ?:
            (LCNPSBString(job[@"dispatchState"]) ?: @"");
        if ([dispatch isEqualToString:@"deferred"] ||
            [dispatch isEqualToString:@"pausedDispatch"]) {
            [_store resumeDispatchForJob:job];
            [self showToast:@"正在发送安装"];
        } else {
            [_store pauseDispatchForJob:job];
            [self showToast:@"已暂停等待安装"];
        }
        [self reloadAll];
    } else if ([kind isEqualToString:@"installed"]) {
        [self openInstalledForEntry:entry];
    } else if ([kind isEqualToString:@"locked"]) {
        NSDictionary *best = [_store bestEntryForEntry:entry];
        for (NSDictionary *record in _store.records) {
            if ([record[@"id"] isEqualToString:best[@"sourceID"]]) {
                [self presentUnlockForRecord:record];
                return;
            }
        }
        [self showToast:@"这个应用需要解锁后才能下载"];
    } else if ([kind isEqualToString:@"downloading"] ||
               [kind isEqualToString:@"connecting"] ||
               [kind isEqualToString:@"preparing"]) {
        [engine pauseJob:job];
    } else if ([kind isEqualToString:@"paused"]) {
        [engine resumeJob:job];
        [self showToast:@"继续下载"];
        [self reloadAll];
    } else if ([kind isEqualToString:@"downloadFailed"]) {
        [engine resumeJob:job];
        [self showToast:@"重新下载"];
        [self reloadAll];
    } else if ([kind isEqualToString:@"installFailed"]) {
        [_store queueDispatchForJob:job manual:YES];
        [self showToast:@"正在重新发送安装"];
    }
}

- (void)openInstalledForEntry:(NSDictionary *)entry {
    // 已是最新行打开钉住文件夹的那份，与图标/版本同一份；
    // 其余打开宽松认到的那份，与按钮「打开」显示口径一致。
    LCNPAppModel *installed = entry[@"upToDateInstalled"] != nil
        ? [_store installedCopyForUpToDateEntry:entry]
        : [_store displayInstalledAppForEntry:entry];
    if (installed == nil) {
        [self showToast:@"没找到已安装的应用，可能已被卸载"];
        [_store refreshInstalled];
        return;
    }
    [[LCNPDesktopManager sharedManager] launchAppFromFloatingDock:installed];
}

- (LCNPSBCardView *)appCard:(NSDictionary *)entry
                      width:(CGFloat)width height:(CGFloat)height
                    compact:(BOOL)compact update:(BOOL)isUpdate {
    NSDictionary *snapshot = [_store cardStateForEntry:entry];
    NSDictionary *best = snapshot[@"best"];
    NSDictionary *app = best[@"app"];
    NSDictionary *latest = snapshot[@"latest"];
    NSDictionary *state = snapshot[@"state"];
    LCNPAppModel *installed = snapshot[@"installed"];
    NSUInteger memberCount = [snapshot[@"memberCount"] unsignedIntegerValue];
    NSString *sourceText = memberCount > 1
        ? [NSString stringWithFormat:@"%@ · %lu 个源",
            best[@"sourceName"], (unsigned long)memberCount]
        : best[@"sourceName"];
    if ([snapshot[@"bound"] boolValue]) {
        sourceText = [sourceText stringByAppendingString:@" · 已绑定"];
    }
    UIColor *tint = LCNPSBColorFromHex(app[@"tintColor"] ?: best[@"sourceTint"]);
    // 已是最新行以已装包为准：名称/图标/版本都认钉住文件夹
    // 的那份已装，源版本只作标注。旧口径全取源 best 成员，
    // 源包名与已装不一致/同包多份时图标版本跟桌面那份对不上，
    // 更新装完源版本没变看着也像没同步。
    BOOL isUpToDate = [snapshot[@"upToDate"] boolValue];
    NSDictionary *upToDateInfo = snapshot[@"upToDateInstalledInfo"];
    NSString *displayName = app[@"name"];
    if (isUpToDate) {
        if (installed.displayName.length > 0) {
            displayName = installed.displayName;
        } else if (LCNPSBString(upToDateInfo[@"name"]).length > 0) {
            displayName = upToDateInfo[@"name"];
        }
    }
    NSString *versionText = nil;
    if (isUpdate && installed != nil) {
        versionText = [NSString stringWithFormat:@"%@ → %@ · %@",
            installed.versionString ?: @"?", latest[@"version"] ?: @"?",
            LCNPSBBytes([latest[@"size"] longLongValue])];
    } else if (isUpToDate) {
        NSString *installedVersion =
            installed.versionString.length > 0
                ? installed.versionString
                : (LCNPSBString(upToDateInfo[@"version"]) ?: @"?");
        NSString *sourceVersion = LCNPSBString(latest[@"version"]);
        if (sourceVersion.length > 0 &&
            LCNPCompareVersions(sourceVersion, installedVersion) !=
                NSOrderedSame) {
            versionText = [NSString stringWithFormat:@"已装 %@ · 源 %@",
                installedVersion, sourceVersion];
        } else {
            versionText = [NSString stringWithFormat:@"%@ · 源同版",
                installedVersion];
        }
    } else {
        versionText = [NSString stringWithFormat:@"%@ · %@",
            latest[@"version"] ?: @"?",
            LCNPSBBytes([latest[@"size"] longLongValue])];
    }
    NSString *failure = state[@"message"];
    NSDictionary *job = state[@"job"];
    LCNPSBCardView *card = [[LCNPSBCardView alloc]
        initWithFrame:CGRectMake(0, 0, width, height)];
    LCNPSBStyleCard(card);
    __weak typeof(self) weakSelf = self;
    if (!compact) {
        LCNPSBIconView *icon = [[LCNPSBIconView alloc]
            initWithFrame:CGRectMake(12.0, (height - 56.0) / 2.0, 56.0, 56.0)];
        if (isUpToDate && installed != nil) {
            [icon configureWithInstalledApp:installed name:displayName
                                       tint:tint];
        } else {
            [icon configureWithURLString:app[@"iconURL"] name:displayName
                                    tint:tint localPath:nil];
        }
        [card addSubview:icon];
        CGFloat textX = 80.0;
        CGFloat textWidth = width - textX - 116.0;
        UILabel *name = LCNPSBLabel(displayName, 16.0, UIFontWeightSemibold,
                                    [UIColor labelColor]);
        name.frame = CGRectMake(textX, 12.0, textWidth, 21.0);
        [card addSubview:name];
        UILabel *version = LCNPSBLabel(versionText, 12.0, UIFontWeightRegular,
                                       [UIColor secondaryLabelColor]);
        version.frame = CGRectMake(textX, 35.0, textWidth, 16.0);
        [card addSubview:version];
        UILabel *chip = LCNPSBSourceChipLabel(sourceText, tint, NO);
        chip.frame = CGRectMake(textX, 53.0, textWidth, 16.0);
        [card addSubview:chip];
        CGFloat extraY = 71.0;
        if (isUpdate && LCNPSBString(latest[@"localizedDescription"]).length > 0) {
            UILabel *notes = LCNPSBLabel(latest[@"localizedDescription"], 12.5,
                                         UIFontWeightRegular,
                                         [UIColor secondaryLabelColor]);
            // 两行封顶、尾部省略号：长简介截断在卡内，
            // 不溢出卡片（行高已按两行预留，见 heightForRow）。
            notes.numberOfLines = 2;
            notes.lineBreakMode = NSLineBreakByTruncatingTail;
            notes.clipsToBounds = YES;
            notes.frame = CGRectMake(textX, extraY, textWidth, 32.0);
            [card addSubview:notes];
            extraY += 34.0;
        }
        if (failure.length > 0) {
            UILabel *failureLabel = LCNPSBLabel(failure, 12.0, UIFontWeightMedium,
                                                [UIColor systemRedColor]);
            failureLabel.numberOfLines = 2;
            failureLabel.lineBreakMode = NSLineBreakByTruncatingTail;
            failureLabel.clipsToBounds = YES;
            failureLabel.frame = CGRectMake(textX, extraY, textWidth, 30.0);
            [card addSubview:failureLabel];
        }
        if (_selecting && _page == 1) {
            BOOL selected = [_selectedKeys containsObject:entry[@"groupKey"]];
            UIImageView *check = [[UIImageView alloc] initWithImage:
                LCNPSBSymbol(selected ? @"checkmark.circle.fill" : @"circle",
                             26.0, selected ? [UIColor systemBlueColor]
                                            : [UIColor tertiaryLabelColor])];
            check.frame = CGRectMake(width - 46.0, (height - 30.0) / 2.0, 30.0, 30.0);
            [card addSubview:check];
        } else {
            LCNPSBStatePill *pill = [[LCNPSBStatePill alloc]
                initWithFrame:CGRectMake(width - 116.0, (height - 30.0) / 2.0,
                                         104.0, 30.0)];
            [pill configureWithState:state compact:NO];
            pill.onTap = ^{ [weakSelf handlePillTapForEntry:entry]; };
            pill.onLongPress = ^{
                NSDictionary *current = [weakSelf.store installStateForEntry:entry];
                if (current[@"job"] != nil) {
                    [[LCNPSBDownloadEngine sharedEngine] cancelJob:current[@"job"] deleteFiles:YES];
                    [[LCNPSBStore sharedStore] noteJobDeleted:current[@"job"][@"id"]];
                    [weakSelf showToast:@"已取消下载"];
                }
            };
            [card addSubview:pill];
            if (isUpdate) {
                // 三点对齐：右缘与下方胶囊右缘齐平（同为距卡
                // 右 12），中心与名称行中心同高，不再居中悬在
                // 胶囊上方。
                UIButton *ellipsis = [UIButton buttonWithType:UIButtonTypeCustom];
                LCNPSBStyleNeutralButton(ellipsis, 14.0);
                [ellipsis setImage:LCNPSBSymbol(@"ellipsis", 15.0,
                    [UIColor labelColor]) forState:UIControlStateNormal];
                ellipsis.frame = CGRectMake(width - 48.0, 8.0, 36.0, 28.0);
                ellipsis.showsMenuAsPrimaryAction = YES;
                ellipsis.menu = [self updateMenuForEntry:entry];
                [card addSubview:ellipsis];
            }
        }
    } else {
        // 网格卡收紧：图标/文字上移，胶囊距上方来源行
        // 间距由约 8 收至约 3（行高同步 112→104）。
        LCNPSBIconView *icon = [[LCNPSBIconView alloc]
            initWithFrame:CGRectMake(10.0, 7.0, 52.0, 52.0)];
        if (isUpToDate && installed != nil) {
            [icon configureWithInstalledApp:installed name:displayName
                                       tint:tint];
        } else {
            [icon configureWithURLString:app[@"iconURL"] name:displayName
                                    tint:tint localPath:nil];
        }
        [card addSubview:icon];
        // 状态环与胶囊同基线：胶囊贴卡底（y=height-35，高 26，
        // 中心 height-22），环中心跟同一值。更新卡比应用卡高，
        // 环写死 y 时胶囊下沉、环不动，三卡看着错位。
        LCNPSBStatusRing *ring = [[LCNPSBStatusRing alloc]
            initWithFrame:CGRectMake(25.0, height - 33.0, 22.0, 22.0)];
        ring.kind = state[@"kind"] ?: state[@"state"];
        ring.fraction = [state[@"progress"] doubleValue];
        [card addSubview:ring];
        CGFloat textX = 74.0;
        CGFloat textWidth = width - textX - 10.0;
        UILabel *name = LCNPSBLabel(displayName, 15.0, UIFontWeightSemibold,
                                    [UIColor labelColor]);
        // 更新卡右上角有三点按钮，名称宽度让出其位置，
        // 长名称省略号截断不钻到三点底下。
        name.frame = CGRectMake(textX, 8.0,
            isUpdate ? MAX(0.0, textWidth - 38.0) : textWidth, 20.0);
        [card addSubview:name];
        UILabel *version = LCNPSBLabel(versionText, 11.0, UIFontWeightRegular,
                                       [UIColor secondaryLabelColor]);
        version.frame = CGRectMake(textX, 29.0, textWidth, 15.0);
        [card addSubview:version];
        UILabel *chip = LCNPSBSourceChipLabel(sourceText, tint, YES);
        chip.frame = CGRectMake(textX, 44.0, textWidth, 14.0);
        [card addSubview:chip];
        if (failure.length > 0) {
            UILabel *failureLabel = LCNPSBLabel(failure, 10.5, UIFontWeightMedium,
                                                [UIColor systemRedColor]);
            failureLabel.frame = CGRectMake(textX, 58.0, textWidth, 14.0);
            [card addSubview:failureLabel];
        }
        if (_selecting && _page == 1) {
            BOOL selected = [_selectedKeys containsObject:entry[@"groupKey"]];
            UIImageView *check = [[UIImageView alloc] initWithImage:
                LCNPSBSymbol(selected ? @"checkmark.circle.fill" : @"circle",
                             24.0, selected ? [UIColor systemBlueColor]
                                            : [UIColor tertiaryLabelColor])];
            check.frame = CGRectMake(width - 40.0, height - 36.0, 28.0, 28.0);
            [card addSubview:check];
        } else {
            LCNPSBStatePill *pill = [[LCNPSBStatePill alloc]
                initWithFrame:CGRectMake(textX, height - 35.0, 92.0, 26.0)];
            [pill configureWithState:state compact:YES];
            pill.onTap = ^{ [weakSelf handlePillTapForEntry:entry]; };
            pill.onLongPress = ^{
                NSDictionary *current = [weakSelf.store installStateForEntry:entry];
                if (current[@"job"] != nil) {
                    [[LCNPSBDownloadEngine sharedEngine] cancelJob:current[@"job"] deleteFiles:YES];
                    [[LCNPSBStore sharedStore] noteJobDeleted:current[@"job"][@"id"]];
                    [weakSelf showToast:@"已取消下载"];
                }
            };
            [card addSubview:pill];
            if (isUpdate) {
                // 三点对齐（网格）：右缘距卡右 10 与卡内边距
                // 齐平，中心与名称行中心同高。
                UIButton *ellipsis = [UIButton buttonWithType:UIButtonTypeCustom];
                LCNPSBStyleNeutralButton(ellipsis, 14.0);
                [ellipsis setImage:LCNPSBSymbol(@"ellipsis", 14.0,
                    [UIColor labelColor]) forState:UIControlStateNormal];
                ellipsis.frame = CGRectMake(width - 46.0, 4.0, 36.0, 28.0);
                ellipsis.showsMenuAsPrimaryAction = YES;
                ellipsis.menu = [self updateMenuForEntry:entry];
                [card addSubview:ellipsis];
            }
        }
    }
    card.onTap = ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf.selecting && strongSelf.page == 1) {
            if ([strongSelf.selectedKeys containsObject:entry[@"groupKey"]]) {
                [strongSelf.selectedKeys removeObject:entry[@"groupKey"]];
            } else {
                [strongSelf.selectedKeys addObject:entry[@"groupKey"]];
            }
            [strongSelf reloadAll];
            return;
        }
        [strongSelf openAppDetail:entry];
    };
    card.menuProvider = ^UIMenu *{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        NSMutableArray *children = [NSMutableArray array];
        if (installed != nil) {
            [children addObject:[UIAction actionWithTitle:@"打开应用"
                image:LCNPSBSymbol(@"arrow.up.forward.app", 14, nil) identifier:nil
                handler:^(__kindof UIAction *action) {
                    [strongSelf openInstalledForEntry:entry];
                }]];
        }
        if (LCNPSBString(latest[@"downloadURL"]).length > 0) {
            [children addObject:[UIAction actionWithTitle:@"复制链接"
                image:LCNPSBSymbol(@"link", 14, nil) identifier:nil
                handler:^(__kindof UIAction *action) {
                    [UIPasteboard generalPasteboard].string = latest[@"downloadURL"];
                    [strongSelf showCopyToast:@"已复制下载链接"];
                }]];
        }
        if (entry[@"groupKey"] != nil) {
            BOOL bound = [strongSelf.store isManuallyBoundEntry:entry];
            [children addObject:[UIAction
                actionWithTitle:bound ? @"重新绑定已装应用"
                                      : @"绑定已装应用"
                image:LCNPSBSymbol(@"link", 14, nil)
                identifier:nil
                handler:^(__kindof UIAction *action) {
                    [strongSelf presentBindingPickerForEntry:entry];
                }]];
            if (bound) {
                [children addObject:[UIAction
                    actionWithTitle:@"解除绑定"
                    image:LCNPSBSymbol(@"xmark.circle", 14, nil)
                    identifier:nil
                    handler:^(__kindof UIAction *action) {
                        [strongSelf.store unbindEntry:entry];
                        [strongSelf showToast:@"已解除绑定，恢复自动匹配"];
                    }]];
            }
        }
        if (installed != nil) {
            UIAction *uninstall = [UIAction actionWithTitle:@"卸载应用"
                image:LCNPSBSymbol(@"trash", 14, nil) identifier:nil
                handler:^(__kindof UIAction *action) {
                    [strongSelf confirmUninstall:installed];
                }];
            uninstall.attributes = UIMenuElementAttributesDestructive;
            [children addObject:uninstall];
        }
        return children.count > 0
            ? [UIMenu menuWithTitle:displayName children:children] : nil;
    };
    return card;
}

- (UIMenu *)updateMenuForEntry:(NSDictionary *)entry {
    __weak typeof(self) weakSelf = self;
    return [UIMenu menuWithTitle:@"" children:@[
        [UIAction actionWithTitle:@"跳过此版本"
                            image:LCNPSBSymbol(@"forward.end", 14, nil)
                       identifier:nil handler:^(__kindof UIAction *action) {
            BOOL done = [weakSelf.store skipVersionForEntry:entry];
            [weakSelf showToast:done ? @"已跳过此版本"
                : @"没认准这个更新，请下拉刷新后重试"];
        }],
        [UIAction actionWithTitle:@"忽略此应用"
                            image:LCNPSBSymbol(@"eye.slash", 14, nil)
                       identifier:nil handler:^(__kindof UIAction *action) {
            BOOL done = [weakSelf.store ignoreEntry:entry];
            [weakSelf showToast:done ? @"已忽略此应用的更新"
                : @"没认准这个更新，请下拉刷新后重试"];
        }],
    ]];
}

- (LCNPSBCardView *)ignoredCard:(NSDictionary *)entry
                          width:(CGFloat)width height:(CGFloat)height
                        compact:(BOOL)compact {
    LCNPSBCardView *card = [self appCard:entry width:width height:height
                                 compact:compact update:NO];
    // 状态胶囊（打开）与「恢复」不能叠在同一位置：旧口径恢复
    // 按钮直接盖在胶囊右半边，两字重叠且胶囊点按区被挡。
    // 网格卡底行两按钮等宽并排（状态环让位、原因行在按钮
    // 上方）；列表卡右侧上下两按钮同宽，原因行在左下。
    LCNPSBStatePill *pill = nil;
    for (UIView *subview in [card.subviews copy]) {
        if ([subview isKindOfClass:[LCNPSBStatePill class]]) {
            pill = (LCNPSBStatePill *)subview;
        } else if (compact &&
                   [subview isKindOfClass:[LCNPSBStatusRing class]]) {
            [subview removeFromSuperview];
        }
    }
    UIButton *restore = [UIButton buttonWithType:UIButtonTypeCustom];
    [restore setTitle:@"恢复" forState:UIControlStateNormal];
    [restore setTitleColor:[UIColor systemBlueColor] forState:UIControlStateNormal];
    restore.titleLabel.font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightSemibold];
    LCNPSBStyleNeutralButton(restore, 15.0);
    restore.contentEdgeInsets = UIEdgeInsetsMake(0, 12, 0, 12);
    if (compact) {
        CGFloat buttonWidth = (width - 28.0) / 2.0;
        pill.frame = CGRectMake(10.0, height - 35.0, buttonWidth, 26.0);
        restore.layer.cornerRadius = 13.0;
        restore.frame = CGRectMake(18.0 + buttonWidth, height - 35.0,
                                   buttonWidth, 26.0);
    } else {
        pill.frame = CGRectMake(width - 116.0, 8.0, 104.0, 30.0);
        restore.layer.cornerRadius = 15.0;
        restore.frame = CGRectMake(width - 116.0, height - 40.0, 104.0, 30.0);
    }
    __weak typeof(self) weakSelf = self;
    [restore addAction:[UIAction actionWithHandler:^(__kindof UIAction *action) {
        [weakSelf.store unignoreEntry:entry];
        [weakSelf showToast:@"已恢复更新提醒"];
    }] forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:restore];
    UILabel *reason = LCNPSBLabel(entry[@"ignoreReason"] ?: @"已忽略", 11.5,
                                  UIFontWeightRegular, [UIColor secondaryLabelColor]);
    reason.frame = compact
        ? CGRectMake(10.0, height - 53.0, width - 20.0, 14.0)
        : CGRectMake(80.0, height - 18.0, width - 204.0, 14.0);
    [card addSubview:reason];
    return card;
}

/// 最近更新卡：与商店最近更新行同一信息（名称/版本·来源/
/// 日期），认准那份显示「打开」点按打开，认不准显示
/// 「已更新」不留死按钮（点按提示去桌面打开对应应用）。
- (LCNPSBCardView *)recentCard:(NSDictionary *)row
                         width:(CGFloat)width height:(CGFloat)height
                       compact:(BOOL)compact {
    LCNPSBCardView *card = [[LCNPSBCardView alloc]
        initWithFrame:CGRectMake(0, 0, width, height)];
    LCNPSBStyleCard(card);
    card.contextMenuEnabled = NO;
    LCNPAppModel *app = [row[@"app"] isKindOfClass:[LCNPAppModel class]]
        ? row[@"app"] : nil;
    CGFloat iconSize = compact ? 48.0 : 56.0;
    LCNPSBIconView *icon = [[LCNPSBIconView alloc]
        initWithFrame:CGRectMake(12.0, 12.0, iconSize, iconSize)];
    icon.layer.cornerRadius = iconSize * 0.24;
    if (app != nil) {
        [icon configureWithInstalledApp:app name:row[@"name"]
                                   tint:[UIColor systemBlueColor]];
    } else {
        [icon configureWithURLString:row[@"iconURL"] name:row[@"name"]
                                tint:[UIColor systemBlueColor]
                           localPath:nil];
    }
    [card addSubview:icon];
    CGFloat textX = 12.0 + iconSize + 10.0;
    CGFloat textWidth = MAX(0.0, width - textX - 12.0);
    UILabel *name = LCNPSBLabel(row[@"name"], compact ? 15.0 : 16.0,
                                UIFontWeightSemibold, [UIColor labelColor]);
    name.frame = CGRectMake(textX, 12.0, textWidth, 21.0);
    [card addSubview:name];
    NSString *versionLine = [row[@"sourceName"] length] > 0
        ? [NSString stringWithFormat:@"版本 %@ · 来源 %@",
              row[@"toVersion"], row[@"sourceName"]]
        : [NSString stringWithFormat:@"版本 %@", row[@"toVersion"]];
    if ([row[@"fromVersion"] length] > 0 &&
        ![row[@"fromVersion"] isEqualToString:row[@"toVersion"]]) {
        versionLine = [NSString stringWithFormat:@"%@ → %@",
            row[@"fromVersion"], versionLine];
    }
    UILabel *subtitle = LCNPSBLabel(versionLine, 12.0,
        UIFontWeightRegular, [UIColor secondaryLabelColor]);
    subtitle.frame = CGRectMake(textX, 34.0, textWidth, 16.0);
    [card addSubview:subtitle];
    NSDate *date = [row[@"date"] isKindOfClass:[NSDate class]]
        ? row[@"date"] : nil;
    UILabel *dateLabel = LCNPSBLabel(
        date != nil && date.timeIntervalSince1970 > 0
            ? LCNPSBRelativeDate(date, NO, YES) : @"",
        11.5, UIFontWeightRegular, [UIColor tertiaryLabelColor]);
    // 日期左、按钮右同一行：日期宽度收到按钮左缘之前，
    // 完整日期（如 2026-12-22）不被按钮遮住。
    CGFloat dateX = compact ? 12.0 : textX;
    dateLabel.frame = CGRectMake(dateX, height - 27.5,
        MAX(0.0, width - 76.0 - dateX - 8.0), 15.0);
    [card addSubview:dateLabel];
    // 与已是最新状态胶囊统一：打开绿底、白字、13pt 半粗，
    // 圆角取高度一半的真胶囊（旧蓝按钮圆角 18 大于半高，
    // 两端被压成尖角椭圆）。认不准的「已更新」同形灰底。
    UIButton *action = LCNPSBBlueCapsule(app != nil ? @"打开" : @"已更新",
                                         nil);
    // 按钮高度适当收小（网格 26→24、列表 30→24），
    // 下方留出 8pt 间距不再贴卡底；按钮中心与日期行
    // 中心对齐（同为 height-20），日期在左、按钮在右。
    action.frame = CGRectMake(width - 76.0, height - 32.0, 64.0, 24.0);
    LCNPSBApplyFlatStyle(action, action.frame.size.height / 2.0,
        app != nil ? [UIColor systemGreenColor]
                   : [UIColor tertiarySystemFillColor]);
    [action setTitleColor:app != nil ? [UIColor whiteColor]
                                     : [UIColor secondaryLabelColor]
                 forState:UIControlStateNormal];
    action.tintColor = app != nil ? [UIColor whiteColor]
                                  : [UIColor secondaryLabelColor];
    action.titleLabel.font = [UIFont systemFontOfSize:13.0
                                               weight:UIFontWeightSemibold];
    [card addSubview:action];
    __weak typeof(self) weakSelf = self;
    void (^open)(void) = ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf == nil) return;
        if (app != nil) {
            [[LCNPDesktopManager sharedManager]
                launchAppFromFloatingDock:app];
        } else {
            [strongSelf showToast:
                @"同包名有多份应用，请从桌面打开对应应用"];
        }
    };
    card.onTap = open;
    [action addAction:[UIAction actionWithHandler:
        ^(__kindof UIAction *action) { open(); }]
        forControlEvents:UIControlEventTouchUpInside];
    return card;
}

- (NSString *)dispatchTextForJob:(NSDictionary *)job {
    NSString *dispatch = job[@"dispatchState"];
    if ([dispatch isEqualToString:@"deferred"]) {
        // 待发送给原因：前面有任务在等 LC 确认是排队堵住；
        // 无排队标记是旧残留任务，不会自动发，手动点发送。
        for (NSDictionary *other in
             [[LCNPSBDownloadEngine sharedEngine] jobsSnapshot]) {
            if (![other[@"id"] isEqualToString:job[@"id"]] &&
                [other[@"dispatchState"] isEqualToString:@"waitingResult"]) {
                return [NSString stringWithFormat:
                    @"待发送 · 等「%@」安装完",
                    other[@"appName"] ?: @"前一个应用"];
            }
        }
        if ([job[@"dispatchQueuedAt"] doubleValue] <= 0) {
            return @"待发送 · 点发送安装";
        }
        return @"排队待发送";
    }
    if ([dispatch isEqualToString:@"waitingResult"]) {
        // 不显示等待秒数，改显示全程进度百分比，与商店/
        // 桌面「安装中 %」同口径：安装段 91% 起按派发时长
        // 估算爬升、99% 封顶，装完变「已安装」。
        NSTimeInterval started = [job[@"dispatchStartedAt"] doubleValue];
        NSTimeInterval elapsed = started > 0
            ? [[NSDate date] timeIntervalSince1970] - started : 0;
        return [NSString stringWithFormat:@"等待 LC 安装确认 %ld%%",
            (long)llround(LCNPSBOverallInstallProgress(elapsed) * 100)];
    }
    if ([dispatch isEqualToString:@"pausedDispatch"]) {
        return @"已暂停安装 · 点发送安装继续";
    }
    if ([dispatch isEqualToString:@"succeeded"]) return @"已安装";
    if ([dispatch isEqualToString:@"failed"]) {
        return LCNPSBString(job[@"dispatchMessage"]) ?: @"安装失败";
    }
    return @"待发送 · 点发送安装";
}

- (LCNPSBCardView *)downloadCard:(NSDictionary *)job
                           width:(CGFloat)width height:(CGFloat)height
                         compact:(BOOL)compact {
    LCNPSBCardView *card = [[LCNPSBCardView alloc]
        initWithFrame:CGRectMake(0, 0, width, height)];
    LCNPSBStyleCard(card);
    NSString *state = job[@"state"];
    BOOL active = ![state isEqualToString:@"completed"] &&
                  ![state isEqualToString:@"failed"];
    // 列表整行跟应用列表一致；网格半宽走 compact：
    // 图标缩小、文字右移收窄、提示整行、底部按钮自适应，
    // 名称 / 版本·大小 / 来源 / 进度互不重叠。
    CGFloat sideMargin = compact ? 10.0 : 14.0;
    // 网格：图标与右边三行文字整块对齐——图标 52 高，
    // 名称/版本/来源行高与间距自适应排满同样的 52
    // （20+1+15+1+15），上下缘齐平（y 10–62）。
    // 列表：图标自适应调小到 46，与右边三行文字整块
    // 对齐（19+1+13+1+13=47≈46，y 10–56/57）。
    CGFloat iconSize = compact ? 52.0 : 46.0;
    LCNPSBIconView *icon = [[LCNPSBIconView alloc]
        initWithFrame:CGRectMake(sideMargin, 10.0, iconSize, iconSize)];
    [icon configureWithURLString:job[@"iconURL"] name:job[@"appName"]
                            tint:[UIColor systemBlueColor]
                       localPath:job[@"localIconPath"]];
    [card addSubview:icon];
    CGFloat textX = 70.0;
    CGFloat textWidth = MAX(0.0, width - textX - sideMargin);
    UILabel *name = LCNPSBLabel(job[@"appName"], 15.0,
                                UIFontWeightSemibold, [UIColor labelColor]);
    name.frame = CGRectMake(textX, 10.0, textWidth,
                            compact ? 20.0 : 19.0);
    name.adjustsFontSizeToFitWidth = YES;
    name.minimumScaleFactor = 0.85;
    [card addSubview:name];
    long long total = [job[@"totalBytes"] longLongValue];
    long long downloaded = [[LCNPSBDownloadEngine sharedEngine]
        downloadedBytesForJob:job];
    long long jobSpeed = [[LCNPSBDownloadEngine sharedEngine] speedForJob:job];
    // 版本号和来源跟应用列表一样显示；旧任务没存来源时按包名回目录里找。
    NSString *versionText = LCNPSBString(job[@"version"]);
    NSString *sourceText = LCNPSBString(job[@"sourceName"]);
    NSString *sourceTint = LCNPSBString(job[@"sourceTint"]);
    if (sourceText.length == 0 && LCNPSBString(job[@"bundleIdentifier"]).length > 0) {
        for (NSDictionary *entry in [_store catalogEntries]) {
            NSDictionary *match = nil;
            for (NSDictionary *member in [_store membersForEntry:entry]) {
                if (match == nil &&
                    [member[@"app"][@"bundleIdentifier"]
                        isEqualToString:job[@"bundleIdentifier"]]) {
                    match = member;
                }
            }
            if (match != nil) {
                sourceText = match[@"sourceName"];
                sourceTint = match[@"app"][@"tintColor"] ?: match[@"sourceTint"];
                if (versionText.length == 0) {
                    versionText = [[_store latestVersionForApp:match[@"app"]][@"version"]
                        description];
                }
                break;
            }
        }
    }
    if (sourceText.length == 0) {
        sourceText = LCNPSBBool(job[@"isLinkDownload"], NO) ? @"链接下载"
            : LCNPSBBool(job[@"isLocalFile"], NO) ? @"本地文件" : @"未知来源";
    }
    NSString *versionLine = nil;
    if (active && total > 0) {
        versionLine = [NSString stringWithFormat:@"%@ · %@ / %@",
            versionText.length > 0 ? versionText : @"?",
            LCNPSBBytes(downloaded), LCNPSBBytes(total)];
    } else if (!active && ![state isEqualToString:@"failed"]) {
        versionLine = [NSString stringWithFormat:@"%@ · %@ · %@",
            versionText.length > 0 ? versionText : @"本地文件",
            LCNPSBBytes(total), [self dispatchTextForJob:job]];
    } else {
        versionLine = [NSString stringWithFormat:@"%@ · %@",
            versionText.length > 0 ? versionText : @"?",
            LCNPSBBytes(total > 0 ? total : downloaded)];
    }
    UILabel *versionLabel = LCNPSBLabel(versionLine, compact ? 11.0 : 11.5,
                                        UIFontWeightRegular,
                                        [UIColor secondaryLabelColor]);
    versionLabel.frame = CGRectMake(textX, compact ? 31.0 : 30.0,
                                    textWidth, compact ? 15.0 : 13.0);
    // 长状态文字（如已终止安装提示）完整显示不被遮：
    // 文字整行宽，必要时微缩字号。
    versionLabel.adjustsFontSizeToFitWidth = YES;
    versionLabel.minimumScaleFactor = 0.85;
    [card addSubview:versionLabel];
    UILabel *sourceChip = LCNPSBSourceChipLabel(sourceText,
        LCNPSBColorFromHex(sourceTint), compact);
    sourceChip.frame = CGRectMake(textX, compact ? 47.0 : 44.0,
                                  textWidth, compact ? 15.0 : 13.0);
    [card addSubview:sourceChip];
    // 错误/限流退避单独一行，不再挤掉版本和来源。
    NSString *notice = nil;
    UIColor *noticeColor = [UIColor systemRedColor];
    if ([state isEqualToString:@"failed"]) {
        notice = LCNPSBString(job[@"errorMessage"]) ?: @"下载失败";
    } else if ([LCNPSBString(job[@"errorMessage"]) hasPrefix:@"服务器限流"] ||
               [LCNPSBString(job[@"errorMessage"]) containsString:@"自动重试"]) {
        notice = job[@"errorMessage"];
        noticeColor = [UIColor systemOrangeColor];
    } else if (compact && active && jobSpeed > 0) {
        // 非网格列表的速度已在进度胶囊里显示，灰字再写一遍会重复且被胶囊挡住；
        // 网格胶囊只显示百分比，灰字速度保留。
        notice = LCNPSBSpeed(jobSpeed);
        noticeColor = [UIColor secondaryLabelColor];
    }
    if (notice.length > 0) {
        UILabel *noticeLabel = LCNPSBLabel(notice, 11.5, UIFontWeightMedium,
                                           noticeColor);
        noticeLabel.frame = compact
            ? CGRectMake(sideMargin, 66.0, width - sideMargin * 2.0, 15.0)
            : CGRectMake(textX, 59.0, textWidth, 14.0);
        [card addSubview:noticeLabel];
    }
    __weak typeof(self) weakSelf = self;
    LCNPSBDownloadEngine *engine = [LCNPSBDownloadEngine sharedEngine];
    if (active) {
        NSDictionary *pillState = @{
            @"kind": [state isEqualToString:@"paused"] ? @"paused"
                : [state isEqualToString:@"queued"] ? @"queued"
                : [state isEqualToString:@"preparing"] ? @"connecting"
                : @"downloading",
            @"job": job,
            // 下载页与商店同口径全程进度（下载段 0–90%），
            // 不在下载页先冲 100% 再到商店回头。
            @"progress": @(LCNPSBOverallDownloadProgress(
                [engine progressForJob:job])),
            @"speed": @([engine speedForJob:job]),
        };
        CGFloat pillX = compact ? sideMargin : textX;
        CGFloat pillWidth = compact
            ? MIN(128.0, MAX(0.0, width - sideMargin * 2.0))
            : MIN(168.0, MAX(0.0, width - textX - sideMargin));
        // 胶囊底距与上方留白一致（同为 10），在文字下方，
        // 不遮版本/来源文字。
        LCNPSBStatePill *pill = [[LCNPSBStatePill alloc] initWithFrame:
            CGRectMake(pillX, height - 38.0,
                       pillWidth, 28.0)];
        [pill configureWithState:pillState compact:compact];
        pill.onTap = ^{
            if ([job[@"state"] isEqualToString:@"paused"]) [engine resumeJob:job];
            else [engine pauseJob:job];
        };
        pill.onLongPress = ^{
            [engine cancelJob:job deleteFiles:YES];
            [[LCNPSBStore sharedStore] noteJobDeleted:job[@"id"]];
            [weakSelf showToast:@"已取消下载"];
        };
        [card addSubview:pill];
    } else {
        NSMutableArray<UIButton *> *buttons = [NSMutableArray array];
        if ([state isEqualToString:@"failed"]) {
            UIButton *retry = LCNPSBBlueCapsule(@"重试", nil);
            [retry addAction:[UIAction actionWithHandler:
                ^(__kindof UIAction *action) { [engine resumeJob:job]; }]
                forControlEvents:UIControlEventTouchUpInside];
            [buttons addObject:retry];
        } else {
            NSString *dispatch = job[@"dispatchState"];
            BOOL dispatchFailed =
                [dispatch isEqualToString:@"failed"];
            BOOL reinstallInstalled =
                [dispatch isEqualToString:@"succeeded"] &&
                LCNPSBBool(job[@"isLocalFile"], NO) &&
                !LCNPSBBool(job[@"isAPK"], NO);
            if (dispatchFailed || reinstallInstalled) {
                // 安装失败（含选终止）不再用蓝色「重新发送」
                // 文字胶囊，改与导入包装完再装同一枚安装
                // 图标按钮：底部 Dock「下载」同款云朵下
                // 箭头，与分享/删除同底色、同 labelColor、
                // 同尺寸（布局按无标题图标按钮给宽）。
                // 导入过的包装完原包还在任务目录里，点按
                // 直接再装（同包仍在当前页弹新装/覆盖/
                // 取消），不用重新手动导一次；源/商店下载
                // 装完不加，避免误触重装覆盖。
                UIButton *install =
                    [UIButton buttonWithType:UIButtonTypeCustom];
                LCNPSBStyleNeutralButton(install, 14.0);
                [install setImage:LCNPSBSymbol(
                    @"icloud.and.arrow.down", 16.0,
                    [UIColor labelColor])
                    forState:UIControlStateNormal];
                install.accessibilityLabel = @"安装";
                [install addAction:[UIAction actionWithHandler:
                    ^(__kindof UIAction *action) {
                        if (reinstallInstalled) {
                            NSURL *fileURL = [[LCNPSBDownloadEngine
                                sharedEngine] finalFileURLForJob:job];
                            if (![[NSFileManager defaultManager]
                                    fileExistsAtPath:fileURL.path]) {
                                [weakSelf showToast:
                                    @"安装包文件不见了，请重新导入"];
                                return;
                            }
                        }
                        [weakSelf.store queueDispatchForJob:job
                                                     manual:YES];
                    }] forControlEvents:UIControlEventTouchUpInside];
                [buttons addObject:install];
            } else if (![dispatch isEqualToString:@"succeeded"] &&
                       ![dispatch isEqualToString:@"waitingResult"]) {
                UIButton *send = LCNPSBBlueCapsule(@"发送安装", nil);
                [send addAction:[UIAction actionWithHandler:
                    ^(__kindof UIAction *action) {
                        if ([dispatch isEqualToString:@"deferred"] ||
                            [dispatch isEqualToString:@"pausedDispatch"]) {
                            [weakSelf.store resumeDispatchForJob:job];
                        } else {
                            [weakSelf.store queueDispatchForJob:job
                                                         manual:YES];
                        }
                    }] forControlEvents:UIControlEventTouchUpInside];
                [buttons addObject:send];
            }
            UIButton *share = [UIButton buttonWithType:UIButtonTypeCustom];
            LCNPSBStyleNeutralButton(share, 14.0);
            [share setImage:LCNPSBSymbol(@"square.and.arrow.up", 16.0,
                [UIColor labelColor]) forState:UIControlStateNormal];
            [share addAction:[UIAction actionWithHandler:
                ^(__kindof UIAction *action) { [weakSelf shareJob:job]; }]
                forControlEvents:UIControlEventTouchUpInside];
            [buttons addObject:share];
        }
        UIButton *delete = [UIButton buttonWithType:UIButtonTypeCustom];
        LCNPSBStyleNeutralButton(delete, 14.0);
        [delete setImage:LCNPSBSymbol(@"trash", 15.0, [UIColor labelColor])
                forState:UIControlStateNormal];
        [delete addAction:[UIAction actionWithHandler:
            ^(__kindof UIAction *action) {
                [engine cancelJob:job deleteFiles:YES];
                [[LCNPSBStore sharedStore] noteJobDeleted:job[@"id"]];
            }]
            forControlEvents:UIControlEventTouchUpInside];
        [buttons addObject:delete];
        CGFloat buttonMargin = compact ? 8.0 : 14.0;
        CGFloat buttonGap = compact ? 4.0 : 6.0;
        CGFloat iconButtonWidth = compact ? 30.0 : 36.0;
        NSInteger iconButtonCount = 0;
        for (UIButton *button in buttons) {
            if (button.titleLabel.text.length == 0) iconButtonCount++;
        }
        // 文字按钮按标题实宽自适应：胶囊左右内边距各 16，
        // 旧固定 84 装不下 15pt「发送安装」四字（约 92），
        // 字被截断。按字体量宽+内边距，封顶卡内剩余宽度。
        NSString *titleText = @"";
        for (UIButton *button in buttons) {
            if (button.titleLabel.text.length > titleText.length) {
                titleText = button.titleLabel.text;
            }
        }
        UIFont *titleFont = [UIFont systemFontOfSize:compact ? 13.0 : 15.0
                                              weight:UIFontWeightSemibold];
        CGFloat titleTextWidth = [titleText
            sizeWithAttributes:@{NSFontAttributeName: titleFont}].width;
        CGFloat titleNeeded = ceil(titleTextWidth) +
            (compact ? 16.0 : 32.0) + 4.0;
        CGFloat titleAvailable = MAX(48.0, width - buttonMargin * 2.0 -
            iconButtonCount * (iconButtonWidth + buttonGap));
        CGFloat titleButtonWidth = MIN(titleAvailable,
                                       MAX(64.0, titleNeeded));
        // 列表：三个按钮移到文字下方靠右，版本/来源文字
        // 整行完整显示不被遮；网格半宽卡按钮行左缘与
        // 来源文字左缘对齐、贴在来源行下方。
        BOOL alignWithSource = notice.length == 0;
        CGFloat buttonsTotalWidth = 0.0;
        for (UIButton *button in buttons) {
            buttonsTotalWidth += button.titleLabel.text.length > 0
                ? titleButtonWidth : iconButtonWidth;
        }
        if (buttons.count > 1) {
            buttonsTotalWidth += buttonGap * (buttons.count - 1);
        }
        CGFloat buttonsLeft = width - buttonMargin - buttonsTotalWidth;
        if (alignWithSource && compact) {
            buttonsLeft = MAX(buttonMargin,
                              MIN(textX, buttonsLeft));
        }
        CGFloat buttonX = buttonsLeft + buttonsTotalWidth;
        for (UIButton *button in buttons) {
            BOOL isTitleButton = button.titleLabel.text.length > 0;
            CGFloat buttonWidth = isTitleButton ? titleButtonWidth
                                                : iconButtonWidth;
            if (isTitleButton) {
                button.titleLabel.adjustsFontSizeToFitWidth = YES;
                button.titleLabel.minimumScaleFactor = 0.70;
                if (compact) {
                    button.titleLabel.font =
                        [UIFont systemFontOfSize:13.0
                                          weight:UIFontWeightSemibold];
                    button.contentEdgeInsets = UIEdgeInsetsMake(0, 4, 0, 4);
                }
            }
            buttonX -= buttonWidth;
            // 按钮锚卡底，底距与上方留白一致（同为 10）：
            // 列表无提示卡高 100 按钮 y=62 在来源行下缘
            // 57 之下，有提示卡高 117 按钮 y=79 在提示行
            // 下缘 73 之下；网格同理不压文字/提示。
            CGFloat buttonY = height - 38.0;
            button.frame = CGRectMake(buttonX, buttonY, buttonWidth, 28.0);
            [card addSubview:button];
            buttonX -= buttonGap;
        }
    }
    return card;
}

- (void)shareJob:(NSDictionary *)job {
    NSURL *fileURL = [[LCNPSBDownloadEngine sharedEngine] finalFileURLForJob:job];
    if (![[NSFileManager defaultManager] fileExistsAtPath:fileURL.path]) {
        [self showToast:@"安装包文件不见了"];
        return;
    }
    UIActivityViewController *activity = [[UIActivityViewController alloc]
        initWithActivityItems:@[fileURL] applicationActivities:nil];
    activity.popoverPresentationController.sourceView = self.view;
    activity.popoverPresentationController.sourceRect =
        CGRectMake(self.view.bounds.size.width / 2.0,
                   self.view.bounds.size.height / 2.0, 1.0, 1.0);
    [self presentViewController:activity animated:YES completion:nil];
}

#pragma mark 动作

- (void)showToast:(NSString *)text {
    UILabel *toast = LCNPSBLabel(text, 14.0, UIFontWeightSemibold,
                                 [UIColor whiteColor]);
    toast.backgroundColor = [UIColor colorWithWhite:0.12 alpha:0.92];
    toast.layer.cornerRadius = 18.0;
    toast.clipsToBounds = YES;
    toast.textAlignment = NSTextAlignmentCenter;
    CGSize size = [text sizeWithAttributes:@{NSFontAttributeName: toast.font}];
    CGFloat toastWidth = MIN(self.view.bounds.size.width - 48.0, size.width + 36.0);
    toast.frame = CGRectMake((self.view.bounds.size.width - toastWidth) / 2.0,
                             CGRectGetMinY(_dockView.frame) - 56.0,
                             toastWidth, 38.0);
    toast.alpha = 0.0;
    [self.view addSubview:toast];
    [UIView animateWithDuration:0.22 animations:^{ toast.alpha = 1.0; }
                     completion:^(BOOL finished) {
        [UIView animateWithDuration:0.3 delay:1.6 options:0
                         animations:^{ toast.alpha = 0.0; }
                         completion:^(BOOL done) { [toast removeFromSuperview]; }];
    }];
}

/// 复制成功提示：顶部蓝色胶囊，白字；不挡触摸，
/// 顶部提示。其他提示仍走底部 showToast。
- (void)showCopyToast:(NSString *)text {
    for (UIView *old in [self.view.subviews copy]) {
        if (old.tag == 741001) [old removeFromSuperview];
    }
    UIView *toast = [[UIView alloc] initWithFrame:CGRectZero];
    toast.tag = 741001;
    toast.userInteractionEnabled = NO;
    toast.backgroundColor = [UIColor systemBlueColor];
    toast.layer.cornerRadius = 19.0;
    toast.layer.cornerCurve = kCACornerCurveContinuous;
    toast.clipsToBounds = YES;
    UILabel *label = LCNPSBLabel(text, 14.0, UIFontWeightSemibold,
                                 [UIColor whiteColor]);
    label.textAlignment = NSTextAlignmentCenter;
    CGSize size = [text sizeWithAttributes:@{NSFontAttributeName: label.font}];
    CGFloat toastWidth = MIN(self.view.bounds.size.width - 48.0,
                             size.width + 36.0);
    CGFloat top = self.view.safeAreaInsets.top + 10.0;
    toast.frame = CGRectMake((self.view.bounds.size.width - toastWidth) / 2.0,
                             top - 8.0, toastWidth, 38.0);
    label.frame = toast.bounds;
    label.autoresizingMask =
        UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [toast addSubview:label];
    toast.alpha = 0.0;
    [self.view addSubview:toast];
    [UIView animateWithDuration:0.22 animations:^{
        toast.alpha = 1.0;
        CGRect frame = toast.frame;
        frame.origin.y = top;
        toast.frame = frame;
    } completion:^(BOOL finished) {
        [UIView animateWithDuration:0.3 delay:1.6 options:0
                         animations:^{ toast.alpha = 0.0; }
                         completion:^(BOOL done) {
            [toast removeFromSuperview];
        }];
    }];
}

- (void)toggleEditSources {
    _editingSources = !_editingSources;
    [_tables[0] setEditing:_editingSources animated:YES];
    if (!_editingSources) {
        NSMutableArray<NSString *> *ids = [NSMutableArray array];
        for (NSDictionary *record in _store.records) [ids addObject:record[@"id"]];
        [_store applyRecordOrder:ids];
    }
    [self reloadAll];
}

- (void)toggleLayout:(UIButton *)sender {
    NSInteger page = sender.tag;
    [_store setLayoutMode:[_store layoutModeForPage:page] == 1 ? 0 : 1
                  forPage:page];
}

- (void)toggleSelecting {
    _selecting = !_selecting;
    if (!_selecting) [_selectedKeys removeAllObjects];
    [self reloadAll];
}

- (void)selectAllVisible {
    for (NSDictionary *entry in [self visibleAppEntries]) {
        [_selectedKeys addObject:entry[@"groupKey"]];
    }
    [self reloadAll];
}

- (void)batchInstall {
    // 与多选/全选同一口径走 visibleAppEntries：搜索选中的
    // 已过滤条目、源筛选选中的筛选源成员（preferredMemberID）
    // 都按看到的那份入队，不从默认目录反查换成员/漏条目。
    // 同 groupKey 多卡（搜索按源分卡）去重一份，优先保留带
    // preferredMemberID 的卡。
    NSMutableArray *entries = [NSMutableArray array];
    NSMutableDictionary<NSString *, NSNumber *> *indexByGroupKey =
        [NSMutableDictionary dictionary];
    for (NSDictionary *entry in [self visibleAppEntries]) {
        NSString *groupKey = entry[@"groupKey"];
        if (groupKey.length == 0 ||
            ![_selectedKeys containsObject:groupKey]) {
            continue;
        }
        NSNumber *existingIndex = indexByGroupKey[groupKey];
        if (existingIndex == nil) {
            indexByGroupKey[groupKey] = @(entries.count);
            [entries addObject:entry];
        } else if (entries[existingIndex.unsignedIntegerValue]
                       [@"preferredMemberID"] == nil &&
                   entry[@"preferredMemberID"] != nil) {
            entries[existingIndex.unsignedIntegerValue] = entry;
        }
    }
    NSInteger queued = [_store enqueueBatchEntries:entries];
    _selecting = NO;
    [_selectedKeys removeAllObjects];
    [self reloadAll];
    [self showToast:[NSString stringWithFormat:@"已加入 %ld 个批量安装", (long)queued]];
}

- (void)updateAll {
    // 走 _workQueue 批量（与商店全部更新同一路径，全部
    // 暂停排在其后防竞态），跳过原因回传提示不吞。
    __weak typeof(self) weakSelf = self;
    [_store enqueueAllVisibleUpdatesWithCompletion:
        ^(NSInteger queued, NSString *errorMessage) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf == nil) return;
        NSString *text = [NSString stringWithFormat:
            @"已加入 %ld 个更新", (long)queued];
        if (errorMessage.length > 0) {
            text = [text stringByAppendingFormat:@" · %@", errorMessage];
        }
        [strongSelf showToast:text];
        [strongSelf reloadAll];
    }];
}

- (void)searchChanged {
    _searchText = _searchField.text ?: @"";
    _revealLimit = 120;
    // 搜索必须整页重建行数据：走 storeChanged 会被增量
    // 可见格刷新吞掉（签名/目录异步排序竞态时搜「果」
    // 结果不出来）。0.2 秒防抖合并连续输入，过滤结果有
    // visibleCache 缓存，输入不卡。
    [_searchTimer invalidate];
    _searchTimer = [NSTimer scheduledTimerWithTimeInterval:0.2
        target:self selector:@selector(searchTimerFired)
        userInfo:nil repeats:NO];
}
- (void)searchTimerFired {
    _searchTimer = nil;
    [self reloadAll];
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    [textField resignFirstResponder];
    return YES;
}

- (void)pullRefresh:(UIRefreshControl *)refresh {
    NSInteger page = 0;
    for (NSInteger i = 0; i < (NSInteger)_tables.count; i++) {
        if (_tables[i].refreshControl == refresh) page = i;
    }
    if (page == 3) {
        [_store refreshInstalled];
        [_store checkPendingDispatches];
        [refresh endRefreshing];
        [self reloadAll];
        return;
    }
    [_store refreshAllForce:YES completion:^{
        [refresh endRefreshing];
    }];
}

- (void)confirmDeleteRecord:(NSDictionary *)record {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"删除这个源？"
                         message:[_store sourceNameForRecord:record]
                  preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"删除"
        style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
            [weakSelf.store deleteRecord:record];
            [weakSelf showToast:@"已删除源"];
        }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消"
        style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)confirmUninstall:(LCNPAppModel *)installed {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:[NSString stringWithFormat:@"卸载 %@？", installed.displayName]
                         message:@"应用和它的数据会被删除"
                  preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"卸载"
        style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
            [[LCNPDesktopManager sharedManager]
                deleteInstalledAppFromSourceManager:installed];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                [weakSelf.store refreshInstalled];
                [weakSelf reloadAll];
            });
        }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消"
        style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)importHostSources {
    NSDictionary *result = [_store importHostSources];
    [self showToast:[NSString stringWithFormat:@"LC 已添加 %ld 个源 · 新导入 %ld · 已存在 %ld",
        (long)[result[@"hostCount"] integerValue],
        (long)[result[@"added"] integerValue],
        (long)[result[@"skippedExisting"] integerValue]]];
}

- (void)clearFinished {
    NSInteger cleared =
        [[LCNPSBDownloadEngine sharedEngine] clearFinished];
    [self showToast:cleared > 0
        ? [NSString stringWithFormat:@"已清除 %ld 个已完成下载",
              (long)cleared]
        : @"没有可清除的已完成下载"];
    [self reloadAll];
}

- (void)dismissClipboard {
    _clipboardDismissed = YES;
    [self reloadAll];
}

- (void)viewClipboardLink {
    NSString *text = [UIPasteboard generalPasteboard].string ?: @"";
    NSString *parseError = nil;
    NSDictionary *parsed = LCNPSBParseDownloadLink(text, &parseError);
    if (parsed[@"url"] == nil) {
        [self showToast:parseError ?: @"剪贴板里没有可用链接"];
        _clipboardDismissed = YES;
        [self reloadAll];
        return;
    }
    [self presentLinkDownloadWithText:text];
}

- (void)importLocalFiles {
    // 「导入安装」只允许选 .ipa：不放行 APK，也不加
    // UTTypeData（加了所有文件都能选）。按扩展名声明类型，
    // 避免系统未登记 IPA 类型时把 .ipa 也置灰。
    UTType *ipa = [UTType typeWithFilenameExtension:@"ipa"
                                   conformingToType:UTTypeData];
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc]
        initForOpeningContentTypes:@[ipa] asCopy:YES];
    picker.allowsMultipleSelection = YES;
    picker.delegate = self;
    objc_setAssociatedObject(picker, @"purpose", @"import",
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller
didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSString *purpose = objc_getAssociatedObject(controller, @"purpose");
    if ([purpose isEqualToString:@"sourceJSON"]) {
        NSURL *url = urls.firstObject;
        BOOL scoped = [url startAccessingSecurityScopedResource];
        NSData *data = [NSData dataWithContentsOfURL:url];
        if (scoped) [url stopAccessingSecurityScopedResource];
        if (data.length > 0) {
            [_store addLocalSourceData:data suggestedName:url.lastPathComponent];
            [self showToast:@"本地源已导入"];
        } else {
            [self showToast:@"读取源文件失败"];
        }
        return;
    }
    NSInteger queued = [_store enqueueLocalFiles:urls];
    [self showToast:[NSString stringWithFormat:@"已导入 %ld 个安装包", (long)queued]];
}

@end

#pragma mark - 弹窗与详情页

static UINavigationController *LCNPSBSheet(UIViewController *root) {
    UINavigationController *navigation =
        [[UINavigationController alloc] initWithRootViewController:root];
    navigation.modalPresentationStyle = UIModalPresentationPageSheet;
    return navigation;
}

static void LCNPSBAddCloseButton(UIViewController *viewController) {
    viewController.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemClose
            target:viewController action:@selector(lcnpsb_close)];
}

@interface UIViewController (LCNPSBClose)
- (void)lcnpsb_close;
@end

@implementation UIViewController (LCNPSBClose)
- (void)lcnpsb_close {
    [self dismissViewControllerAnimated:YES completion:nil];
}
@end

/// 手动绑定选择列表：已装应用名称/版本/包名，可搜索；
/// 选中即绑定当前条目到那份已装（同包多份逐份列，认准拷贝）。
@interface LCNPSBBindingPickerViewController : UITableViewController
    <UISearchResultsUpdating>
@property (nonatomic, strong) LCNPSBStore *store;
@property (nonatomic, strong) NSDictionary *entry;
@property (nonatomic, copy) void (^onPicked)(LCNPAppModel *installed);
@property (nonatomic, strong) NSArray<LCNPAppModel *> *allApps;
@property (nonatomic, strong) NSArray<LCNPAppModel *> *shownApps;
@end

@implementation LCNPSBBindingPickerViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"绑定已装应用";
    LCNPSBAddCloseButton(self);
    _allApps = [_store allInstalledApps];
    _shownApps = _allApps;
    UISearchController *search =
        [[UISearchController alloc] initWithSearchResultsController:nil];
    search.searchResultsUpdater = self;
    search.obscuresBackgroundDuringPresentation = NO;
    search.searchBar.placeholder = @"搜名称或包名";
    self.navigationItem.searchController = search;
    self.navigationItem.hidesSearchBarWhenScrolling = NO;
    self.definesPresentationContext = YES;
    [self.tableView registerClass:[UITableViewCell class]
           forCellReuseIdentifier:@"binding"];
}

- (void)updateSearchResultsForSearchController:
        (UISearchController *)searchController {
    NSString *query = [searchController.searchBar.text
        stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceCharacterSet]].lowercaseString;
    if (query.length == 0) {
        _shownApps = _allApps;
    } else {
        NSMutableArray *filtered = [NSMutableArray array];
        for (LCNPAppModel *app in _allApps) {
            if ([app.displayName.lowercaseString containsString:query] ||
                [app.bundleId.lowercaseString containsString:query]) {
                [filtered addObject:app];
            }
        }
        _shownApps = filtered;
    }
    [self.tableView reloadData];
}

- (NSInteger)tableView:(UITableView *)tableView
 numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)_shownApps.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell =
        [tableView dequeueReusableCellWithIdentifier:@"binding"
                                        forIndexPath:indexPath];
    LCNPAppModel *app = _shownApps[(NSUInteger)indexPath.row];
    UIListContentConfiguration *content =
        [cell defaultContentConfiguration];
    content.text = app.displayName ?: @"未命名";
    content.secondaryText = [NSString stringWithFormat:@"版本 %@ · %@",
        app.versionString ?: @"?", app.bundleId ?: @""];
    content.secondaryTextProperties.color =
        [UIColor secondaryLabelColor];
    cell.contentConfiguration = content;
    LCNPAppModel *bound = [_store boundInstalledForEntry:_entry];
    BOOL isBound = bound != nil &&
        [bound.bundleId isEqualToString:app.bundleId] &&
        [bound.folderName isEqualToString:app.folderName];
    cell.accessoryType = isBound ? UITableViewCellAccessoryCheckmark
                                 : UITableViewCellAccessoryNone;
    return cell;
}

- (void)tableView:(UITableView *)tableView
didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    LCNPAppModel *app = _shownApps[(NSUInteger)indexPath.row];
    [_store bindEntry:_entry toInstalled:app];
    if (_onPicked != nil) _onPicked(app);
    [self dismissViewControllerAnimated:YES completion:nil];
}

@end

/// 扫码添加源（AVFoundation）。
@interface LCNPSBQRScannerViewController : UIViewController
    <AVCaptureMetadataOutputObjectsDelegate>
@property (nonatomic, copy) void (^onScanned)(NSString *text);
@property (nonatomic, strong) AVCaptureSession *session;
@property (nonatomic, strong) AVCaptureVideoPreviewLayer *previewLayer;
@end

@implementation LCNPSBQRScannerViewController

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    self.previewLayer.frame = self.view.bounds;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    [self lcnp_installEdgeSwipeBackWithTarget:nil action:NULL];
    self.title = @"扫码添加";
    self.view.backgroundColor = [UIColor blackColor];
    LCNPSBAddCloseButton(self);
    AVAuthorizationStatus status =
        [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo];
    if (status == AVAuthorizationStatusNotDetermined) {
        __weak typeof(self) weakSelf = self;
        [AVCaptureDevice requestAccessForMediaType:AVMediaTypeVideo
                                 completionHandler:^(BOOL granted) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (granted) [weakSelf setupScanner];
                else [weakSelf showCameraDenied];
            });
        }];
        return;
    }
    if (status != AVAuthorizationStatusAuthorized) {
        [self showCameraDenied];
        return;
    }
    [self setupScanner];
}

- (void)showCameraDenied {
    UILabel *label = LCNPSBLabel(@"没有摄像头权限，请到系统设置里允许",
                                 16.0, UIFontWeightMedium,
                                 [UIColor whiteColor]);
    label.textAlignment = NSTextAlignmentCenter;
    label.frame = CGRectMake(24.0, 200.0,
                             self.view.bounds.size.width - 48.0, 30.0);
    label.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [self.view addSubview:label];
}

- (void)showScannerMessage:(NSString *)message {
    UILabel *label = LCNPSBLabel(message, 16.0,
                                 UIFontWeightMedium, [UIColor whiteColor]);
    label.textAlignment = NSTextAlignmentCenter;
    label.numberOfLines = 0;
    label.frame = CGRectMake(24.0, 200.0,
                             self.view.bounds.size.width - 48.0, 60.0);
    label.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [self.view addSubview:label];
}

- (void)setupScanner {
    AVCaptureDevice *device =
        [AVCaptureDevice defaultDeviceWithMediaType:AVMediaTypeVideo];
    if (device == nil) {
        UILabel *label = LCNPSBLabel(@"这台设备没有可用摄像头", 16.0,
                                     UIFontWeightMedium, [UIColor whiteColor]);
        label.textAlignment = NSTextAlignmentCenter;
        label.frame = CGRectMake(24.0, 200.0, self.view.bounds.size.width - 48.0, 30.0);
        label.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        [self.view addSubview:label];
        return;
    }
    NSError *error = nil;
    AVCaptureDeviceInput *input =
        [AVCaptureDeviceInput deviceInputWithDevice:device error:&error];
    if (input == nil) {
        [self showScannerMessage:@"摄像头启动失败，请重试或手动粘贴源地址"];
        return;
    }
    _session = [[AVCaptureSession alloc] init];
    if (![_session canAddInput:input]) {
        [self showScannerMessage:@"摄像头启动失败，请重试或手动粘贴源地址"];
        return;
    }
    [_session addInput:input];
    AVCaptureMetadataOutput *output = [[AVCaptureMetadataOutput alloc] init];
    if (![_session canAddOutput:output]) {
        [self showScannerMessage:@"扫码功能启动失败，请手动粘贴源地址"];
        return;
    }
    [_session addOutput:output];
    [output setMetadataObjectsDelegate:self queue:dispatch_get_main_queue()];
    output.metadataObjectTypes = @[AVMetadataObjectTypeQRCode];
    AVCaptureVideoPreviewLayer *preview =
        [AVCaptureVideoPreviewLayer layerWithSession:_session];
    preview.videoGravity = AVLayerVideoGravityResizeAspectFill;
    preview.frame = self.view.bounds;
    self.previewLayer = preview;
    [self.view.layer addSublayer:preview];
    UILabel *hint = LCNPSBLabel(@"把源地址二维码对准画面", 15.0,
                                UIFontWeightMedium, [UIColor whiteColor]);
    hint.textAlignment = NSTextAlignmentCenter;
    hint.frame = CGRectMake(24.0, 120.0, self.view.bounds.size.width - 48.0, 24.0);
    hint.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [self.view addSubview:hint];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [self->_session startRunning];
    });
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    if (_session.isRunning) [_session stopRunning];
}

- (void)captureOutput:(AVCaptureOutput *)output
didOutputMetadataObjects:(NSArray<__kindof AVMetadataObject *> *)metadataObjects
       fromConnection:(AVCaptureConnection *)connection {
    for (AVMetadataObject *object in metadataObjects) {
        if ([object isKindOfClass:[AVMetadataMachineReadableCodeObject class]]) {
            NSString *text = ((AVMetadataMachineReadableCodeObject *)object).stringValue;
            if (text.length > 0) {
                [_session stopRunning];
                void (^callback)(NSString *) = self.onScanned;
                [self dismissViewControllerAnimated:YES completion:^{
                    if (callback != nil) callback(text);
                }];
                return;
            }
        }
    }
}

@end

/// 添加源：多行批量、粘贴、扫码、文件导入，结果逐条显示。
@interface LCNPSBAddSourceViewController : UIViewController
    <UITextViewDelegate, UIDocumentPickerDelegate>
@property (nonatomic, strong) LCNPSBStore *store;
@property (nonatomic, strong) UILabel *hintLabel;
@property (nonatomic, strong) UITextView *textView;
@property (nonatomic, strong) UILabel *countLabel;
@property (nonatomic, strong) NSArray<UIButton *> *optionButtons;
@property (nonatomic, strong) UIButton *addButton;
@property (nonatomic, strong) UILabel *resultLabel;
@end

@implementation LCNPSBAddSourceViewController

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    [self lcnp_installEdgeSwipeBackWithTarget:nil action:NULL];
    self.title = @"添加源";
    self.view.backgroundColor = [UIColor systemGroupedBackgroundColor];
    LCNPSBAddCloseButton(self);
    CGFloat width = self.view.bounds.size.width;
    _hintLabel = LCNPSBLabel(@"粘贴一个或多个源链接（一行一个，或混在文字里）",
                             14.0, UIFontWeightRegular,
                             [UIColor secondaryLabelColor]);
    _hintLabel.numberOfLines = 2;
    _hintLabel.frame = CGRectMake(20.0, 96.0, width - 40.0, 40.0);
    _hintLabel.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [self.view addSubview:_hintLabel];
    _textView = [[UITextView alloc] initWithFrame:CGRectMake(16.0, 140.0,
                                                             width - 32.0, 140.0)];
    _textView.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    _textView.font = [UIFont systemFontOfSize:15.0];
    _textView.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
    _textView.layer.cornerRadius = 16.0;
    _textView.layer.cornerCurve = kCACornerCurveContinuous;
    _textView.keyboardDismissMode = UIScrollViewKeyboardDismissModeInteractive;
    _textView.delegate = self;
    [self.view addSubview:_textView];
    _countLabel = LCNPSBLabel(@"未检测到链接", 13.0, UIFontWeightRegular,
                              [UIColor secondaryLabelColor]);
    _countLabel.frame = CGRectMake(20.0, 288.0, width - 40.0, 20.0);
    _countLabel.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [self.view addSubview:_countLabel];
    NSArray<NSString *> *titles = @[@"粘贴剪贴板", @"扫码添加", @"从文件导入 JSON"];
    NSArray<NSString *> *symbols = @[@"doc.on.clipboard", @"qrcode.viewfinder",
                                     @"folder"];
    NSMutableArray<UIButton *> *options = [NSMutableArray array];
    for (NSInteger i = 0; i < 3; i++) {
        UIButton *button = [UIButton buttonWithType:UIButtonTypeCustom];
        [button setTitle:titles[i] forState:UIControlStateNormal];
        [button setTitleColor:[UIColor systemBlueColor] forState:UIControlStateNormal];
        [button setImage:LCNPSBSymbol(symbols[i], 15.0, [UIColor systemBlueColor])
                forState:UIControlStateNormal];
        button.titleLabel.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightMedium];
        LCNPSBStyleNeutralButton(button, 16.0);
        button.contentEdgeInsets = UIEdgeInsetsMake(0, 16, 0, 16);
        button.frame = CGRectMake(16.0, 320.0 + i * 56.0, width - 32.0, 48.0);
        button.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        button.tag = i;
        [button addTarget:self action:@selector(optionTapped:)
         forControlEvents:UIControlEventTouchUpInside];
        [self.view addSubview:button];
        [options addObject:button];
    }
    _optionButtons = options;
    _addButton = LCNPSBBlueCapsule(@"添加", nil);
    _addButton.frame = CGRectMake(16.0, 496.0, width - 32.0, 50.0);
    _addButton.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    _addButton.titleLabel.font = [UIFont systemFontOfSize:17.0
                                                    weight:UIFontWeightBold];
    [_addButton addTarget:self action:@selector(addTapped)
         forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:_addButton];
    _resultLabel = LCNPSBLabel(@"", 13.0, UIFontWeightRegular,
                               [UIColor secondaryLabelColor]);
    _resultLabel.numberOfLines = 0;
    _resultLabel.frame = CGRectMake(20.0, 558.0, width - 40.0, 120.0);
    _resultLabel.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [self.view addSubview:_resultLabel];
    // 不自动聚焦：打开就弹键盘会盖住下方「添加」按钮，粘贴/扫码/导入
    // 也用不上键盘。用户点输入框时再弹，布局随键盘上移（见下）。
    [[NSNotificationCenter defaultCenter]
        addObserver:self selector:@selector(keyboardWillChangeFrame:)
               name:UIKeyboardWillChangeFrameNotification object:nil];
}

/// 键盘弹起时压缩输入框并把计数/选项/添加按钮整体上移，
/// 让「添加」始终完整露在键盘上方；键盘收起恢复原布局。
- (void)keyboardWillChangeFrame:(NSNotification *)note {
    if (!self.view.window) return;
    CGRect endFrame = [note.userInfo[UIKeyboardFrameEndUserInfoKey] CGRectValue];
    CGRect keyboardFrame = [self.view convertRect:endFrame fromView:nil];
    CGFloat keyboardTop = CGRectGetMinY(keyboardFrame);
    // 添加按钮原底边 546，留 12 间距；键盘没盖到就不用移。
    CGFloat needed = MAX(0.0, 546.0 + 12.0 - keyboardTop);
    if (keyboardTop >= CGRectGetHeight(self.view.bounds)) needed = 0.0;
    // 先压输入框高度（140→最低 52），不够再把提示/输入框一起上推；
    // 上推多了提示会撞标题，键盘期间直接藏提示（输入时用不上）。
    CGFloat shrink = MIN(needed, 88.0);
    CGFloat lift = MIN(MAX(needed - shrink, 0.0), 72.0);
    CGFloat shift = shrink + lift;
    NSTimeInterval duration =
        [note.userInfo[UIKeyboardAnimationDurationUserInfoKey] doubleValue];
    UIViewAnimationCurve curve =
        [note.userInfo[UIKeyboardAnimationCurveUserInfoKey] integerValue];
    [UIView animateWithDuration:duration delay:0.0
                        options:(UIViewAnimationOptions)(curve << 16)
                     animations:^{
        CGFloat width = self.view.bounds.size.width;
        self.hintLabel.hidden = lift > 12.0;
        self.hintLabel.frame = CGRectMake(20.0, 96.0 - lift, width - 40.0, 40.0);
        self.textView.frame = CGRectMake(16.0, 140.0 - lift,
                                         width - 32.0, 140.0 - shrink);
        self.countLabel.frame = CGRectMake(20.0, 288.0 - shift,
                                           width - 40.0, 20.0);
        [self.optionButtons enumerateObjectsUsingBlock:
            ^(UIButton *button, NSUInteger i, BOOL *stop) {
            button.frame = CGRectMake(16.0, 320.0 + i * 56.0 - shift,
                                      width - 32.0, 48.0);
        }];
        self.addButton.frame = CGRectMake(16.0, 496.0 - shift,
                                          width - 32.0, 50.0);
        self.resultLabel.frame = CGRectMake(20.0, 558.0 - shift,
                                            width - 40.0, 120.0);
    } completion:nil];
}

- (void)textViewDidChange:(UITextView *)textView {
    NSArray *links = [_store extractSourceLinks:textView.text];
    _countLabel.text = links.count > 0
        ? [NSString stringWithFormat:@"检测到 %lu 个链接", (unsigned long)links.count]
        : @"未检测到链接";
}

- (void)optionTapped:(UIButton *)sender {
    if (sender.tag == 0) {
        NSString *text = [UIPasteboard generalPasteboard].string ?: @"";
        if (text.length > 0) {
            _textView.text = _textView.text.length > 0
                ? [_textView.text stringByAppendingFormat:@"\n%@", text] : text;
            [self textViewDidChange:_textView];
        }
    } else if (sender.tag == 1) {
        LCNPSBQRScannerViewController *scanner =
            [[LCNPSBQRScannerViewController alloc] init];
        __weak typeof(self) weakSelf = self;
        scanner.onScanned = ^(NSString *text) {
            weakSelf.textView.text = text;
            [weakSelf textViewDidChange:weakSelf.textView];
            [weakSelf addTapped];
        };
        [self presentViewController:LCNPSBSheet(scanner) animated:YES completion:nil];
    } else {
        UTType *json = [UTType typeWithFilenameExtension:@"json"] ?: UTTypeData;
        UIDocumentPickerViewController *picker =
            [[UIDocumentPickerViewController alloc]
                initForOpeningContentTypes:@[json, UTTypeData] asCopy:YES];
        picker.delegate = self;
        [self presentViewController:picker animated:YES completion:nil];
    }
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller
didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *url = urls.firstObject;
    BOOL scoped = [url startAccessingSecurityScopedResource];
    NSData *data = [NSData dataWithContentsOfURL:url];
    if (scoped) [url stopAccessingSecurityScopedResource];
    if (data.length > 0) {
        [_store addLocalSourceData:data suggestedName:url.lastPathComponent];
        [self dismissViewControllerAnimated:YES completion:nil];
    } else {
        _resultLabel.text = @"读取源文件失败";
    }
}

- (void)addTapped {
    NSArray<NSDictionary *> *results = [_store addSourcesFromText:_textView.text];
    if (results.count == 0) {
        [_textView resignFirstResponder];
        _resultLabel.text = @"没有检测到可添加的源链接";
        return;
    }
    NSInteger added = 0, existing = 0;
    NSMutableString *detail = [NSMutableString string];
    for (NSDictionary *result in results) {
        if ([result[@"outcome"] isEqualToString:@"added"]) added++;
        else existing++;
        [detail appendFormat:@"%@ — %@\n", result[@"label"], result[@"link"]];
    }
    if (results.count == 1 && added == 1) {
        [self dismissViewControllerAnimated:YES completion:nil];
        return;
    }
    [_textView resignFirstResponder];
    _resultLabel.text = [NSString stringWithFormat:
        @"成功添加 %ld · 跳过已存在 %ld\n%@", (long)added, (long)existing, detail];
    _textView.text = @"";
    [self textViewDidChange:_textView];
}

@end


/// UDID 商店源解锁。
@interface LCNPSBUnlockViewController : UIViewController
@property (nonatomic, strong) LCNPSBStore *store;
@property (nonatomic, strong) NSDictionary *record;
@property (nonatomic, strong) UITextField *udidField;
@property (nonatomic, strong) UITextField *codeField;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, copy) NSString *payURLString;
@end

@implementation LCNPSBUnlockViewController

- (UITextField *)field:(NSString *)placeholder y:(CGFloat)y {
    UITextField *field = [[UITextField alloc]
        initWithFrame:CGRectMake(16.0, y, self.view.bounds.size.width - 32.0, 50.0)];
    field.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    field.placeholder = placeholder;
    field.font = [UIFont systemFontOfSize:15.0];
    field.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
    field.layer.cornerRadius = 14.0;
    field.layer.cornerCurve = kCACornerCurveContinuous;
    field.leftView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 14.0, 1.0)];
    field.leftViewMode = UITextFieldViewModeAlways;
    field.autocapitalizationType = UITextAutocapitalizationTypeNone;
    field.autocorrectionType = UITextAutocorrectionTypeNo;
    [self.view addSubview:field];
    return field;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    [self lcnp_installEdgeSwipeBackWithTarget:nil action:NULL];
    self.title = @"解锁源";
    self.view.backgroundColor = [UIColor systemGroupedBackgroundColor];
    LCNPSBAddCloseButton(self);
    CGFloat width = self.view.bounds.size.width;
    UILabel *name = LCNPSBLabel([_store sourceNameForRecord:_record], 19.0,
                                UIFontWeightSemibold, [UIColor labelColor]);
    name.frame = CGRectMake(20.0, 96.0, width - 40.0, 26.0);
    [self.view addSubview:name];
    _statusLabel = LCNPSBLabel([_store unlockStateForRecord:_record], 14.0,
                               UIFontWeightRegular, [UIColor secondaryLabelColor]);
    _statusLabel.numberOfLines = 2;
    _statusLabel.frame = CGRectMake(20.0, 126.0, width - 40.0, 40.0);
    _statusLabel.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [self.view addSubview:_statusLabel];
    BOOL autoDetected = NO;
    NSString *prefillUDID = [_store prefillUDIDForRecord:_record
                                             autoDetected:&autoDetected];
    UILabel *hint = LCNPSBLabel(autoDetected
        ? @"已从签名文件自动填入本机 UDID，可修改。填好解锁码后点绑定，"
          @"服务器回复会原样显示。"
        : @"LiveContainer 里拿不到设备 UDID，需要手动填写（填一次会记住）。"
          @"填好 UDID 和解锁码后点绑定，服务器回复会原样显示。",
        13.5, UIFontWeightRegular, [UIColor secondaryLabelColor]);
    hint.numberOfLines = 0;
    hint.frame = CGRectMake(20.0, 170.0, width - 40.0, 58.0);
    hint.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [self.view addSubview:hint];
    _udidField = [self field:@"设备 UDID" y:236.0];
    _udidField.text = prefillUDID;
    _codeField = [self field:@"解锁码" y:298.0];
    _codeField.text = _record[@"unlockCode"];
    UIButton *paste = [UIButton buttonWithType:UIButtonTypeCustom];
    LCNPSBStyleNeutralButton(paste, 16.0);
    paste.contentEdgeInsets = UIEdgeInsetsMake(0, 16, 0, 16);
    [paste setTitle:@"粘贴剪贴板到 UDID" forState:UIControlStateNormal];
    [paste setTitleColor:[UIColor systemBlueColor] forState:UIControlStateNormal];
    paste.titleLabel.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightMedium];
    paste.frame = CGRectMake(16.0, 356.0, width - 32.0, 42.0);
    paste.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [paste addTarget:self action:@selector(pasteTapped)
    forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:paste];
    UIButton *bind = LCNPSBBlueCapsule(@"绑定解锁", nil);
    bind.frame = CGRectMake(16.0, 406.0, width - 32.0, 50.0);
    bind.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    bind.titleLabel.font = [UIFont systemFontOfSize:17.0 weight:UIFontWeightBold];
    [bind addTarget:self action:@selector(bindTapped)
   forControlEvents:UIControlEventTouchUpInside];
    if ([_store blacklistCooldownRemainingForRecord:_record] > 0) {
        bind.enabled = NO;
        bind.alpha = 0.45;
        [bind setTitle:@"冷却中，禁止重复提交" forState:UIControlStateNormal];
    }
    [self.view addSubview:bind];
    UIButton *saveOnly = [UIButton buttonWithType:UIButtonTypeCustom];
    LCNPSBStyleNeutralButton(saveOnly, 16.0);
    saveOnly.contentEdgeInsets = UIEdgeInsetsMake(0, 16, 0, 16);
    [saveOnly setTitle:@"只保存 UDID 并刷新" forState:UIControlStateNormal];
    [saveOnly setTitleColor:[UIColor systemBlueColor] forState:UIControlStateNormal];
    saveOnly.titleLabel.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightMedium];
    saveOnly.frame = CGRectMake(16.0, 466.0, width - 32.0, 42.0);
    saveOnly.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [saveOnly addTarget:self action:@selector(saveOnlyTapped)
       forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:saveOnly];
    NSDictionary *payload = _store.payloads[_record[@"id"]];
    NSString *payURL = LCNPSBString(payload[@"payURL"]) ?:
                       LCNPSBString(payload[@"website"]);
    if (payURL.length > 0) {
        UIButton *pay = [UIButton buttonWithType:UIButtonTypeCustom];
        LCNPSBStyleNeutralButton(pay, 16.0);
        pay.contentEdgeInsets = UIEdgeInsetsMake(0, 16, 0, 16);
        [pay setTitle:@"去源站购买/获取解锁码" forState:UIControlStateNormal];
        [pay setTitleColor:[UIColor systemBlueColor] forState:UIControlStateNormal];
        pay.titleLabel.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightMedium];
        pay.frame = CGRectMake(16.0, 514.0, width - 32.0, 42.0);
        pay.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        _payURLString = payURL;
        // 选择子必须带冒号：payTapped: 带 sender 参数，写成
        // payTapped 点按即 unrecognized selector 闪退（run #78）。
        [pay addTarget:self action:@selector(payTapped:)
      forControlEvents:UIControlEventTouchUpInside];
        [self.view addSubview:pay];
    }
    UILabel *diagnostic = LCNPSBLabel(
        [_store unlockDiagnosticForRecord:_record], 12.0,
        UIFontWeightRegular, [UIColor tertiaryLabelColor]);
    diagnostic.numberOfLines = 0;
    diagnostic.frame = CGRectMake(20.0, 562.0, width - 40.0, 90.0);
    diagnostic.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [self.view addSubview:diagnostic];
}

- (void)pasteTapped {
    _udidField.text = LCNPSBTrim([UIPasteboard generalPasteboard].string ?: @"");
}

- (void)bindTapped {
    // http 明文源：解锁码和 UDID 会明文传输，先弹窗确认再放行。
    NSURL *sourceURL = [NSURL URLWithString:_record[@"urlString"] ?: @""];
    if ([sourceURL.scheme.lowercaseString isEqualToString:@"http"]) {
        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:@"http 明文源"
                             message:@"该源是 http 明文地址，解锁码和 UDID 会明文传输，"
                                     @"路上可能被看到。确认继续解锁？"
                      preferredStyle:UIAlertControllerStyleAlert];
        __weak typeof(self) weakSelf = self;
        [alert addAction:[UIAlertAction actionWithTitle:@"取消"
                                                  style:UIAlertActionStyleCancel
                                                handler:^(UIAlertAction *action) {
            weakSelf.statusLabel.text = @"已取消解锁";
            weakSelf.statusLabel.textColor = [UIColor secondaryLabelColor];
        }]];
        [alert addAction:[UIAlertAction actionWithTitle:@"确认解锁"
                                                  style:UIAlertActionStyleDestructive
                                                handler:^(UIAlertAction *action) {
            [weakSelf performBind];
        }]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }
    [self performBind];
}

- (void)performBind {
    _statusLabel.text = @"正在绑定…";
    __weak typeof(self) weakSelf = self;
    [_store unlockRecord:_record udid:_udidField.text code:_codeField.text
              completion:^(BOOL success, NSString *message) {
        weakSelf.statusLabel.text = message;
        weakSelf.statusLabel.textColor = success
            ? [UIColor systemGreenColor] : [UIColor systemRedColor];
        if (success) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                (int64_t)(1.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                [weakSelf dismissViewControllerAnimated:YES completion:nil];
            });
        }
    }];
}

- (void)saveOnlyTapped {
    [_store setUDID:_udidField.text forRecord:_record];
    _statusLabel.text = @"UDID 已保存，正在刷新源…";
    _statusLabel.textColor = [UIColor secondaryLabelColor];
}

- (void)payTapped:(UIButton *)sender {
    NSString *raw = LCNPSBTrim(_payURLString ?: @"");
    // 模板占位符替换：{udid} 填预填 UDID，{code} 购买页用不上
    // 直接去掉，避免花括号进 URL 构造失败/打开错页。
    NSString *udid = LCNPSBTrim(_udidField.text ?: @"");
    NSRegularExpression *udidRE = [NSRegularExpression
        regularExpressionWithPattern:@"(?i)(?:\\{udid\\}|%7budid%7d)"
                             options:0 error:NULL];
    raw = [udidRE stringByReplacingMatchesInString:raw options:0
        range:NSMakeRange(0, raw.length) withTemplate:udid];
    NSRegularExpression *codeRE = [NSRegularExpression
        regularExpressionWithPattern:@"(?i)(?:\\{code\\}|%7bcode%7d)"
                             options:0 error:NULL];
    raw = [codeRE stringByReplacingMatchesInString:raw options:0
        range:NSMakeRange(0, raw.length) withTemplate:@""];
    NSURL *url = [NSURL URLWithString:raw];
    if (url == nil) {
        // 含中文/空格等未编码字符：整体百分号编码再试。
        NSString *encoded = [raw
            stringByAddingPercentEncodingWithAllowedCharacters:
                [NSCharacterSet characterSetWithCharactersInString:
                    @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"
                    @"0123456789-._~:/?#[]@!$&'()*+,;=%"]];
        url = encoded.length > 0 ? [NSURL URLWithString:encoded] : nil;
    }
    NSString *scheme = url.scheme.lowercaseString;
    BOOL valid = url.host.length > 0 &&
        ([scheme isEqualToString:@"https"] ||
         [scheme isEqualToString:@"http"]);
    if (!valid) {
        [UIPasteboard generalPasteboard].string = raw;
        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:@"链接打不开"
                             message:@"源站链接不完整，已复制到剪贴板，"
                                     @"可粘贴到浏览器打开。"
                      preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"好"
                                                  style:UIAlertActionStyleDefault
                                                handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }
    __weak typeof(self) weakSelf = self;
    [[UIApplication sharedApplication] openURL:url options:@{}
        completionHandler:^(BOOL success) {
        if (success) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            [UIPasteboard generalPasteboard].string = raw;
            UIAlertController *alert = [UIAlertController
                alertControllerWithTitle:@"链接打不开"
                                 message:@"系统没能打开源站链接，"
                                         @"已复制到剪贴板。"
                          preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"好"
                                                      style:UIAlertActionStyleDefault
                                                    handler:nil]];
            [weakSelf presentViewController:alert animated:YES
                                 completion:nil];
        });
    }];
}

@end

/// 链接下载：解析 IPA/APK/清单链接，确认后入队。
@interface LCNPSBLinkViewController : UIViewController
@property (nonatomic, strong) LCNPSBStore *store;
@property (nonatomic, copy) NSString *initialText;
@property (nonatomic, strong) UITextView *textView;
@property (nonatomic, strong) UILabel *resultLabel;
@property (nonatomic, strong) UIButton *downloadButton;
@property (nonatomic, strong) NSDictionary *parsed;
@property (nonatomic, assign) NSUInteger parseGeneration;
@end

@implementation LCNPSBLinkViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    [self lcnp_installEdgeSwipeBackWithTarget:nil action:NULL];
    self.title = @"链接下载";
    self.view.backgroundColor = [UIColor systemGroupedBackgroundColor];
    LCNPSBAddCloseButton(self);
    CGFloat width = self.view.bounds.size.width;
    UILabel *hint = LCNPSBLabel(
        @"粘贴 IPA / APK 直链，或 altstore://、sidestore://、itms-services:// 链接，"
        @"混在文字里也可以。",
        14.0, UIFontWeightRegular, [UIColor secondaryLabelColor]);
    hint.numberOfLines = 2;
    hint.frame = CGRectMake(20.0, 96.0, width - 40.0, 42.0);
    hint.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [self.view addSubview:hint];
    _textView = [[UITextView alloc]
        initWithFrame:CGRectMake(16.0, 144.0, width - 32.0, 110.0)];
    _textView.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    _textView.font = [UIFont systemFontOfSize:15.0];
    _textView.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
    _textView.layer.cornerRadius = 16.0;
    _textView.layer.cornerCurve = kCACornerCurveContinuous;
    _textView.text = _initialText;
    [self.view addSubview:_textView];
    UIButton *paste = [UIButton buttonWithType:UIButtonTypeCustom];
    LCNPSBStyleNeutralButton(paste, 16.0);
    paste.contentEdgeInsets = UIEdgeInsetsMake(0, 16, 0, 16);
    [paste setTitle:@"粘贴剪贴板" forState:UIControlStateNormal];
    [paste setTitleColor:[UIColor systemBlueColor] forState:UIControlStateNormal];
    paste.titleLabel.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightMedium];
    paste.frame = CGRectMake(16.0, 262.0, width - 32.0, 42.0);
    paste.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [paste addTarget:self action:@selector(pasteTapped)
    forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:paste];
    UIButton *parse = LCNPSBBlueCapsule(@"解析链接", nil);
    parse.frame = CGRectMake(16.0, 312.0, width - 32.0, 50.0);
    parse.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    parse.titleLabel.font = [UIFont systemFontOfSize:17.0 weight:UIFontWeightBold];
    [parse addTarget:self action:@selector(parseTapped)
    forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:parse];
    _resultLabel = LCNPSBLabel(@"", 14.0, UIFontWeightRegular,
                               [UIColor secondaryLabelColor]);
    _resultLabel.numberOfLines = 0;
    _resultLabel.frame = CGRectMake(20.0, 376.0, width - 40.0, 90.0);
    _resultLabel.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [self.view addSubview:_resultLabel];
    _downloadButton = LCNPSBBlueCapsule(@"开始下载", nil);
    _downloadButton.frame = CGRectMake(16.0, 476.0, width - 32.0, 50.0);
    _downloadButton.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    _downloadButton.titleLabel.font =
        [UIFont systemFontOfSize:17.0 weight:UIFontWeightBold];
    _downloadButton.hidden = YES;
    [_downloadButton addTarget:self action:@selector(downloadTapped)
              forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:_downloadButton];
    if (_initialText.length > 0) [self parseTapped];
}

- (void)pasteTapped {
    _textView.text = [UIPasteboard generalPasteboard].string ?: @"";
    [self parseTapped];
}

- (void)parseTapped {
    _downloadButton.hidden = YES;
    // 请求序号：清单在飞时改文本重解析，旧回调回来丢弃，
    // 不覆盖新文本的解析结果。
    NSUInteger generation = ++_parseGeneration;
    NSString *textSnapshot = _textView.text ?: @"";
    NSString *parseError = nil;
    _parsed = LCNPSBParseDownloadLink(textSnapshot, &parseError);
    if (_parsed[@"url"] == nil) {
        _resultLabel.text = parseError ?: @"没有解析到可用链接";
        _resultLabel.textColor = [UIColor systemRedColor];
        return;
    }
    if (LCNPSBBool(_parsed[@"isManifest"], NO)) {
        _resultLabel.text = @"正在解析安装清单…";
        _resultLabel.textColor = [UIColor secondaryLabelColor];
        NSURL *manifestURL = [NSURL URLWithString:_parsed[@"url"]];
        __weak typeof(self) weakSelf = self;
        [[[NSURLSession sharedSession] dataTaskWithURL:manifestURL
            completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            dispatch_async(dispatch_get_main_queue(), ^{
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (strongSelf == nil ||
                    strongSelf.parseGeneration != generation ||
                    ![strongSelf.textView.text isEqualToString:textSnapshot]) {
                    return;
                }
                NSURL *ipaURL = nil;
                NSString *name = nil;
                if (data.length > 0) {
                    id plist = [NSPropertyListSerialization
                        propertyListWithData:data options:0 format:NULL error:NULL];
                    NSArray *items = [plist isKindOfClass:[NSDictionary class]]
                        ? plist[@"items"] : nil;
                    NSDictionary *item = [items.firstObject isKindOfClass:
                        [NSDictionary class]] ? items.firstObject : nil;
                    for (NSDictionary *asset in item[@"assets"] ?: @[]) {
                        if ([asset[@"kind"] isEqualToString:@"software-package"]) {
                            ipaURL = [NSURL URLWithString:asset[@"url"]];
                        }
                    }
                    name = item[@"metadata"][@"title"];
                }
                if (ipaURL == nil) {
                    strongSelf.resultLabel.text = @"安装清单里没有找到 IPA 地址";
                    strongSelf.resultLabel.textColor = [UIColor systemRedColor];
                    return;
                }
                strongSelf.parsed = @{
                    @"url": ipaURL.absoluteString,
                    @"name": name ?: @"链接下载",
                    @"version": @"",
                    @"isAPK": @NO,
                };
                [strongSelf showParsed];
            });
        }] resume];
        return;
    }
    [self showParsed];
}

- (void)showParsed {
    NSURL *url = [NSURL URLWithString:_parsed[@"url"]];
    _resultLabel.text = [NSString stringWithFormat:@"%@%@\n%@",
        _parsed[@"name"] ?: @"链接下载",
        LCNPSBString(_parsed[@"version"]).length > 0
            ? [NSString stringWithFormat:@" %@", _parsed[@"version"]] : @"",
        url.absoluteString];
    _resultLabel.textColor = [UIColor secondaryLabelColor];
    _downloadButton.hidden = NO;
}

- (void)downloadTapped {
    if (_parsed[@"url"] == nil) return;
    [_store enqueueLinkURL:[NSURL URLWithString:_parsed[@"url"]]
                      name:_parsed[@"name"]
                   version:_parsed[@"version"]
                     isAPK:LCNPSBBool(_parsed[@"isAPK"], NO)];
    [self dismissViewControllerAnimated:YES completion:nil];
}

@end

/// 应用详情：来源选择、截图、简介、更新说明、版本历史、信息。
@interface LCNPSBAppDetailViewController : UIViewController
@property (nonatomic, strong) LCNPSBStore *store;
@property (nonatomic, strong) NSDictionary *entry;
@property (nonatomic, weak) LCNPSourcesViewController *presenter;
@property (nonatomic, strong) UIScrollView *scrollView;
@property (nonatomic, strong) NSString *selectedSourceID;
/// 当前状态胶囊：下载进度通知只更新它，不全量重建整页。
@property (nonatomic, weak) LCNPSBStatePill *statePill;
/// 上次全量重建时的条目+状态签名，签名没变不重建。
@property (nonatomic, copy) NSString *lastRebuildSignature;
@property (nonatomic, assign) NSTimeInterval lastRebuildAt;
@property (nonatomic, assign) BOOL rebuildScheduled;
@end

@implementation LCNPSBAppDetailViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    [self lcnp_installEdgeSwipeBackWithTarget:self
                                       action:@selector(backTapped)];
    self.view.backgroundColor = [UIColor systemGroupedBackgroundColor];
    _scrollView = [[UIScrollView alloc] initWithFrame:self.view.bounds];
    _scrollView.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                                   UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:_scrollView];
    UIButton *back = [UIButton buttonWithType:UIButtonTypeCustom];
    LCNPSBStyleNeutralButton(back, 19.0);
    back.tintColor = [UIColor labelColor];
    [back setImage:LCNPSBSymbol(@"chevron.left", 17.0, nil)
          forState:UIControlStateNormal];
    back.frame = CGRectMake(16.0, 54.0, 38.0, 38.0);
    [back addTarget:self action:@selector(backTapped)
   forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:back];
    [[NSNotificationCenter defaultCenter] addObserver:self
        selector:@selector(detailChanged)
            name:LCNPSBChangedNotification object:nil];
    [self rebuild];
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self.navigationController setNavigationBarHidden:YES animated:animated];
}

- (void)backTapped {
    [self.navigationController popViewControllerAnimated:YES];
}

- (NSDictionary *)currentEntry {
    if (_selectedSourceID.length > 0) {
        for (NSDictionary *member in [_store membersForEntry:_entry]) {
            if ([member[@"sourceID"] isEqualToString:_selectedSourceID]) return member;
        }
    }
    return [_store bestEntryForEntry:_entry];
}

/// 目录刷新后按 groupKey 从新目录取同一条目，避免详情停在旧快照
/// （旧版本/旧链接）。找不到（源被删/条目消失）保留旧条目展示。
- (void)refreshEntryFromCatalog {
    NSString *groupKey = _entry[@"groupKey"];
    if (groupKey.length == 0) return;
    for (NSDictionary *candidate in [_store catalogEntries]) {
        if ([candidate[@"groupKey"] isEqualToString:groupKey]) {
            if (candidate != _entry) {
                // 保留打开详情时的 preferredMemberID（源筛选口径）。
                if (_entry[@"preferredMemberID"] != nil &&
                    candidate[@"preferredMemberID"] == nil) {
                    NSMutableDictionary *copy = [candidate mutableCopy];
                    copy[@"preferredMemberID"] = _entry[@"preferredMemberID"];
                    _entry = copy;
                } else {
                    _entry = candidate;
                }
            }
            return;
        }
    }
}

/// 条目内容签名：成员身份/版本/锁定/来源变了才需要全量重建；
/// 下载进度百分比不在签名里，进度只更新状态胶囊。
- (NSString *)entrySignature {
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    for (NSDictionary *member in [_store membersForEntry:_entry]) {
        NSDictionary *app = member[@"app"];
        NSDictionary *latest = [_store latestVersionForApp:app];
        [parts addObject:[NSString stringWithFormat:@"%@|%@|%@|%d|%@",
            member[@"id"] ?: @"", latest[@"version"] ?: @"",
            latest[@"downloadURL"] ?: @"",
            LCNPSBBool(latest[@"locked"], NO) ? 1 : 0,
            member[@"sourceName"] ?: @""]];
    }
    NSDictionary *state = [_store installStateForEntry:[self currentEntry]];
    // 状态类别/失败文案变化要重建横幅；进度数字变化不算。
    [parts addObject:[NSString stringWithFormat:@"state:%@|%@",
        state[@"kind"] ?: state[@"state"] ?: @"", state[@"message"] ?: @""]];
    [parts addObject:_selectedSourceID ?: @""];
    LCNPAppModel *bound = [_store boundInstalledForEntry:_entry];
    [parts addObject:[NSString stringWithFormat:@"bound:%@|%@",
        bound.bundleId ?: @"", bound.folderName ?: @""]];
    return [parts componentsJoinedByString:@"\n"];
}

/// 变化通知入口：先换新目录条目；签名没变只更新状态胶囊
/// （下载中通知很密，全量重建会卡滚动、反复重载截图）；
/// 签名变了节流全量重建并保留滚动位置。
- (void)detailChanged {
    [self refreshEntryFromCatalog];
    NSString *signature = [self entrySignature];
    if ([signature isEqualToString:_lastRebuildSignature]) {
        NSDictionary *state = [_store installStateForEntry:[self currentEntry]];
        [_statePill configureWithState:state compact:NO];
        return;
    }
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    NSTimeInterval wait = 0.5 - (now - _lastRebuildAt);
    if (wait <= 0) {
        [self rebuild];
        return;
    }
    if (_rebuildScheduled) return;
    _rebuildScheduled = YES;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(wait * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        weakSelf.rebuildScheduled = NO;
        [weakSelf refreshEntryFromCatalog];
        if (![[weakSelf entrySignature]
                isEqualToString:weakSelf.lastRebuildSignature]) {
            [weakSelf rebuild];
        }
    });
}

- (UILabel *)sectionTitle:(NSString *)text y:(CGFloat)y width:(CGFloat)width {
    UILabel *label = LCNPSBLabel(text, 19.0, UIFontWeightBold, [UIColor labelColor]);
    label.frame = CGRectMake(20.0, y, width - 40.0, 26.0);
    [_scrollView addSubview:label];
    return label;
}

- (CGFloat)bodyText:(NSString *)text y:(CGFloat)y width:(CGFloat)width {
    UILabel *label = LCNPSBLabel(text, 15.0, UIFontWeightRegular,
                                 [UIColor labelColor]);
    label.numberOfLines = 0;
    CGSize size = [text boundingRectWithSize:CGSizeMake(width - 40.0, CGFLOAT_MAX)
        options:NSStringDrawingUsesLineFragmentOrigin
        attributes:@{NSFontAttributeName: label.font} context:nil].size;
    label.frame = CGRectMake(20.0, y, width - 40.0, ceil(size.height) + 4.0);
    [_scrollView addSubview:label];
    return y + ceil(size.height) + 18.0;
}

- (void)rebuild {
    // 全量重建保留滚动位置，不把用户拽回顶部。
    CGPoint savedOffset = _scrollView.contentOffset;
    for (UIView *subview in [_scrollView.subviews copy]) {
        [subview removeFromSuperview];
    }
    _lastRebuildAt = [[NSDate date] timeIntervalSince1970];
    _lastRebuildSignature = [self entrySignature];
    CGFloat width = self.view.bounds.size.width;
    NSDictionary *current = [self currentEntry];
    NSDictionary *app = current[@"app"];
    NSDictionary *latest = [_store downloadableVersionForApp:app] ?:
        [_store latestVersionForApp:app];
    NSDictionary *state = [_store installStateForEntry:current];
    LCNPAppModel *installed = [_store displayInstalledAppForEntry:current];
    UIColor *tint = LCNPSBColorFromHex(app[@"tintColor"] ?: current[@"sourceTint"]);
    CGFloat y = 104.0;
    LCNPSBIconView *icon = [[LCNPSBIconView alloc]
        initWithFrame:CGRectMake(20.0, y, 84.0, 84.0)];
    [icon configureWithURLString:app[@"iconURL"] name:app[@"name"]
                            tint:tint localPath:nil];
    [_scrollView addSubview:icon];
    UILabel *name = LCNPSBLabel(app[@"name"], 24.0, UIFontWeightBold,
                                [UIColor labelColor]);
    name.numberOfLines = 2;
    name.frame = CGRectMake(120.0, y, width - 140.0, 58.0);
    [_scrollView addSubview:name];
    UILabel *developer = LCNPSBLabel(app[@"developerName"] ?: @"", 14.0,
                                     UIFontWeightRegular,
                                     [UIColor secondaryLabelColor]);
    developer.frame = CGRectMake(120.0, y + 58.0, width - 140.0, 20.0);
    [_scrollView addSubview:developer];
    y += 96.0;
    UILabel *version = LCNPSBLabel([NSString stringWithFormat:@"%@ · %@",
        latest[@"version"] ?: @"?", LCNPSBBytes([latest[@"size"] longLongValue])],
        14.0, UIFontWeightRegular, [UIColor secondaryLabelColor]);
    version.frame = CGRectMake(20.0, y, width - 160.0, 20.0);
    [_scrollView addSubview:version];
    LCNPSBStatePill *pill = [[LCNPSBStatePill alloc]
        initWithFrame:CGRectMake(width - 124.0, y - 6.0, 104.0, 32.0)];
    _statePill = pill;
    [pill configureWithState:state compact:NO];
    __weak typeof(self) weakSelf = self;
    pill.onTap = ^{
        [weakSelf.presenter handlePillTapForEntry:[weakSelf currentEntry]];
    };
    pill.onLongPress = ^{
        NSDictionary *currentState =
            [weakSelf.store installStateForEntry:[weakSelf currentEntry]];
        if (currentState[@"job"] != nil) {
            [[LCNPSBDownloadEngine sharedEngine] cancelJob:currentState[@"job"] deleteFiles:YES];
            [[LCNPSBStore sharedStore] noteJobDeleted:currentState[@"job"][@"id"]];
        }
    };
    [_scrollView addSubview:pill];
    y += 38.0;
    NSString *failure = state[@"message"];
    if (failure.length > 0) {
        UIView *banner = [[UIView alloc]
            initWithFrame:CGRectMake(16.0, y, width - 32.0, 48.0)];
        LCNPSBApplyFlatStyle(banner, 16.0,
            [[UIColor systemRedColor] colorWithAlphaComponent:0.14]);
        UILabel *label = LCNPSBLabel(failure, 14.0, UIFontWeightMedium,
                                     [UIColor systemRedColor]);
        label.numberOfLines = 2;
        label.frame = CGRectMake(14.0, 4.0, width - 60.0, 40.0);
        [banner addSubview:label];
        [_scrollView addSubview:banner];
        y += 60.0;
    }
    if ([state[@"kind"] isEqualToString:@"locked"]) {
        UIView *banner = [[UIView alloc]
            initWithFrame:CGRectMake(16.0, y, width - 32.0, 48.0)];
        LCNPSBApplyFlatStyle(banner, 16.0,
            [[UIColor systemOrangeColor] colorWithAlphaComponent:0.16]);
        UILabel *label = LCNPSBLabel(@"这个应用需要解锁后才能下载", 14.0,
                                     UIFontWeightMedium, [UIColor systemOrangeColor]);
        label.frame = CGRectMake(14.0, 4.0, width - 140.0, 40.0);
        [banner addSubview:label];
        UIButton *unlock = LCNPSBBlueCapsule(@"去解锁", nil);
        unlock.frame = CGRectMake(width - 32.0 - 92.0, 7.0, 80.0, 34.0);
        [unlock addAction:[UIAction actionWithHandler:
            ^(__kindof UIAction *action) {
                [weakSelf.presenter handlePillTapForEntry:[weakSelf currentEntry]];
            }] forControlEvents:UIControlEventTouchUpInside];
        [banner addSubview:unlock];
        [_scrollView addSubview:banner];
        y += 60.0;
    }
    NSArray *members = [_store membersForEntry:_entry];
    if (members.count > 1) {
        [self sectionTitle:[NSString stringWithFormat:@"来源（%lu）",
            (unsigned long)members.count] y:y width:width];
        y += 34.0;
        for (NSDictionary *member in members) {
            BOOL selected = [member[@"sourceID"] isEqualToString:current[@"sourceID"]];
            NSDictionary *memberApp = member[@"app"];
            NSDictionary *memberLatest =
                [_store downloadableVersionForApp:memberApp] ?:
                [_store latestVersionForApp:memberApp];
            BOOL locked = LCNPSBBool(memberLatest[@"locked"], NO);
            UIButton *row = [UIButton buttonWithType:UIButtonTypeCustom];
            LCNPSBStyleNeutralButton(row, 16.0);
            row.frame = CGRectMake(16.0, y, width - 32.0, 52.0);
            UIImageView *radio = [[UIImageView alloc] initWithImage:
                LCNPSBSymbol(selected ? @"largecircle.fill.circle" : @"circle",
                             20.0, selected ? [UIColor systemBlueColor]
                                            : [UIColor secondaryLabelColor])];
            radio.frame = CGRectMake(14.0, 15.0, 22.0, 22.0);
            [row addSubview:radio];
            UILabel *label = LCNPSBLabel([NSString stringWithFormat:@"%@ · %@%@",
                member[@"sourceName"], memberLatest[@"version"] ?: @"?",
                locked ? @" · 需解锁" : @""],
                15.0, UIFontWeightMedium, [UIColor labelColor]);
            label.frame = CGRectMake(46.0, 0, width - 110.0, 52.0);
            label.adjustsFontSizeToFitWidth = YES;
            label.minimumScaleFactor = 0.75;
            [row addSubview:label];
            objc_setAssociatedObject(row, @"sourceID", member[@"sourceID"],
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            [row addTarget:self action:@selector(sourceRowTapped:)
          forControlEvents:UIControlEventTouchUpInside];
            [_scrollView addSubview:row];
            y += 60.0;
        }
        y += 8.0;
    }
    NSArray<NSString *> *screenshots = app[@"screenshotURLs"] ?: @[];
    if (screenshots.count > 0) {
        UIScrollView *shots = [[UIScrollView alloc]
            initWithFrame:CGRectMake(0, y, width, 312.0)];
        shots.showsHorizontalScrollIndicator = NO;
        CGFloat x = 16.0;
        for (NSString *shot in screenshots) {
            LCNPSBIconView *shotView = [[LCNPSBIconView alloc]
                initWithFrame:CGRectMake(x, 0, 150.0, 300.0)];
            shotView.layer.cornerRadius = 18.0;
            [shotView configureWithURLString:shot name:app[@"name"]
                                        tint:tint localPath:nil];
            [shots addSubview:shotView];
            x += 162.0;
        }
        shots.contentSize = CGSizeMake(x + 4.0, 300.0);
        [_scrollView addSubview:shots];
        y += 328.0;
    }
    NSString *description = LCNPSBString(app[@"localizedDescription"]) ?:
                            LCNPSBString(app[@"subtitle"]);
    if (description.length > 0) {
        [self sectionTitle:@"简介" y:y width:width];
        y = [self bodyText:description y:y + 34.0 width:width];
    }
    NSString *notes = LCNPSBString(latest[@"localizedDescription"]);
    if (notes.length > 0) {
        [self sectionTitle:@"更新说明" y:y width:width];
        y = [self bodyText:notes y:y + 34.0 width:width];
    }
    NSArray *versions = app[@"versions"] ?: @[];
    if (versions.count > 0) {
        [self sectionTitle:@"版本历史" y:y width:width];
        y += 34.0;
        for (NSDictionary *versionInfo in versions) {
            UIView *row = [[UIView alloc]
                initWithFrame:CGRectMake(16.0, y, width - 32.0, 56.0)];
            LCNPSBApplyFlatStyle(row, 16.0,
                [UIColor secondarySystemGroupedBackgroundColor]);
            UILabel *label = LCNPSBLabel([NSString stringWithFormat:@"%@ · %@%@",
                versionInfo[@"version"] ?: @"?",
                LCNPSBBytes([versionInfo[@"size"] longLongValue]),
                LCNPSBString(versionInfo[@"date"]).length > 0
                    ? [NSString stringWithFormat:@" · %@",
                        LCNPSBRelativeDate(LCNPSBParseDate(versionInfo[@"date"]), NO, YES)]
                    : @""],
                15.0, UIFontWeightMedium, [UIColor labelColor]);
            label.frame = CGRectMake(14.0, 0, width - 150.0, 56.0);
            [row addSubview:label];
            BOOL locked = LCNPSBBool(versionInfo[@"locked"], NO);
            UIButton *download = LCNPSBBlueCapsule(locked ? @"需解锁" : @"下载", nil);
            if (locked) LCNPSBApplyFlatStyle(download, 18.0, [UIColor systemOrangeColor]);
            download.frame = CGRectMake(width - 32.0 - 88.0, 11.0, 76.0, 34.0);
            objc_setAssociatedObject(download, @"version", versionInfo,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            [download addTarget:self action:@selector(versionDownloadTapped:)
               forControlEvents:UIControlEventTouchUpInside];
            [row addSubview:download];
            [_scrollView addSubview:row];
            y += 64.0;
        }
        y += 8.0;
    }
    [self sectionTitle:@"信息" y:y width:width];
    y += 34.0;
    NSMutableArray<NSArray<NSString *> *> *infoRows = [NSMutableArray array];
    [infoRows addObject:@[@"来源", current[@"sourceName"] ?: @""]];
    if (!LCNPSBBool(app[@"isStoreApp"], NO)) {
        [infoRows addObject:@[@"包名", app[@"bundleIdentifier"] ?: @""]];
    }
    if (LCNPSBString(app[@"category"]).length > 0) {
        [infoRows addObject:@[@"类别", app[@"category"]]];
    }
    if (LCNPSBString(latest[@"minOSVersion"]).length > 0) {
        [infoRows addObject:@[@"最低系统", [NSString stringWithFormat:@"iOS %@",
            latest[@"minOSVersion"]]]];
    }
    if (installed != nil) {
        [infoRows addObject:@[@"已安装", installed.versionString ?: @""]];
    }
    LCNPAppModel *bound = [_store boundInstalledForEntry:_entry];
    if (bound != nil) {
        NSDictionary *candidate = [_store updateCandidateForEntry:_entry];
        NSString *boundText = [NSString stringWithFormat:@"%@ %@",
            bound.displayName ?: @"", bound.versionString ?: @""];
        if ([candidate[@"suspiciousJump"] boolValue]) {
            boundText = [boundText stringByAppendingString:
                @"（版本跳变大，请确认绑对）"];
        }
        [infoRows addObject:@[@"已绑定", boundText]];
    } else if ([_store isManuallyBoundEntry:_entry]) {
        [infoRows addObject:@[@"已绑定", @"绑定的应用已不在，暂按自动匹配"]];
    }
    for (NSArray<NSString *> *infoRow in infoRows) {
        UILabel *key = LCNPSBLabel(infoRow[0], 14.0, UIFontWeightRegular,
                                   [UIColor secondaryLabelColor]);
        key.frame = CGRectMake(20.0, y, 90.0, 22.0);
        [_scrollView addSubview:key];
        UILabel *value = LCNPSBLabel(infoRow[1], 14.0, UIFontWeightMedium,
                                     [UIColor labelColor]);
        value.frame = CGRectMake(116.0, y, width - 136.0, 22.0);
        [_scrollView addSubview:value];
        y += 28.0;
    }
    _scrollView.contentSize = CGSizeMake(width, y + 60.0);
    CGFloat maxOffsetY = MAX(0.0, _scrollView.contentSize.height -
                             _scrollView.bounds.size.height);
    _scrollView.contentOffset = CGPointMake(
        savedOffset.x, MIN(MAX(savedOffset.y, 0.0), maxOffsetY));
}

- (void)sourceRowTapped:(UIButton *)sender {
    _selectedSourceID = objc_getAssociatedObject(sender, @"sourceID");
    [self rebuild];
}

- (void)versionDownloadTapped:(UIButton *)sender {
    NSDictionary *version = objc_getAssociatedObject(sender, @"version");
    if (LCNPSBBool(version[@"locked"], NO)) {
        [_presenter handlePillTapForEntry:[self currentEntry]];
        return;
    }
    NSDictionary *queued =
        [_store enqueueEntry:[self currentEntry] version:version];
    [_presenter showToast:queued == nil
        ? (_store.globalError.length > 0 ? _store.globalError
           : @"这个应用没有可下载的安装包")
        : @"开始下载"];
}

@end

/// 源详情：描述、过滤行、解锁/错误横幅、应用列表（横幅/网格）。
@interface LCNPSBSourceDetailViewController : UIViewController
    <UITableViewDataSource, UITableViewDelegate>
@property (nonatomic, strong) LCNPSBStore *store;
@property (nonatomic, strong) NSDictionary *record;
@property (nonatomic, weak) LCNPSourcesViewController *presenter;
@property (nonatomic, strong) UITableView *table;
@property (nonatomic, strong) NSArray *rows;
@property (nonatomic, assign) NSInteger revealLimit;
@property (nonatomic, strong) UIButton *sortButton;
@end

@implementation LCNPSBSourceDetailViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    [self lcnp_installEdgeSwipeBackWithTarget:self
                                       action:@selector(backTapped)];
    self.view.backgroundColor = [UIColor systemGroupedBackgroundColor];
    _revealLimit = 120;
    CGFloat width = self.view.bounds.size.width;
    UIButton *back = [UIButton buttonWithType:UIButtonTypeCustom];
    LCNPSBStyleNeutralButton(back, 19.0);
    back.tintColor = [UIColor labelColor];
    [back setImage:LCNPSBSymbol(@"chevron.left", 17.0, nil)
          forState:UIControlStateNormal];
    back.frame = CGRectMake(16.0, 54.0, 38.0, 38.0);
    [back addTarget:self action:@selector(backTapped)
   forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:back];
    UIButton *sort = [UIButton buttonWithType:UIButtonTypeCustom];
    LCNPSBStyleNeutralButton(sort, 19.0);
    sort.contentEdgeInsets = UIEdgeInsetsMake(0, 10, 0, 10);
    [sort setTitle:[_store sortTitle] forState:UIControlStateNormal];
    _sortButton = sort;
    [sort setTitleColor:[UIColor labelColor] forState:UIControlStateNormal];
    sort.titleLabel.font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightSemibold];
    sort.frame = CGRectMake(width - 16.0 - 38.0 - 8.0 - 96.0, 54.0, 96.0, 38.0);
    sort.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
    sort.showsMenuAsPrimaryAction = YES;
    sort.menu = [_store sortMenu];
    [self.view addSubview:sort];
    UIButton *layout = [UIButton buttonWithType:UIButtonTypeCustom];
    LCNPSBStyleNeutralButton(layout, 19.0);
    [layout setImage:LCNPSBSymbol([_store layoutModeForPage:4] == 1
        ? @"rectangle.grid.1x2" : @"square.grid.2x2", 16.0, [UIColor labelColor])
            forState:UIControlStateNormal];
    layout.frame = CGRectMake(width - 54.0, 54.0, 38.0, 38.0);
    layout.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
    [layout addTarget:self action:@selector(layoutTapped:)
     forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:layout];
    UILabel *title = LCNPSBLabel([_store sourceNameForRecord:_record], 32.0,
                                 UIFontWeightBold, [UIColor labelColor]);
    title.frame = CGRectMake(20.0, 100.0, width - 40.0, 42.0);
    title.adjustsFontSizeToFitWidth = YES;
    title.minimumScaleFactor = 0.60;
    title.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [self.view addSubview:title];
    _table = [[UITableView alloc]
        initWithFrame:CGRectMake(0, 148.0, width, self.view.bounds.size.height - 148.0)
                style:UITableViewStylePlain];
    _table.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                              UIViewAutoresizingFlexibleHeight;
    _table.backgroundColor = [UIColor clearColor];
    _table.separatorStyle = UITableViewCellSeparatorStyleNone;
    _table.dataSource = self;
    _table.delegate = self;
    _table.contentInset = UIEdgeInsetsMake(0, 0, 40.0, 0);
    UIRefreshControl *refresh = [[UIRefreshControl alloc] init];
    [refresh addTarget:self action:@selector(pullRefresh:)
      forControlEvents:UIControlEventValueChanged];
    _table.refreshControl = refresh;
    [self.view addSubview:_table];
    [[NSNotificationCenter defaultCenter] addObserver:self
        selector:@selector(rebuild)
            name:LCNPSBChangedNotification object:nil];
    [self rebuild];
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self.navigationController setNavigationBarHidden:YES animated:animated];
    [self rebuild];
}

- (void)backTapped {
    [self.navigationController popViewControllerAnimated:YES];
}

- (void)layoutTapped:(UIButton *)sender {
    NSInteger next = [_store layoutModeForPage:4] == 1 ? 0 : 1;
    [_store setLayoutMode:next forPage:4];
    [sender setImage:LCNPSBSymbol(next == 1
        ? @"rectangle.grid.1x2" : @"square.grid.2x2", 16.0, [UIColor labelColor])
            forState:UIControlStateNormal];
}

- (void)pullRefresh:(UIRefreshControl *)refresh {
    [_store refreshRecord:_record force:YES completion:^{
        [refresh endRefreshing];
    }];
}

- (void)rebuild {
    [_sortButton setTitle:[_store sortTitle]
                 forState:UIControlStateNormal];
    _sortButton.menu = [_store sortMenu];
    NSMutableArray *rows = [NSMutableArray array];
    NSDictionary *payload = _store.payloads[_record[@"id"]];
    if ([_store.refreshing containsObject:_record[@"id"]]) {
        NSNumber *progress = _store.refreshProgress[_record[@"id"]];
        [rows addObject:@{@"kind": @"banner",
            @"text": progress.doubleValue > 0
                ? [NSString stringWithFormat:@"正在刷新 %ld%%",
                    (long)llround(progress.doubleValue * 100)]
                : @"正在刷新…"}];
    }
    NSString *cooldownText =
        [_store blacklistCooldownTextForRecord:_record];
    if (cooldownText.length > 0) {
        [rows addObject:@{@"kind": @"cooldown", @"text": cooldownText}];
    } else if (LCNPSBString(_record[@"lastError"]).length > 0) {
        [rows addObject:@{@"kind": @"error",
                          @"text": _record[@"lastError"]}];
    }
    if ([_store isStoreRecord:_record]) {
        NSInteger locked = [_store lockedCountForRecord:_record];
        NSInteger downloadable = [_store downloadableCountForRecord:_record];
        if (locked > 0 || downloadable == 0) {
            [rows addObject:@{@"kind": @"unlock",
                @"text": [_store unlockStateForRecord:_record]}];
        }
    }
    NSString *description = LCNPSBString(payload[@"description"]) ?:
                            LCNPSBString(payload[@"subtitle"]);
    if (description.length > 0) {
        [rows addObject:@{@"kind": @"description", @"text": description}];
    }
    NSInteger filtered = [_store filteredCountForRecord:_record];
    if (filtered > 0) {
        [rows addObject:@{@"kind": @"filtered", @"count": @(filtered)}];
    }
    NSArray *entries = [_store entriesForRecord:_record];
    if (entries.count == 0) {
        [rows addObject:@{@"kind": @"empty"}];
    } else {
        NSArray *limited = entries.count > (NSUInteger)_revealLimit
            ? [entries subarrayWithRange:NSMakeRange(0, _revealLimit)] : entries;
        if ([_store layoutModeForPage:4] == 1) {
            for (NSUInteger i = 0; i < limited.count; i += 2) {
                NSUInteger length = MIN((NSUInteger)2, limited.count - i);
                [rows addObject:@{@"kind": @"app",
                    @"entries": [limited subarrayWithRange:NSMakeRange(i, length)]}];
            }
        } else {
            for (NSDictionary *entry in limited) {
                [rows addObject:@{@"kind": @"app", @"entries": @[entry]}];
            }
        }
        if (entries.count > (NSUInteger)_revealLimit) {
            [rows addObject:@{@"kind": @"more",
                @"text": [NSString stringWithFormat:@"显示更多（还剩 %lu 个）",
                    (unsigned long)(entries.count - _revealLimit)]}];
        }
    }
    _rows = rows;
    [_table reloadData];
}

- (NSInteger)tableView:(UITableView *)tableView
 numberOfRowsInSection:(NSInteger)section {
    return _rows.count;
}

- (CGFloat)tableView:(UITableView *)tableView
heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    NSString *kind = _rows[indexPath.row][@"kind"];
    if ([kind isEqualToString:@"app"]) {
        return [_store layoutModeForPage:4] == 1 ? 104.0 : 88.0;
    }
    if ([kind isEqualToString:@"description"]) return 54.0;
    if ([kind isEqualToString:@"empty"]) return 200.0;
    return 56.0;
}

- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *identifier = @"LCNPSBDetailCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:identifier];
    if (cell == nil) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault
                                      reuseIdentifier:identifier];
        cell.backgroundColor = [UIColor clearColor];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    }
    for (UIView *subview in [cell.contentView.subviews copy]) {
        [subview removeFromSuperview];
    }
    NSDictionary *row = _rows[indexPath.row];
    CGFloat width = tableView.bounds.size.width;
    CGFloat height = [self tableView:tableView heightForRowAtIndexPath:indexPath];
    NSString *kind = row[@"kind"];
    if ([kind isEqualToString:@"app"]) {
        NSArray *entries = row[@"entries"];
        BOOL grid = entries.count > 1 || [_store layoutModeForPage:4] == 1;
        CGFloat cardWidth = grid ? (width - 32.0 - 10.0) / 2.0 : width - 32.0;
        for (NSUInteger i = 0; i < entries.count; i++) {
            LCNPSBCardView *card = [_presenter appCard:entries[i]
                                                 width:cardWidth
                                                height:height - 8.0
                                               compact:grid update:NO];
            card.frame = CGRectMake(16.0 + i * (cardWidth + 10.0), 4.0,
                                    cardWidth, height - 8.0);
            [cell.contentView addSubview:card];
        }
        return cell;
    }
    UIView *banner = [[UIView alloc]
        initWithFrame:CGRectMake(16.0, 4.0, width - 32.0, height - 8.0)];
    LCNPSBApplyFlatStyle(banner, 16.0,
        [UIColor secondarySystemGroupedBackgroundColor]);
    [cell.contentView addSubview:banner];
    if ([kind isEqualToString:@"empty"]) {
        UILabel *label = LCNPSBLabel(@"这个源里暂时没有应用", 16.0,
                                     UIFontWeightSemibold, [UIColor labelColor]);
        label.textAlignment = NSTextAlignmentCenter;
        label.frame = CGRectMake(16.0, 70.0, width - 64.0, 26.0);
        [banner addSubview:label];
        return cell;
    }
    UILabel *label = LCNPSBLabel(row[@"text"] ?: @"", 14.0, UIFontWeightMedium,
                                 [UIColor labelColor]);
    label.numberOfLines = 2;
    label.frame = CGRectMake(14.0, 4.0, width - 160.0, height - 16.0);
    [banner addSubview:label];
    __weak typeof(self) weakSelf = self;
    if ([kind isEqualToString:@"cooldown"]) {
        label.textColor = [UIColor systemRedColor];
        UIButton *clear = [UIButton buttonWithType:UIButtonTypeCustom];
        LCNPSBStyleNeutralButton(clear, 16.0);
        clear.titleLabel.font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightSemibold];
        clear.contentEdgeInsets = UIEdgeInsetsMake(0, 8, 0, 8);
        [clear setTitle:@"解除冷却" forState:UIControlStateNormal];
        [clear setTitleColor:[UIColor systemBlueColor]
                    forState:UIControlStateNormal];
        clear.frame = CGRectMake(width - 32.0 - 92.0, 8.0, 80.0, 32.0);
        [clear addAction:[UIAction actionWithHandler:
            ^(__kindof UIAction *action) {
                [weakSelf.store clearBlacklistCooldownForRecord:
                    weakSelf.record];
                [weakSelf rebuild];
            }] forControlEvents:UIControlEventTouchUpInside];
        [banner addSubview:clear];
    } else if ([kind isEqualToString:@"error"]) {
        UIButton *detail = [UIButton buttonWithType:UIButtonTypeCustom];
        LCNPSBStyleNeutralButton(detail, 16.0);
        detail.titleLabel.font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightSemibold];
        detail.contentEdgeInsets = UIEdgeInsetsMake(0, 6, 0, 6);
        [detail setTitle:@"详情" forState:UIControlStateNormal];
        [detail setTitleColor:[UIColor systemBlueColor] forState:UIControlStateNormal];
        detail.frame = CGRectMake(width - 32.0 - 104.0, 8.0, 48.0, 32.0);
        [detail addAction:[UIAction actionWithHandler:
            ^(__kindof UIAction *action) {
                [weakSelf.presenter presentSourceError:weakSelf.record];
            }] forControlEvents:UIControlEventTouchUpInside];
        [banner addSubview:detail];
        UIButton *retry = [UIButton buttonWithType:UIButtonTypeCustom];
        LCNPSBStyleNeutralButton(retry, 16.0);
        retry.titleLabel.font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightSemibold];
        retry.contentEdgeInsets = UIEdgeInsetsMake(0, 6, 0, 6);
        [retry setTitle:@"重试" forState:UIControlStateNormal];
        [retry setTitleColor:[UIColor systemBlueColor] forState:UIControlStateNormal];
        retry.frame = CGRectMake(width - 32.0 - 56.0, 8.0, 48.0, 32.0);
        [retry addAction:[UIAction actionWithHandler:
            ^(__kindof UIAction *action) {
                [weakSelf.store refreshRecord:weakSelf.record
                                        force:YES completion:nil];
            }] forControlEvents:UIControlEventTouchUpInside];
        [banner addSubview:retry];
    } else if ([kind isEqualToString:@"unlock"]) {
        label.textColor = [UIColor systemOrangeColor];
        UIButton *unlock = LCNPSBBlueCapsule(@"去解锁", nil);
        unlock.frame = CGRectMake(width - 32.0 - 92.0, 7.0, 80.0, 34.0);
        [unlock addAction:[UIAction actionWithHandler:
            ^(__kindof UIAction *action) {
                [weakSelf.presenter presentUnlockForRecord:weakSelf.record];
            }] forControlEvents:UIControlEventTouchUpInside];
        [banner addSubview:unlock];
    } else if ([kind isEqualToString:@"filtered"]) {
        label.text = [NSString stringWithFormat:@"已过滤 %@ 个垃圾条目",
            row[@"count"]];
        UILabel *toggleLabel = LCNPSBLabel(@"显示已过滤", 13.0, UIFontWeightRegular,
                                           [UIColor secondaryLabelColor]);
        toggleLabel.frame = CGRectMake(width - 32.0 - 150.0, 12.0, 76.0, 24.0);
        [banner addSubview:toggleLabel];
        UISwitch *toggle = [[UISwitch alloc] initWithFrame:CGRectZero];
        toggle.on = [_store showFilteredEntries];
        toggle.transform = CGAffineTransformMakeScale(0.78, 0.78);
        toggle.frame = CGRectMake(width - 32.0 - 62.0, 8.0, 51.0, 31.0);
        [toggle addAction:[UIAction actionWithHandler:
            ^(__kindof UIAction *action) {
                [weakSelf.store setShowFilteredEntries:toggle.on];
            }] forControlEvents:UIControlEventValueChanged];
        [banner addSubview:toggle];
    } else if ([kind isEqualToString:@"description"]) {
        label.frame = CGRectMake(14.0, 4.0, width - 60.0, height - 16.0);
    }
    return cell;
}

- (void)tableView:(UITableView *)tableView
didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    NSDictionary *row = _rows[indexPath.row];
    if ([row[@"kind"] isEqualToString:@"more"]) {
        _revealLimit += 240;
        [self rebuild];
    } else if ([row[@"kind"] isEqualToString:@"description"]) {
        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:[_store sourceNameForRecord:_record]
                             message:row[@"text"]
                      preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"好"
            style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
    }
}

@end

@implementation LCNPSourcesViewController (Sheets)

- (void)presentAddSource {
    LCNPSBAddSourceViewController *add = [[LCNPSBAddSourceViewController alloc] init];
    add.store = self.store;
    [self presentViewController:LCNPSBSheet(add) animated:YES completion:nil];
}

- (void)presentSourceError:(NSDictionary *)record {
    NSString *detail = LCNPSBString(record[@"lastErrorDetail"]) ?:
                       LCNPSBString(record[@"lastError"]) ?: @"刷新失败";
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"刷新错误" message:detail
                  preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"复制错误"
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            [UIPasteboard generalPasteboard].string = detail;
            [weakSelf showCopyToast:@"已复制"];
        }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"重试"
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            [weakSelf.store refreshRecord:record force:YES completion:nil];
        }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"好"
        style:UIAlertActionStyleCancel handler:nil]];
    UIViewController *presenter = self.navigationController.topViewController ?: self;
    [presenter presentViewController:alert animated:YES completion:nil];
}

- (void)openSourceDetail:(NSDictionary *)record {
    LCNPSBSourceDetailViewController *detail =
        [[LCNPSBSourceDetailViewController alloc] init];
    detail.store = self.store;
    detail.record = record;
    detail.presenter = self;
    [self.navigationController pushViewController:detail animated:YES];
}

- (void)openAppDetail:(NSDictionary *)entry {
    LCNPSBAppDetailViewController *detail =
        [[LCNPSBAppDetailViewController alloc] init];
    detail.store = self.store;
    detail.entry = entry;
    detail.presenter = self;
    [self.navigationController pushViewController:detail animated:YES];
}

- (void)presentUnlockForRecord:(NSDictionary *)record {
    LCNPSBUnlockViewController *unlock =
        [[LCNPSBUnlockViewController alloc] init];
    unlock.store = self.store;
    unlock.record = record;
    UIViewController *presenter = self.navigationController.topViewController ?: self;
    [presenter presentViewController:LCNPSBSheet(unlock) animated:YES completion:nil];
}

- (void)presentLinkDownload {
    [self presentLinkDownloadWithText:@""];
}

- (void)presentLinkDownloadWithText:(NSString *)text {
    LCNPSBLinkViewController *link = [[LCNPSBLinkViewController alloc] init];
    link.store = self.store;
    link.initialText = text;
    [self presentViewController:LCNPSBSheet(link) animated:YES completion:nil];
}

- (void)presentBindingPickerForEntry:(NSDictionary *)entry {
    LCNPSBBindingPickerViewController *picker =
        [[LCNPSBBindingPickerViewController alloc] initWithStyle:
            UITableViewStyleInsetGrouped];
    picker.store = self.store;
    picker.entry = entry;
    __weak typeof(self) weakSelf = self;
    picker.onPicked = ^(LCNPAppModel *installed) {
        [weakSelf showToast:[NSString stringWithFormat:
            @"已绑定 %@，更新判定认准它",
            installed.displayName ?: @"已装应用"]];
    };
    UIViewController *presenter =
        self.navigationController.topViewController ?: self;
    [presenter presentViewController:LCNPSBSheet(picker)
                            animated:YES completion:nil];
}

@end

