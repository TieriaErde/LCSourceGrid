//
//  LCSourceGrid.m
//  LCSourceGrid - LiveContainer Sources UI Enhancer (iOS 15+, arm64)
//
//  Features:
//  - Removes LiveContainer's "too many apps in repo" truncation limit via UIKit UICollectionView
//  - Mode A (Flat): Top source pills ("All" + each repo) -> full IPA grid/cards
//  - Mode B (Two-Level): Styled Source cards/grid -> tap into repo -> full IPA grid/cards
//  - Switchable IPA layout: 3-col Grid / 4-col Grid / App Store-style List Cards
//  - Search, Sort (Default / Latest / A-Z), App Detail + Version Picker Sheet
//  - Native LiveContainer installation via livecontainer://install?url=...
//  - Floating toggle button on Sources tab (coexists cleanly with LCGridLayout on Apps tab)
//  - [PATCH] Free source reordering: long-press drag source cards/pills, order persisted in NSUserDefaults
//  - [PATCH] No native-UI flash on tab switch: overlay pre-mounted on Sources VC + synchronous tab-selection hook
//  - [PATCH] Glass card style: App grid cells on tinted rounded glass cards (icon dominant color, cached), toggleable in settings
//  - [PATCH] Custom background: photo library / file import image or preset gradients, persisted, with restore-default
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>

#pragma mark - Constants & Keys

static NSString *const kLCSGEnabledKey       = @"LCSourceGrid.enabled";
static NSString *const kLCSGNavModeKey       = @"LCSourceGrid.navMode";      // 0 = Mode A (Flat), 1 = Mode B (Two-Level)
static NSString *const kLCSGLayoutModeKey    = @"LCSourceGrid.layoutMode";   // 0 = 3-col Grid, 1 = 4-col Grid, 2 = Card List
static NSString *const kLCSGSortModeKey      = @"LCSourceGrid.sortMode";     // 0 = Default, 1 = Date Desc, 2 = Name A-Z
static NSString *const kLCSGCustomSourcesKey = @"LCSourceGrid.customSources";
static NSString *const kLCSGSourceOrderKey   = @"LCSourceGrid.sourceOrder"; // [PATCH] 源自由排序：按顺序存源 URL 数组
static NSString *const kLCSGGlassStyleKey    = @"LCSourceGrid.glassStyle";  // [PATCH] 玻璃卡片风格开关（默认开）
static NSString *const kLCSGBackgroundModeKey   = @"LCSourceGrid.backgroundMode";   // [PATCH] 背景模式 0=默认 1=图片 2=预置渐变
static NSString *const kLCSGBackgroundPresetKey = @"LCSourceGrid.backgroundPreset"; // [PATCH] 预置渐变下标

// [PATCH] 玻璃卡片风格是否开启：未设置过默认开
static BOOL LCSGGlassStyleEnabled(void) {
    id v = [[NSUserDefaults standardUserDefaults] objectForKey:kLCSGGlassStyleKey];
    return v ? [v boolValue] : YES;
}
static NSString *const kLCSGLogFileName      = @"LCSourceGrid.log";

typedef NS_ENUM(NSInteger, LCSGNavMode) {
    LCSGNavModeFlat = 0,      // 方案 A：顶部胶囊切换源，直接看全部 IPA
    LCSGNavModeTwoLevel = 1   // 方案 B：两级结构（源卡片列表 -> 点进看全部 IPA）
};

typedef NS_ENUM(NSInteger, LCSGLayoutMode) {
    LCSGLayoutModeGrid3 = 0,  // 3 列网格
    LCSGLayoutModeGrid4 = 1,  // 4 列网格
    LCSGLayoutModeCards = 2   // 精致横排卡片
};

typedef NS_ENUM(NSInteger, LCSGSortMode) {
    LCSGSortModeDefault = 0,
    LCSGSortModeDateDesc = 1,
    LCSGSortModeNameAsc = 2
};

#pragma mark - Safe JSON & Color Helpers

static NSString *LCSGString(id obj) {
    if ([obj isKindOfClass:[NSString class]]) return (NSString *)obj;
    if ([obj isKindOfClass:[NSNumber class]]) return [(NSNumber *)obj stringValue];
    return nil;
}

static NSArray *LCSGArray(id obj) {
    return [obj isKindOfClass:[NSArray class]] ? (NSArray *)obj : nil;
}

static NSDictionary *LCSGDict(id obj) {
    return [obj isKindOfClass:[NSDictionary class]] ? (NSDictionary *)obj : nil;
}

static long long LCSGInt64(id obj) {
    if ([obj isKindOfClass:[NSNumber class]]) return [(NSNumber *)obj longLongValue];
    if ([obj isKindOfClass:[NSString class]]) return [(NSString *)obj longLongValue];
    return 0;
}

static UIColor *LCSGColorFromHex(NSString *hexString) {
    if (!hexString || hexString.length == 0) return nil;
    NSString *clean = [[hexString stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]
                       stringByReplacingOccurrencesOfString:@"#" withString:@""];
    if (clean.length == 6) {
        unsigned int rgb = 0;
        if ([[NSScanner scannerWithString:clean] scanHexInt:&rgb]) {
            return [UIColor colorWithRed:((rgb >> 16) & 0xFF) / 255.0
                                   green:((rgb >> 8) & 0xFF) / 255.0
                                    blue:(rgb & 0xFF) / 255.0
                                   alpha:1.0];
        }
    }
    return nil;
}

// [PATCH] 玻璃卡片取色：把图标缩到 16x16 后统计平均色，偏向饱和像素（跳过近白/近黑/低饱和），
// 后台队列计算 + NSCache 按图标 URL 缓存，滚动时不重复算、不卡主线程。取不到返回 nil（调用方用中性灰）。
static NSCache<NSString *, UIColor *> *LCSGColorCache(void) {
    static NSCache *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [[NSCache alloc] init]; cache.countLimit = 500; });
    return cache;
}

static void LCSGDominantColorForImage(UIImage *image, NSString *cacheKey, void (^completion)(UIColor * _Nullable)) {
    if (!image) { if (completion) completion(nil); return; }
    if (cacheKey.length > 0) {
        UIColor *hit = [LCSGColorCache() objectForKey:cacheKey];
        if (hit) { if (completion) completion(hit); return; }
    }
    static dispatch_queue_t colorQueue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ colorQueue = dispatch_queue_create("com.lcsourcegrid.dominantcolor", DISPATCH_QUEUE_CONCURRENT); });
    dispatch_async(colorQueue, ^{
        UIColor *result = nil;
        CGImageRef cg = image.CGImage;
        if (cg) {
            const size_t W = 16, H = 16;
            uint8_t pixels[W * H * 4];
            CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
            CGContextRef ctx = CGBitmapContextCreate(pixels, W, H, 8, W * 4, cs,
                                                     (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
            if (ctx) {
                CGContextSetInterpolationQuality(ctx, kCGInterpolationLow);
                CGContextDrawImage(ctx, CGRectMake(0, 0, W, H), cg);
                double rSum = 0, gSum = 0, bSum = 0, wSum = 0;
                double rAll = 0, gAll = 0, bAll = 0; NSUInteger nAll = 0;
                for (size_t i = 0; i < W * H; i++) {
                    double a = pixels[i * 4 + 3] / 255.0;
                    if (a < 0.5) continue;
                    double r = pixels[i * 4] / 255.0 / a;
                    double g = pixels[i * 4 + 1] / 255.0 / a;
                    double b = pixels[i * 4 + 2] / 255.0 / a;
                    rAll += r; gAll += g; bAll += b; nAll++;
                    double mx = MAX(r, MAX(g, b)), mn = MIN(r, MIN(g, b));
                    double sat = (mx > 0.01) ? (mx - mn) / mx : 0;
                    if (sat < 0.25 || mx > 0.96 || mx < 0.08) continue; // 跳过近白/近黑/灰
                    double w = sat * sat;
                    rSum += r * w; gSum += g * w; bSum += b * w; wSum += w;
                }
                if (wSum > 0.01) {
                    result = [UIColor colorWithRed:rSum / wSum green:gSum / wSum blue:bSum / wSum alpha:1.0];
                } else if (nAll > 0) {
                    result = [UIColor colorWithRed:rAll / nAll green:gAll / nAll blue:bAll / nAll alpha:1.0];
                }
                CGContextRelease(ctx);
            }
            CGColorSpaceRelease(cs);
        }
        if (result && cacheKey.length > 0) [LCSGColorCache() setObject:result forKey:cacheKey];
        if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(result); });
    });
}

// [PATCH] 玻璃卡片底色：主色低透明度染色；深色模式稍浓、浅色模式更淡，保证文字可读
static UIColor *LCSGGlassBackgroundColor(UIColor *base, UITraitCollection *traits) {
    BOOL dark = (traits.userInterfaceStyle == UIUserInterfaceStyleDark);
    if (!base) {
        return dark ? [UIColor colorWithWhite:1.0 alpha:0.10]
                    : [UIColor colorWithWhite:0.0 alpha:0.06];
    }
    return [base colorWithAlphaComponent:(dark ? 0.32 : 0.18)];
}

// [PATCH] 玻璃卡片描边：白色低透明度细边
static CGColorRef LCSGGlassBorderColor(UITraitCollection *traits) {
    BOOL dark = (traits.userInterfaceStyle == UIUserInterfaceStyleDark);
    return [UIColor colorWithWhite:(dark ? 1.0 : 0.0) alpha:(dark ? 0.16 : 0.10)].CGColor;
}

// [PATCH] 改背景：背景图存宿主 App 的 Documents，重启保留
static NSString *LCSGBackgroundImagePath(void) {
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    return [docs stringByAppendingPathComponent:@"LCSourceGridBackground.jpg"];
}

// [PATCH] 改背景：预置渐变（名称 + 上下颜色）
static NSArray<NSDictionary *> *LCSGBackgroundPresets(void) {
    return @[
        @{@"name": @"深空蓝紫", @"top": @0x1B2A6B, @"bottom": @0x0B0F2A},
        @{@"name": @"墨绿",     @"top": @0x0F3D2E, @"bottom": @0x061A12},
        @{@"name": @"酒红",     @"top": @0x4A1020, @"bottom": @0x1A050C},
        @{@"name": @"石墨灰",   @"top": @0x2C2C30, @"bottom": @0x0E0E10},
        @{@"name": @"暖橙暮色", @"top": @0x5A2A12, @"bottom": @0x1C0D05},
    ];
}

static UIColor *LCSGColorFromRGBNumber(NSNumber *n) {
    unsigned int rgb = [n unsignedIntValue];
    return [UIColor colorWithRed:((rgb >> 16) & 0xFF) / 255.0
                           green:((rgb >> 8) & 0xFF) / 255.0
                            blue:(rgb & 0xFF) / 255.0 alpha:1.0];
}

static NSString *LCSGFormatByteSize(long long bytes) {
    if (bytes <= 0) return @"";
    double mb = (double)bytes / (1024.0 * 1024.0);
    if (mb >= 1024.0) {
        return [NSString stringWithFormat:@"%.2f GB", mb / 1024.0];
    } else if (mb >= 1.0) {
        return [NSString stringWithFormat:@"%.1f MB", mb];
    } else {
        return [NSString stringWithFormat:@"%.0f KB", (double)bytes / 1024.0];
    }
}

static NSString *LCSGNormalizeURL(NSString *urlStr) {
    if (!urlStr) return nil;
    NSString *trimmed = [urlStr stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmed.length < 8) return nil;
    if (![trimmed hasPrefix:@"http://"] && ![trimmed hasPrefix:@"https://"]) return nil;
    return trimmed;
}

static NSString *LCSGHashString(NSString *str) {
    NSUInteger h = 5381;
    const char *cstr = [str UTF8String];
    if (!cstr) return @"0";
    while (*cstr) {
        h = ((h << 5) + h) + (unsigned char)(*cstr++);
    }
    return [NSString stringWithFormat:@"%016lx", (unsigned long)h];
}

#pragma mark - Logger

static void LCSGLog(NSString *fmt, ...) {
    va_list args;
    va_start(args, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:args];
    va_end(args);
    NSLog(@"[LCSourceGrid] %@", msg);

    static dispatch_queue_t logQueue;
    static NSString *logPath;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        logQueue = dispatch_queue_create("com.lcsourcegrid.log", DISPATCH_QUEUE_SERIAL);
        NSArray *paths = NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSUserDomainMask, YES);
        NSString *logsDir = [paths.firstObject stringByAppendingPathComponent:@"Logs"];
        [[NSFileManager defaultManager] createDirectoryAtPath:logsDir withIntermediateDirectories:YES attributes:nil error:nil];
        logPath = [logsDir stringByAppendingPathComponent:kLCSGLogFileName];
    });

    dispatch_async(logQueue, ^{
        NSString *line = [NSString stringWithFormat:@"[%@] %@\n", [NSDate date], msg];
        NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
        if ([[NSFileManager defaultManager] fileExistsAtPath:logPath]) {
            NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:logPath];
            [fh seekToEndOfFile];
            [fh writeData:data];
            [fh closeFile];
        } else {
            [data writeToFile:logPath atomically:YES];
        }
    });
}

#pragma mark - Data Models

@interface LCSGAppVersion : NSObject
@property (nonatomic, copy) NSString *version;
@property (nonatomic, copy) NSString *date;
@property (nonatomic, copy) NSString *downloadURL;
@property (nonatomic, copy) NSString *localizedDescription;
@property (nonatomic, assign) long long size;
@end

@implementation LCSGAppVersion
@end

@interface LCSGAppItem : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *bundleIdentifier;
@property (nonatomic, copy) NSString *developerName;
@property (nonatomic, copy) NSString *subtitle;
@property (nonatomic, copy) NSString *localizedDescription;
@property (nonatomic, copy) NSString *iconURL;
@property (nonatomic, copy) NSString *tintColorHex;
@property (nonatomic, copy) NSString *version;
@property (nonatomic, copy) NSString *versionDate;
@property (nonatomic, copy) NSString *versionDescription;
@property (nonatomic, copy) NSString *downloadURL;
@property (nonatomic, assign) long long size;
@property (nonatomic, copy) NSString *sourceName;
@property (nonatomic, copy) NSString *sourceURL;
@property (nonatomic, strong) NSArray<LCSGAppVersion *> *versions;
@end

@implementation LCSGAppItem
@end

@interface LCSGSourceRepo : NSObject
@property (nonatomic, copy) NSString *url;
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *subtitle;
@property (nonatomic, copy) NSString *iconURL;
@property (nonatomic, copy) NSString *tintColorHex;
@property (nonatomic, strong) NSArray<LCSGAppItem *> *apps;
@property (nonatomic, assign) BOOL isLoading;
@property (nonatomic, copy) NSString *errorMessage;
@end

@implementation LCSGSourceRepo
@end

#pragma mark - Image Loader & Cache

@interface LCSGImageLoader : NSObject
+ (instancetype)shared;
- (void)loadImageURL:(NSString *)urlString completion:(void (^)(UIImage * _Nullable image, NSString *urlString))completion;
@end

@implementation LCSGImageLoader {
    NSCache<NSString *, UIImage *> *_memCache;
    NSString *_diskDir;
    NSURLSession *_session;
    NSMutableDictionary<NSString *, NSMutableArray *> *_inflight;
    dispatch_queue_t _syncQueue;
}

+ (instancetype)shared {
    static LCSGImageLoader *inst;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [[LCSGImageLoader alloc] init];
    });
    return inst;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _memCache = [[NSCache alloc] init];
        _memCache.countLimit = 400;
        _inflight = [NSMutableDictionary dictionary];
        _syncQueue = dispatch_queue_create("com.lcsourcegrid.imgcache", DISPATCH_QUEUE_SERIAL);

        NSArray *caches = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES);
        _diskDir = [caches.firstObject stringByAppendingPathComponent:@"LCSourceGridIcons"];
        [[NSFileManager defaultManager] createDirectoryAtPath:_diskDir withIntermediateDirectories:YES attributes:nil error:nil];

        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration defaultSessionConfiguration];
        cfg.timeoutIntervalForRequest = 15.0;
        cfg.HTTPMaximumConnectionsPerHost = 6;
        _session = [NSURLSession sessionWithConfiguration:cfg];
    }
    return self;
}

- (void)loadImageURL:(NSString *)urlString completion:(void (^)(UIImage *, NSString *))completion {
    if (!urlString || urlString.length == 0) {
        if (completion) completion(nil, urlString);
        return;
    }

    UIImage *cached = [_memCache objectForKey:urlString];
    if (cached) {
        if (completion) completion(cached, urlString);
        return;
    }

    NSString *diskPath = [_diskDir stringByAppendingPathComponent:[LCSGHashString(urlString) stringByAppendingPathExtension:@"img"]];

    dispatch_async(_syncQueue, ^{
        if ([[NSFileManager defaultManager] fileExistsAtPath:diskPath]) {
            NSData *data = [NSData dataWithContentsOfFile:diskPath];
            UIImage *img = data ? [UIImage imageWithData:data] : nil;
            if (img) {
                [self->_memCache setObject:img forKey:urlString];
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (completion) completion(img, urlString);
                });
                return;
            }
        }

        NSMutableArray *callbacks = self->_inflight[urlString];
        if (callbacks) {
            if (completion) [callbacks addObject:[completion copy]];
            return;
        }
        callbacks = [NSMutableArray array];
        if (completion) [callbacks addObject:[completion copy]];
        self->_inflight[urlString] = callbacks;

        NSURL *url = [NSURL URLWithString:urlString];
        if (!url) {
            NSArray *cbs = [self->_inflight[urlString] copy];
            [self->_inflight removeObjectForKey:urlString];
            dispatch_async(dispatch_get_main_queue(), ^{
                for (void (^cb)(UIImage *, NSString *) in cbs) cb(nil, urlString);
            });
            return;
        }

        NSURLSessionDataTask *task = [self->_session dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            UIImage *img = nil;
            if (data.length > 0 && !error) {
                img = [UIImage imageWithData:data];
                if (img) {
                    [self->_memCache setObject:img forKey:urlString];
                    [data writeToFile:diskPath atomically:YES];
                }
            }
            dispatch_async(self->_syncQueue, ^{
                NSArray *cbs = [self->_inflight[urlString] copy];
                [self->_inflight removeObjectForKey:urlString];
                dispatch_async(dispatch_get_main_queue(), ^{
                    for (void (^cb)(UIImage *, NSString *) in cbs) cb(img, urlString);
                });
            });
        }];
        [task resume];
    });
}

@end

#pragma mark - LiveContainer Source Discovery & Parser

@interface LCSGSourceManager : NSObject
@property (nonatomic, strong) NSMutableArray<LCSGSourceRepo *> *repos;
@property (nonatomic, strong) NSMutableArray<NSString *> *diagnosticNotes;
+ (instancetype)shared;
- (NSArray<NSString *> *)discoverAllSourceURLs;
- (void)reloadAllSourcesForceNetwork:(BOOL)forceNetwork onUpdate:(void (^)(void))onUpdate;
- (void)addCustomSourceURL:(NSString *)urlString;
- (void)removeCustomSourceURL:(NSString *)urlString;
- (BOOL)isCustomSourceURL:(NSString *)urlString; // [PATCH] 是否为插件自己添加的自定义源
- (NSArray<NSString *> *)applySavedSourceOrderToURLs:(NSArray<NSString *> *)urls; // [PATCH] 按保存的顺序排列源 URL，新源追加末尾
- (void)saveCurrentSourceOrder; // [PATCH] 把当前 repos 顺序持久化
- (void)moveRepoFromIndex:(NSUInteger)fromIndex toIndex:(NSUInteger)toIndex; // [PATCH] 拖动排序时同步数据并保存
- (void)installAppWithDownloadURL:(NSString *)downloadURL fromVC:(UIViewController *)vc;
@end

@implementation LCSGSourceManager {
    NSURLSession *_session;
    NSString *_repoCacheDir;
}

+ (instancetype)shared {
    static LCSGSourceManager *inst;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [[LCSGSourceManager alloc] init];
    });
    return inst;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _repos = [NSMutableArray array];
        _diagnosticNotes = [NSMutableArray array];
        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration defaultSessionConfiguration];
        cfg.timeoutIntervalForRequest = 20.0;
        cfg.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
        _session = [NSURLSession sessionWithConfiguration:cfg];

        NSArray *caches = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES);
        _repoCacheDir = [caches.firstObject stringByAppendingPathComponent:@"LCSourceGridRepos"];
        [[NSFileManager defaultManager] createDirectoryAtPath:_repoCacheDir withIntermediateDirectories:YES attributes:nil error:nil];
    }
    return self;
}

- (void)extractURLsFromObject:(id)obj intoSet:(NSMutableOrderedSet<NSString *> *)urls depth:(NSInteger)depth {
    if (!obj || depth > 5) return;

    if ([obj isKindOfClass:[NSString class]]) {
        NSString *s = (NSString *)obj;
        NSString *norm = LCSGNormalizeURL(s);
        if (norm) {
            [urls addObject:norm];
            return;
        }
        // Maybe JSON string
        if ([s hasPrefix:@"["] || [s hasPrefix:@"{"]) {
            NSData *d = [s dataUsingEncoding:NSUTF8StringEncoding];
            id parsed = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
            if (parsed) {
                [self extractURLsFromObject:parsed intoSet:urls depth:depth + 1];
            }
        }
    } else if ([obj isKindOfClass:[NSURL class]]) {
        NSString *norm = LCSGNormalizeURL([(NSURL *)obj absoluteString]);
        if (norm) [urls addObject:norm];
    } else if ([obj isKindOfClass:[NSArray class]]) {
        for (id item in (NSArray *)obj) {
            [self extractURLsFromObject:item intoSet:urls depth:depth + 1];
        }
    } else if ([obj isKindOfClass:[NSDictionary class]]) {
        NSDictionary *dict = (NSDictionary *)obj;
        NSArray *preferredKeys = @[@"sourceURL", @"sourceUrl", @"url", @"repoURL", @"repoUrl", @"feedURL", @"link"];
        BOOL foundPreferred = NO;
        for (NSString *k in preferredKeys) {
            id val = dict[k];
            if (val) {
                [self extractURLsFromObject:val intoSet:urls depth:depth + 1];
                foundPreferred = YES;
            }
        }
        if (!foundPreferred) {
            for (NSString *k in dict) {
                NSString *lk = k.lowercaseString;
                if ([lk containsString:@"source"] || [lk containsString:@"repo"] || [lk containsString:@"url"]) {
                    [self extractURLsFromObject:dict[k] intoSet:urls depth:depth + 1];
                }
            }
        }
    } else if ([obj isKindOfClass:[NSData class]]) {
        NSData *data = (NSData *)obj;
        if (data.length == 0 || data.length > 5 * 1024 * 1024) return;
        id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (json) {
            [self extractURLsFromObject:json intoSet:urls depth:depth + 1];
            return;
        }
        id plist = [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListImmutable format:nil error:nil];
        if (plist) {
            [self extractURLsFromObject:plist intoSet:urls depth:depth + 1];
            return;
        }
        // Fallback: scan UTF-8 text inside encoded blobs for https:// URLs
        NSString *utf8 = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        if (!utf8) utf8 = [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding];
        if (utf8.length > 0) {
            NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@"https?://[A-Za-z0-9._~:/?#\\[\\]@!$&'()*+,;=%-]+" options:0 error:nil];
            NSArray<NSTextCheckingResult *> *matches = [re matchesInString:utf8 options:0 range:NSMakeRange(0, utf8.length)];
            for (NSTextCheckingResult *m in matches) {
                NSString *candidate = LCSGNormalizeURL([utf8 substringWithRange:m.range]);
                if (candidate && ![candidate hasSuffix:@".png"] && ![candidate hasSuffix:@".jpg"] && ![candidate hasSuffix:@".jpeg"] && ![candidate hasSuffix:@".ipa"]) {
                    [urls addObject:candidate];
                }
            }
        }
    }
}

- (void)scanUserDefaults:(NSUserDefaults *)defaults label:(NSString *)label intoSet:(NSMutableOrderedSet<NSString *> *)urls {
    if (!defaults) return;
    NSDictionary *rep = [defaults dictionaryRepresentation];
    for (NSString *key in rep) {
        if ([key hasPrefix:@"LCSourceGrid."]) continue;
        NSString *lk = key.lowercaseString;
        if ([lk containsString:@"source"] || [lk containsString:@"repo"] || [lk containsString:@"altsource"]) {
            NSUInteger before = urls.count;
            [self extractURLsFromObject:rep[key] intoSet:urls depth:0];
            NSUInteger added = urls.count - before;
            [self.diagnosticNotes addObject:[NSString stringWithFormat:@"[%@] key=%@ (%@) -> +%lu URLs",
                                             label, key, NSStringFromClass([rep[key] class]), (unsigned long)added]];
        }
    }
}

- (void)scanDirectory:(NSString *)dirPath label:(NSString *)label intoSet:(NSMutableOrderedSet<NSString *> *)urls {
    if (!dirPath) return;
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:dirPath error:nil];
    for (NSString *name in items) {
        NSString *lname = name.lowercaseString;
        if (!([lname containsString:@"source"] || [lname containsString:@"repo"])) continue;
        if (!([lname hasSuffix:@".json"] || [lname hasSuffix:@".plist"])) continue;
        NSString *full = [dirPath stringByAppendingPathComponent:name];
        NSData *data = [NSData dataWithContentsOfFile:full];
        if (!data) continue;
        NSUInteger before = urls.count;
        [self extractURLsFromObject:data intoSet:urls depth:0];
        NSUInteger added = urls.count - before;
        [self.diagnosticNotes addObject:[NSString stringWithFormat:@"[File:%@] %@ -> +%lu URLs",
                                         label, name, (unsigned long)added]];
    }
}

- (NSArray<NSString *> *)discoverAllSourceURLs {
    [self.diagnosticNotes removeAllObjects];
    NSMutableOrderedSet<NSString *> *urls = [NSMutableOrderedSet orderedSet];

    // 1. Standard UserDefaults
    [self scanUserDefaults:[NSUserDefaults standardUserDefaults] label:@"StandardUD" intoSet:urls];

    // 2. LiveContainer AppGroup UserDefaults (via LCSharedUtils if available)
    Class sharedUtils = NSClassFromString(@"LCSharedUtils");
    if (sharedUtils) {
        SEL udSel = NSSelectorFromString(@"appGroupUserDefault");
        if ([sharedUtils respondsToSelector:udSel]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
            id groupUD = [sharedUtils performSelector:udSel];
#pragma clang diagnostic pop
            if ([groupUD isKindOfClass:[NSUserDefaults class]]) {
                [self scanUserDefaults:(NSUserDefaults *)groupUD label:@"AppGroupUD" intoSet:urls];
            }
        }
        SEL pathSel = NSSelectorFromString(@"appGroupPath");
        if ([sharedUtils respondsToSelector:pathSel]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
            id gp = [sharedUtils performSelector:pathSel];
#pragma clang diagnostic pop
            if ([gp isKindOfClass:[NSString class]]) {
                [self scanDirectory:(NSString *)gp label:@"AppGroup" intoSet:urls];
                [self scanDirectory:[(NSString *)gp stringByAppendingPathComponent:@"LiveContainer"] label:@"AppGroup/LC" intoSet:urls];
            }
        }
    }

    // 3. Sandbox Documents & Application Support
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    NSString *appSup = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject;
    [self scanDirectory:docs label:@"Documents" intoSet:urls];
    [self scanDirectory:appSup label:@"AppSupport" intoSet:urls];

    // 4. User custom added URLs inside LCSourceGrid
    NSArray *custom = [[NSUserDefaults standardUserDefaults] arrayForKey:kLCSGCustomSourcesKey];
    for (id item in custom) {
        NSString *norm = LCSGNormalizeURL(LCSGString(item));
        if (norm) [urls addObject:norm];
    }

    LCSGLog(@"Discovered %lu source URLs", (unsigned long)urls.count);
    return [self applySavedSourceOrderToURLs:[urls array]]; // [PATCH] 按用户拖动保存的顺序返回
}

- (void)addCustomSourceURL:(NSString *)urlString {
    NSString *norm = LCSGNormalizeURL(urlString);
    if (!norm) return;
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    NSMutableArray *list = [NSMutableArray arrayWithArray:[ud arrayForKey:kLCSGCustomSourcesKey] ?: @[]];
    if (![list containsObject:norm]) {
        [list addObject:norm];
        [ud setObject:list forKey:kLCSGCustomSourcesKey];
        [ud synchronize];
    }
}

- (void)removeCustomSourceURL:(NSString *)urlString {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    NSMutableArray *list = [NSMutableArray arrayWithArray:[ud arrayForKey:kLCSGCustomSourcesKey] ?: @[]];
    [list removeObject:urlString];
    [ud setObject:list forKey:kLCSGCustomSourcesKey];
    // [PATCH] 删源时同步清理排序记录，避免残留 URL 占位
    NSMutableArray *order = [NSMutableArray arrayWithArray:[ud arrayForKey:kLCSGSourceOrderKey] ?: @[]];
    [order removeObject:urlString];
    NSString *norm = LCSGNormalizeURL(urlString);
    if (norm) [order removeObject:norm];
    [ud setObject:order forKey:kLCSGSourceOrderKey];
    [ud synchronize];
}

// [PATCH] 判断某个源 URL 是否为插件自己添加的自定义源；LiveContainer 自带源不在 kLCSGCustomSourcesKey 里，返回 NO
- (BOOL)isCustomSourceURL:(NSString *)urlString {
    NSString *norm = LCSGNormalizeURL(urlString);
    if (!norm) return NO;
    NSArray *custom = [[NSUserDefaults standardUserDefaults] arrayForKey:kLCSGCustomSourcesKey];
    return [custom containsObject:norm];
}

// [PATCH] 源自由排序：已保存顺序优先，未记录的新源按发现顺序追加末尾；已失效的记录自动忽略
- (NSArray<NSString *> *)applySavedSourceOrderToURLs:(NSArray<NSString *> *)urls {
    NSArray *saved = [[NSUserDefaults standardUserDefaults] arrayForKey:kLCSGSourceOrderKey];
    if (![saved isKindOfClass:[NSArray class]] || saved.count == 0) return urls;
    NSMutableArray<NSString *> *ordered = [NSMutableArray arrayWithCapacity:urls.count];
    for (id item in saved) {
        NSString *u = LCSGNormalizeURL(LCSGString(item));
        if (u && [urls containsObject:u] && ![ordered containsObject:u]) {
            [ordered addObject:u];
        }
    }
    for (NSString *u in urls) {
        if (![ordered containsObject:u]) [ordered addObject:u];
    }
    return [ordered copy];
}

// [PATCH] 源自由排序：持久化当前 repos 的 URL 顺序，重启后 discover 时按此排列
- (void)saveCurrentSourceOrder {
    NSMutableArray<NSString *> *order = [NSMutableArray arrayWithCapacity:self.repos.count];
    for (LCSGSourceRepo *repo in self.repos) {
        if (repo.url.length > 0 && ![order containsObject:repo.url]) [order addObject:repo.url];
    }
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud setObject:order forKey:kLCSGSourceOrderKey];
    [ud synchronize];
    LCSGLog(@"[PATCH] Saved source order (%lu): %@", (unsigned long)order.count, [order componentsJoinedByString:@", "]);
}

// [PATCH] 源自由排序：拖动过程中同步 repos 数组并立即保存
- (void)moveRepoFromIndex:(NSUInteger)fromIndex toIndex:(NSUInteger)toIndex {
    if (fromIndex >= self.repos.count || toIndex >= self.repos.count || fromIndex == toIndex) return;
    LCSGSourceRepo *repo = self.repos[fromIndex];
    [self.repos removeObjectAtIndex:fromIndex];
    [self.repos insertObject:repo atIndex:toIndex];
    [self saveCurrentSourceOrder];
}

- (BOOL)parseJSONData:(NSData *)data intoRepo:(LCSGSourceRepo *)repo {
    if (data.length == 0) return NO;
    NSError *err = nil;
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:&err];
    NSDictionary *root = LCSGDict(obj);
    if (!root || err) return NO;

    repo.name = LCSGString(root[@"name"]) ?: [NSURL URLWithString:repo.url].host ?: repo.url;
    repo.subtitle = LCSGString(root[@"subtitle"]) ?: LCSGString(root[@"description"]) ?: @"";
    repo.iconURL = LCSGString(root[@"iconURL"]) ?: LCSGString(root[@"sourceicon"]) ?: LCSGString(root[@"icon"]);
    repo.tintColorHex = LCSGString(root[@"tintColor"]);

    NSArray *rawApps = LCSGArray(root[@"apps"]);
    NSMutableArray<LCSGAppItem *> *parsedApps = [NSMutableArray arrayWithCapacity:rawApps.count];

    for (id entry in rawApps) {
        NSDictionary *d = LCSGDict(entry);
        if (!d) continue;

        LCSGAppItem *item = [[LCSGAppItem alloc] init];
        item.name = LCSGString(d[@"name"]) ?: @"Unknown App";
        item.bundleIdentifier = LCSGString(d[@"bundleIdentifier"]) ?: LCSGString(d[@"bundleID"]) ?: @"";
        item.developerName = LCSGString(d[@"developerName"]) ?: @"";
        item.subtitle = LCSGString(d[@"subtitle"]) ?: @"";
        item.localizedDescription = LCSGString(d[@"localizedDescription"]) ?: LCSGString(d[@"description"]) ?: @"";
        item.iconURL = LCSGString(d[@"iconURL"]) ?: LCSGString(d[@"icon"]);
        item.tintColorHex = LCSGString(d[@"tintColor"]) ?: repo.tintColorHex;
        item.sourceName = repo.name;
        item.sourceURL = repo.url;

        // Parse versions array (AltSource v2)
        NSArray *rawVersions = LCSGArray(d[@"versions"]);
        NSMutableArray<LCSGAppVersion *> *vers = [NSMutableArray array];
        for (id vEntry in rawVersions) {
            NSDictionary *vd = LCSGDict(vEntry);
            if (!vd) continue;
            LCSGAppVersion *v = [[LCSGAppVersion alloc] init];
            v.version = LCSGString(vd[@"version"]) ?: @"";
            v.date = LCSGString(vd[@"date"]) ?: @"";
            v.downloadURL = LCSGString(vd[@"downloadURL"]);
            v.localizedDescription = LCSGString(vd[@"localizedDescription"]) ?: @"";
            v.size = LCSGInt64(vd[@"size"]);
            if (v.downloadURL.length > 0) {
                [vers addObject:v];
            }
        }

        // Top-level fields (AltSource v1 / fallback)
        NSString *topVer = LCSGString(d[@"version"]);
        NSString *topDate = LCSGString(d[@"versionDate"]);
        NSString *topDesc = LCSGString(d[@"versionDescription"]);
        NSString *topDL = LCSGString(d[@"downloadURL"]);
        long long topSize = LCSGInt64(d[@"size"]);

        if (vers.count > 0) {
            item.versions = vers;
            LCSGAppVersion *latest = vers.firstObject;
            item.version = topVer.length > 0 ? topVer : latest.version;
            item.versionDate = topDate.length > 0 ? topDate : latest.date;
            item.versionDescription = topDesc.length > 0 ? topDesc : latest.localizedDescription;
            item.downloadURL = latest.downloadURL.length > 0 ? latest.downloadURL : topDL;
            item.size = latest.size > 0 ? latest.size : topSize;
        } else {
            item.version = topVer ?: @"";
            item.versionDate = topDate ?: @"";
            item.versionDescription = topDesc ?: @"";
            item.downloadURL = topDL ?: @"";
            item.size = topSize;
            if (item.downloadURL.length > 0) {
                LCSGAppVersion *single = [[LCSGAppVersion alloc] init];
                single.version = item.version.length > 0 ? item.version : @"Latest";
                single.date = item.versionDate;
                single.downloadURL = item.downloadURL;
                single.localizedDescription = item.versionDescription;
                single.size = item.size;
                item.versions = @[single];
            } else {
                item.versions = @[];
            }
        }

        if (item.downloadURL.length > 0) {
            [parsedApps addObject:item];
        }
    }

    repo.apps = parsedApps;
    repo.errorMessage = nil;
    return YES;
}

- (void)reloadAllSourcesForceNetwork:(BOOL)forceNetwork onUpdate:(void (^)(void))onUpdate {
    NSArray<NSString *> *urls = [self discoverAllSourceURLs];
    [self.repos removeAllObjects];

    for (NSString *urlStr in urls) {
        LCSGSourceRepo *repo = [[LCSGSourceRepo alloc] init];
        repo.url = urlStr;
        repo.name = [NSURL URLWithString:urlStr].host ?: urlStr;
        repo.apps = @[];
        repo.isLoading = YES;
        [self.repos addObject:repo];

        NSString *cachePath = [_repoCacheDir stringByAppendingPathComponent:[LCSGHashString(urlStr) stringByAppendingPathExtension:@"json"]];
        if (!forceNetwork && [[NSFileManager defaultManager] fileExistsAtPath:cachePath]) {
            NSData *cachedData = [NSData dataWithContentsOfFile:cachePath];
            if ([self parseJSONData:cachedData intoRepo:repo]) {
                repo.isLoading = NO;
            }
        }
    }

    if (onUpdate) {
        dispatch_async(dispatch_get_main_queue(), onUpdate);
    }

    for (LCSGSourceRepo *repo in [self.repos copy]) {
        if (!forceNetwork && !repo.isLoading && repo.apps.count > 0) continue;
        NSURL *url = [NSURL URLWithString:repo.url];
        if (!url) {
            repo.isLoading = NO;
            repo.errorMessage = @"无效链接";
            continue;
        }
        NSString *cachePath = [_repoCacheDir stringByAppendingPathComponent:[LCSGHashString(repo.url) stringByAppendingPathExtension:@"json"]];
        NSURLSessionDataTask *task = [_session dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            BOOL ok = NO;
            if (data.length > 0 && !error) {
                ok = [self parseJSONData:data intoRepo:repo];
                if (ok) {
                    [data writeToFile:cachePath atomically:YES];
                }
            }
            if (!ok) {
                repo.errorMessage = error ? error.localizedDescription : @"JSON 解析失败";
            }
            repo.isLoading = NO;
            dispatch_async(dispatch_get_main_queue(), ^{
                if (onUpdate) onUpdate();
            });
        }];
        [task resume];
    }
}

- (void)installAppWithDownloadURL:(NSString *)downloadURL fromVC:(UIViewController *)vc {
    if (downloadURL.length == 0) return;

    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:@"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"];
    NSString *encoded = [downloadURL stringByAddingPercentEncodingWithAllowedCharacters:allowed];
    NSString *schemeStr = [NSString stringWithFormat:@"livecontainer://install?url=%@", encoded ?: @""];
    NSURL *installURL = [NSURL URLWithString:schemeStr];

    LCSGLog(@"Triggering install URL: %@", schemeStr);
    if (installURL) {
        [[UIApplication sharedApplication] openURL:installURL options:@{} completionHandler:^(BOOL success) {
            if (!success && vc) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"无法唤起原生安装"
                                                                                   message:@"已为你准备好直链，可复制后在 LiveContainer 中手动安装。"
                                                                            preferredStyle:UIAlertControllerStyleAlert];
                    [alert addAction:[UIAlertAction actionWithTitle:@"复制 IPA 链接" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
                        [UIPasteboard generalPasteboard].string = downloadURL;
                    }]];
                    [alert addAction:[UIAlertAction actionWithTitle:@"关闭" style:UIAlertActionStyleCancel handler:nil]];
                    [vc presentViewController:alert animated:YES completion:nil];
                });
            }
        }];
    }
}

@end

#pragma mark - UI Cells

// 1. Top Source Filter Pill Cell (Mode A)
@interface LCSGPillCell : UICollectionViewCell
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, copy) void (^onLongPress)(void); // [PATCH] 长按回调（胶囊删除用）
- (void)configureWithTitle:(NSString *)title selected:(BOOL)selected;
@end

@implementation LCSGPillCell
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.contentView.layer.cornerRadius = 16;
        self.contentView.layer.masksToBounds = YES;
        _titleLabel = [[UILabel alloc] init];
        _titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
        _titleLabel.textAlignment = NSTextAlignmentCenter;
        _titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
        [self.contentView addSubview:_titleLabel];
        [NSLayoutConstraint activateConstraints:@[
            [_titleLabel.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:12],
            [_titleLabel.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-12],
            [_titleLabel.topAnchor constraintEqualToAnchor:self.contentView.topAnchor constant:6],
            [_titleLabel.bottomAnchor constraintEqualToAnchor:self.contentView.bottomAnchor constant:-6]
        ]];

        // [PATCH] 长按胶囊：触发删除流程（是否可删由回调方判断）
        UILongPressGestureRecognizer *longPress = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(handleLongPress:)];
        [self.contentView addGestureRecognizer:longPress];
    }
    return self;
}

- (void)configureWithTitle:(NSString *)title selected:(BOOL)selected {
    _titleLabel.text = title;
    if (selected) {
        self.contentView.backgroundColor = [UIColor systemBlueColor];
        _titleLabel.textColor = [UIColor whiteColor];
    } else {
        self.contentView.backgroundColor = [UIColor secondarySystemBackgroundColor];
        _titleLabel.textColor = [UIColor labelColor];
    }
}

// [PATCH] 长按手势：只在按下瞬间触发一次
- (void)handleLongPress:(UILongPressGestureRecognizer *)gr {
    if (gr.state == UIGestureRecognizerStateBegan && self.onLongPress) {
        self.onLongPress();
    }
}
@end

// 2. Source Repo Card Cell (Mode B Level 1)
@interface LCSGSourceCardCell : UICollectionViewCell
@property (nonatomic, strong) UIImageView *iconView;
@property (nonatomic, strong) UILabel *nameLabel;
@property (nonatomic, strong) UILabel *subtitleLabel;
@property (nonatomic, strong) UILabel *countBadge;
@property (nonatomic, copy) NSString *currentIconURL;
@property (nonatomic, copy) void (^onLongPress)(void); // [PATCH] 长按回调（源卡片删除用）
- (void)configureWithRepo:(LCSGSourceRepo *)repo;
@end

@implementation LCSGSourceCardCell
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.contentView.backgroundColor = [UIColor secondarySystemBackgroundColor];
        self.contentView.layer.cornerRadius = 16;
        self.contentView.layer.masksToBounds = YES;

        _iconView = [[UIImageView alloc] init];
        _iconView.contentMode = UIViewContentModeScaleAspectFill;
        _iconView.layer.cornerRadius = 12;
        _iconView.layer.masksToBounds = YES;
        _iconView.backgroundColor = [UIColor tertiarySystemFillColor];
        _iconView.translatesAutoresizingMaskIntoConstraints = NO;

        _nameLabel = [[UILabel alloc] init];
        _nameLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightBold];
        _nameLabel.textColor = [UIColor labelColor];
        _nameLabel.translatesAutoresizingMaskIntoConstraints = NO;

        _subtitleLabel = [[UILabel alloc] init];
        _subtitleLabel.font = [UIFont systemFontOfSize:12];
        _subtitleLabel.textColor = [UIColor secondaryLabelColor];
        _subtitleLabel.numberOfLines = 2;
        _subtitleLabel.translatesAutoresizingMaskIntoConstraints = NO;

        _countBadge = [[UILabel alloc] init];
        _countBadge.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
        _countBadge.textColor = [UIColor systemBlueColor];
        _countBadge.backgroundColor = [[UIColor systemBlueColor] colorWithAlphaComponent:0.12];
        _countBadge.textAlignment = NSTextAlignmentCenter;
        _countBadge.layer.cornerRadius = 11;
        _countBadge.layer.masksToBounds = YES;
        _countBadge.translatesAutoresizingMaskIntoConstraints = NO;

        [self.contentView addSubview:_iconView];
        [self.contentView addSubview:_nameLabel];
        [self.contentView addSubview:_subtitleLabel];
        [self.contentView addSubview:_countBadge];

        [NSLayoutConstraint activateConstraints:@[
            [_iconView.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:14],
            [_iconView.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],
            [_iconView.widthAnchor constraintEqualToConstant:48],
            [_iconView.heightAnchor constraintEqualToConstant:48],

            [_countBadge.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-14],
            [_countBadge.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],
            [_countBadge.heightAnchor constraintEqualToConstant:24],
            [_countBadge.widthAnchor constraintGreaterThanOrEqualToConstant:58],

            [_nameLabel.leadingAnchor constraintEqualToAnchor:_iconView.trailingAnchor constant:12],
            [_nameLabel.trailingAnchor constraintLessThanOrEqualToAnchor:_countBadge.leadingAnchor constant:-10],
            [_nameLabel.topAnchor constraintEqualToAnchor:self.contentView.topAnchor constant:14],

            [_subtitleLabel.leadingAnchor constraintEqualToAnchor:_nameLabel.leadingAnchor],
            [_subtitleLabel.trailingAnchor constraintEqualToAnchor:_countBadge.leadingAnchor constant:-10],
            [_subtitleLabel.topAnchor constraintEqualToAnchor:_nameLabel.bottomAnchor constant:3],
            [_subtitleLabel.bottomAnchor constraintLessThanOrEqualToAnchor:self.contentView.bottomAnchor constant:-10]
        ]];

        // [PATCH] 长按源卡片：触发删除流程（是否可删由回调方判断）
        UILongPressGestureRecognizer *longPress = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(handleLongPress:)];
        [self.contentView addGestureRecognizer:longPress];
    }
    return self;
}

- (void)configureWithRepo:(LCSGSourceRepo *)repo {
    _nameLabel.text = repo.name ?: repo.url;
    if (repo.errorMessage.length > 0) {
        _subtitleLabel.text = [NSString stringWithFormat:@"加载失败: %@", repo.errorMessage];
    } else {
        _subtitleLabel.text = repo.subtitle.length > 0 ? repo.subtitle : repo.url;
    }

    if (repo.isLoading) {
        _countBadge.text = @" 加载中 ";
    } else {
        _countBadge.text = [NSString stringWithFormat:@" %lu 个 ", (unsigned long)repo.apps.count];
    }

    self.currentIconURL = repo.iconURL;
    _iconView.image = [UIImage systemImageNamed:@"books.vertical.fill"];
    _iconView.tintColor = [UIColor systemBlueColor];

    // [PATCH] 玻璃卡片风格：源卡片同步染色 + 细描边（关掉时恢复原样）
    [self applyGlassStyleWithBaseColor:LCSGColorFromHex(repo.tintColorHex)];

    if (repo.iconURL.length > 0) {
        NSString *targetURL = repo.iconURL;
        __weak typeof(self) weakSelf = self;
        [[LCSGImageLoader shared] loadImageURL:targetURL completion:^(UIImage *image, NSString *u) {
            if (image && [weakSelf.currentIconURL isEqualToString:u]) {
                weakSelf.iconView.image = image;
                // [PATCH] 图标加载完后按主色给玻璃卡片染色（有 tintColor 时以 tint 为准）
                if (!LCSGColorFromHex(repo.tintColorHex)) {
                    LCSGDominantColorForImage(image, u, ^(UIColor *color) {
                        if ([weakSelf.currentIconURL isEqualToString:u]) {
                            [weakSelf applyGlassStyleWithBaseColor:color];
                        }
                    });
                }
            }
        }];
    }
}

// [PATCH] 玻璃卡片风格（源卡片）：圆角 + 主色染色底 + 细描边；关掉恢复 secondarySystemBackground
- (void)applyGlassStyleWithBaseColor:(UIColor *)base {
    if (LCSGGlassStyleEnabled()) {
        self.contentView.backgroundColor = LCSGGlassBackgroundColor(base, self.traitCollection);
        self.contentView.layer.cornerRadius = 20;
        self.contentView.layer.borderWidth = 0.5;
        self.contentView.layer.borderColor = LCSGGlassBorderColor(self.traitCollection);
    } else {
        self.contentView.backgroundColor = [UIColor secondarySystemBackgroundColor];
        self.contentView.layer.cornerRadius = 16;
        self.contentView.layer.borderWidth = 0;
        self.contentView.layer.borderColor = nil;
    }
}

// [PATCH] 长按手势：只在按下瞬间触发一次
- (void)handleLongPress:(UILongPressGestureRecognizer *)gr {
    if (gr.state == UIGestureRecognizerStateBegan && self.onLongPress) {
        self.onLongPress();
    }
}
@end

// 3. App Grid Cell (3-col / 4-col)
@interface LCSGAppGridCell : UICollectionViewCell
@property (nonatomic, strong) UIImageView *iconView;
@property (nonatomic, strong) UILabel *nameLabel;
@property (nonatomic, strong) UILabel *versionLabel;
@property (nonatomic, copy) NSString *currentIconURL;
@property (nonatomic, strong) NSLayoutConstraint *iconTopConstraint;   // [PATCH] 玻璃风格时图标下移留白
@property (nonatomic, strong) NSLayoutConstraint *iconWidthNormal;     // [PATCH] 普通风格图标宽度
@property (nonatomic, strong) NSLayoutConstraint *iconWidthGlass;      // [PATCH] 玻璃风格图标宽度（卡片内更小）
- (void)configureWithApp:(LCSGAppItem *)app;
@end

@implementation LCSGAppGridCell
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        _iconView = [[UIImageView alloc] init];
        _iconView.contentMode = UIViewContentModeScaleAspectFill;
        _iconView.layer.cornerRadius = 16;
        _iconView.layer.masksToBounds = YES;
        _iconView.backgroundColor = [UIColor secondarySystemBackgroundColor];
        _iconView.layer.borderWidth = 0.5;
        _iconView.layer.borderColor = [[UIColor separatorColor] colorWithAlphaComponent:0.3].CGColor;
        _iconView.translatesAutoresizingMaskIntoConstraints = NO;

        _nameLabel = [[UILabel alloc] init];
        _nameLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
        _nameLabel.textColor = [UIColor labelColor];
        _nameLabel.textAlignment = NSTextAlignmentCenter;
        _nameLabel.numberOfLines = 1;
        _nameLabel.translatesAutoresizingMaskIntoConstraints = NO;

        _versionLabel = [[UILabel alloc] init];
        _versionLabel.font = [UIFont systemFontOfSize:10];
        _versionLabel.textColor = [UIColor secondaryLabelColor];
        _versionLabel.textAlignment = NSTextAlignmentCenter;
        _versionLabel.numberOfLines = 1;
        _versionLabel.translatesAutoresizingMaskIntoConstraints = NO;

        [self.contentView addSubview:_iconView];
        [self.contentView addSubview:_nameLabel];
        [self.contentView addSubview:_versionLabel];

        // [PATCH] 玻璃卡片风格：图标顶部留白与宽度两套约束，configure 时按开关切换
        _iconTopConstraint = [_iconView.topAnchor constraintEqualToAnchor:self.contentView.topAnchor constant:4];
        _iconWidthNormal = [_iconView.widthAnchor constraintEqualToAnchor:self.contentView.widthAnchor multiplier:0.78];
        _iconWidthGlass = [_iconView.widthAnchor constraintEqualToAnchor:self.contentView.widthAnchor multiplier:0.60];

        [NSLayoutConstraint activateConstraints:@[
            _iconTopConstraint,
            [_iconView.centerXAnchor constraintEqualToAnchor:self.contentView.centerXAnchor],
            _iconWidthNormal,
            [_iconView.heightAnchor constraintEqualToAnchor:_iconView.widthAnchor],

            [_nameLabel.topAnchor constraintEqualToAnchor:_iconView.bottomAnchor constant:5],
            [_nameLabel.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:4],
            [_nameLabel.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-4],

            [_versionLabel.topAnchor constraintEqualToAnchor:_nameLabel.bottomAnchor constant:1],
            [_versionLabel.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:4],
            [_versionLabel.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-4]
        ]];
    }
    return self;
}

- (void)configureWithApp:(LCSGAppItem *)app {
    _nameLabel.text = app.name;
    _versionLabel.text = app.version.length > 0 ? [NSString stringWithFormat:@"v%@", app.version] : app.sourceName;

    self.currentIconURL = app.iconURL;
    _iconView.image = [UIImage systemImageNamed:@"app.fill"];
    _iconView.tintColor = LCSGColorFromHex(app.tintColorHex) ?: [UIColor systemGray3Color];

    // [PATCH] 玻璃卡片风格：先用 tintColor（没有则中性灰）铺卡片底，图标到了再按主色染色
    [self applyGlassStyleWithBaseColor:LCSGColorFromHex(app.tintColorHex)];

    if (app.iconURL.length > 0) {
        NSString *targetURL = app.iconURL;
        __weak typeof(self) weakSelf = self;
        [[LCSGImageLoader shared] loadImageURL:targetURL completion:^(UIImage *image, NSString *u) {
            if (image && [weakSelf.currentIconURL isEqualToString:u]) {
                weakSelf.iconView.image = image;
                // [PATCH] 图标主色染色（有 tintColor 时以 tint 为准；取色后台+缓存）
                if (!LCSGColorFromHex(app.tintColorHex)) {
                    LCSGDominantColorForImage(image, u, ^(UIColor *color) {
                        if ([weakSelf.currentIconURL isEqualToString:u]) {
                            [weakSelf applyGlassStyleWithBaseColor:color];
                        }
                    });
                }
            }
        }];
    }
}

// [PATCH] 玻璃卡片风格（App 网格）：圆角卡片 + 主色低透明染色 + 细描边，图标居中偏上、名字在卡内下方；
// 关掉时恢复无卡片原样（图标放大、底色透明、无描边）
- (void)applyGlassStyleWithBaseColor:(UIColor *)base {
    if (LCSGGlassStyleEnabled()) {
        self.contentView.backgroundColor = LCSGGlassBackgroundColor(base, self.traitCollection);
        self.contentView.layer.cornerRadius = 22;
        self.contentView.layer.masksToBounds = YES;
        self.contentView.layer.borderWidth = 0.5;
        self.contentView.layer.borderColor = LCSGGlassBorderColor(self.traitCollection);
        _iconTopConstraint.constant = 14;
        _iconWidthNormal.active = NO;
        _iconWidthGlass.active = YES;
        _nameLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    } else {
        self.contentView.backgroundColor = [UIColor clearColor];
        self.contentView.layer.cornerRadius = 0;
        self.contentView.layer.borderWidth = 0;
        self.contentView.layer.borderColor = nil;
        _iconTopConstraint.constant = 4;
        _iconWidthGlass.active = NO;
        _iconWidthNormal.active = YES;
        _nameLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
    }
}
@end

// 4. App Horizontal Card Cell
@interface LCSGAppCardCell : UICollectionViewCell
@property (nonatomic, strong) UIImageView *iconView;
@property (nonatomic, strong) UILabel *nameLabel;
@property (nonatomic, strong) UILabel *metaLabel;
@property (nonatomic, strong) UILabel *descLabel;
@property (nonatomic, strong) UIButton *installButton;
@property (nonatomic, copy) NSString *currentIconURL;
@property (nonatomic, copy) void (^onInstallTap)(void);
- (void)configureWithApp:(LCSGAppItem *)app;
@end

@implementation LCSGAppCardCell
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.contentView.backgroundColor = [UIColor secondarySystemBackgroundColor];
        self.contentView.layer.cornerRadius = 18;
        self.contentView.layer.masksToBounds = YES;

        _iconView = [[UIImageView alloc] init];
        _iconView.contentMode = UIViewContentModeScaleAspectFill;
        _iconView.layer.cornerRadius = 13;
        _iconView.layer.masksToBounds = YES;
        _iconView.backgroundColor = [UIColor tertiarySystemFillColor];
        _iconView.translatesAutoresizingMaskIntoConstraints = NO;

        _nameLabel = [[UILabel alloc] init];
        _nameLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightBold];
        _nameLabel.textColor = [UIColor labelColor];
        _nameLabel.translatesAutoresizingMaskIntoConstraints = NO;

        _metaLabel = [[UILabel alloc] init];
        _metaLabel.font = [UIFont systemFontOfSize:11];
        _metaLabel.textColor = [UIColor secondaryLabelColor];
        _metaLabel.translatesAutoresizingMaskIntoConstraints = NO;

        _descLabel = [[UILabel alloc] init];
        _descLabel.font = [UIFont systemFontOfSize:12];
        _descLabel.textColor = [UIColor secondaryLabelColor];
        _descLabel.numberOfLines = 1;
        _descLabel.translatesAutoresizingMaskIntoConstraints = NO;

        _installButton = [UIButton buttonWithType:UIButtonTypeSystem];
        [_installButton setTitle:@"安装" forState:UIControlStateNormal];
        _installButton.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightBold];
        [_installButton setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        _installButton.backgroundColor = [UIColor systemBlueColor];
        _installButton.layer.cornerRadius = 15;
        _installButton.translatesAutoresizingMaskIntoConstraints = NO;
        [_installButton addTarget:self action:@selector(handleInstallTap) forControlEvents:UIControlEventTouchUpInside];

        [self.contentView addSubview:_iconView];
        [self.contentView addSubview:_nameLabel];
        [self.contentView addSubview:_metaLabel];
        [self.contentView addSubview:_descLabel];
        [self.contentView addSubview:_installButton];

        [NSLayoutConstraint activateConstraints:@[
            [_iconView.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:12],
            [_iconView.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],
            [_iconView.widthAnchor constraintEqualToConstant:52],
            [_iconView.heightAnchor constraintEqualToConstant:52],

            [_installButton.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-12],
            [_installButton.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],
            [_installButton.widthAnchor constraintEqualToConstant:62],
            [_installButton.heightAnchor constraintEqualToConstant:30],

            [_nameLabel.leadingAnchor constraintEqualToAnchor:_iconView.trailingAnchor constant:10],
            [_nameLabel.trailingAnchor constraintEqualToAnchor:_installButton.leadingAnchor constant:-8],
            [_nameLabel.topAnchor constraintEqualToAnchor:self.contentView.topAnchor constant:12],

            [_metaLabel.leadingAnchor constraintEqualToAnchor:_nameLabel.leadingAnchor],
            [_metaLabel.trailingAnchor constraintEqualToAnchor:_nameLabel.trailingAnchor],
            [_metaLabel.topAnchor constraintEqualToAnchor:_nameLabel.bottomAnchor constant:2],

            [_descLabel.leadingAnchor constraintEqualToAnchor:_nameLabel.leadingAnchor],
            [_descLabel.trailingAnchor constraintEqualToAnchor:_nameLabel.trailingAnchor],
            [_descLabel.topAnchor constraintEqualToAnchor:_metaLabel.bottomAnchor constant:2]
        ]];
    }
    return self;
}

- (void)handleInstallTap {
    if (self.onInstallTap) self.onInstallTap();
}

- (void)configureWithApp:(LCSGAppItem *)app {
    _nameLabel.text = app.name;
    NSMutableArray *parts = [NSMutableArray array];
    if (app.version.length > 0) [parts addObject:app.version];
    if (app.size > 0) [parts addObject:LCSGFormatByteSize(app.size)];
    if (app.bundleIdentifier.length > 0) [parts addObject:app.bundleIdentifier];
    _metaLabel.text = [parts componentsJoinedByString:@" · "];
    _descLabel.text = app.subtitle.length > 0 ? app.subtitle : (app.localizedDescription.length > 0 ? app.localizedDescription : app.sourceName);

    UIColor *accent = LCSGColorFromHex(app.tintColorHex);
    _installButton.backgroundColor = accent ?: [UIColor systemBlueColor];
    // [PATCH] 玻璃卡片风格：横排卡片同步染色 + 细描边；关掉恢复原样
    if (LCSGGlassStyleEnabled()) {
        self.contentView.backgroundColor = LCSGGlassBackgroundColor(accent, self.traitCollection);
        self.contentView.layer.cornerRadius = 20;
        self.contentView.layer.borderWidth = 0.5;
        self.contentView.layer.borderColor = LCSGGlassBorderColor(self.traitCollection);
    } else {
        self.contentView.backgroundColor = accent ? [accent colorWithAlphaComponent:0.12] : [UIColor secondarySystemBackgroundColor];
        self.contentView.layer.cornerRadius = 18;
        self.contentView.layer.borderWidth = 0;
        self.contentView.layer.borderColor = nil;
    }

    self.currentIconURL = app.iconURL;
    _iconView.image = [UIImage systemImageNamed:@"app.fill"];
    _iconView.tintColor = accent ?: [UIColor systemGray3Color];

    if (app.iconURL.length > 0) {
        NSString *targetURL = app.iconURL;
        __weak typeof(self) weakSelf = self;
        [[LCSGImageLoader shared] loadImageURL:targetURL completion:^(UIImage *image, NSString *u) {
            if (image && [weakSelf.currentIconURL isEqualToString:u]) {
                weakSelf.iconView.image = image;
                // [PATCH] 玻璃卡片风格：无 tintColor 时按图标主色染色
                if (!accent && LCSGGlassStyleEnabled()) {
                    LCSGDominantColorForImage(image, u, ^(UIColor *color) {
                        if ([weakSelf.currentIconURL isEqualToString:u] && color) {
                            weakSelf.contentView.backgroundColor = LCSGGlassBackgroundColor(color, weakSelf.traitCollection);
                        }
                    });
                }
            }
        }];
    }
}
@end

#pragma mark - App Detail & Version Picker Sheet

@interface LCSGAppDetailViewController : UIViewController
@property (nonatomic, strong) LCSGAppItem *app;
@end

@implementation LCSGAppDetailViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor systemBackgroundColor];

    UIScrollView *scroll = [[UIScrollView alloc] init];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:scroll];

    UIStackView *stack = [[UIStackView alloc] init];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 14;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [scroll addSubview:stack];

    [NSLayoutConstraint activateConstraints:@[
        [scroll.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor],
        [scroll.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],

        [stack.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor constant:20],
        [stack.leadingAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.leadingAnchor constant:20],
        [stack.trailingAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.trailingAnchor constant:-20],
        [stack.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor constant:-30]
    ]];

    // Header Row
    UIStackView *header = [[UIStackView alloc] init];
    header.axis = UILayoutConstraintAxisHorizontal;
    header.spacing = 14;
    header.alignment = UIStackViewAlignmentCenter;

    UIImageView *iconView = [[UIImageView alloc] init];
    iconView.contentMode = UIViewContentModeScaleAspectFill;
    iconView.layer.cornerRadius = 16;
    iconView.layer.masksToBounds = YES;
    iconView.backgroundColor = [UIColor secondarySystemBackgroundColor];
    iconView.image = [UIImage systemImageNamed:@"app.fill"];
    iconView.translatesAutoresizingMaskIntoConstraints = NO;
    [iconView.widthAnchor constraintEqualToConstant:68].active = YES;
    [iconView.heightAnchor constraintEqualToConstant:68].active = YES;
    if (self.app.iconURL.length > 0) {
        [[LCSGImageLoader shared] loadImageURL:self.app.iconURL completion:^(UIImage *image, NSString *u) {
            if (image) iconView.image = image;
        }];
    }

    UIStackView *titleCol = [[UIStackView alloc] init];
    titleCol.axis = UILayoutConstraintAxisVertical;
    titleCol.spacing = 4;

    UILabel *nameLbl = [[UILabel alloc] init];
    nameLbl.text = self.app.name;
    nameLbl.font = [UIFont systemFontOfSize:20 weight:UIFontWeightBold];
    nameLbl.numberOfLines = 2;

    UILabel *subLbl = [[UILabel alloc] init];
    subLbl.text = [NSString stringWithFormat:@"%@ · %@", self.app.developerName.length > 0 ? self.app.developerName : self.app.sourceName, self.app.bundleIdentifier];
    subLbl.font = [UIFont systemFontOfSize:12];
    subLbl.textColor = [UIColor secondaryLabelColor];
    subLbl.numberOfLines = 2;

    [titleCol addArrangedSubview:nameLbl];
    [titleCol addArrangedSubview:subLbl];

    [header addArrangedSubview:iconView];
    [header addArrangedSubview:titleCol];
    [stack addArrangedSubview:header];

    // Primary Install Button + Copy Link Button
    UIStackView *btnRow = [[UIStackView alloc] init];
    btnRow.axis = UILayoutConstraintAxisHorizontal;
    btnRow.spacing = 10;
    btnRow.distribution = UIStackViewDistributionFillEqually;

    UIButton *installBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    NSString *btnTitle = self.app.version.length > 0 ? [NSString stringWithFormat:@"安装 v%@", self.app.version] : @"立即安装";
    [installBtn setTitle:btnTitle forState:UIControlStateNormal];
    [installBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    installBtn.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightBold];
    installBtn.backgroundColor = LCSGColorFromHex(self.app.tintColorHex) ?: [UIColor systemBlueColor];
    installBtn.layer.cornerRadius = 12;
    [installBtn.heightAnchor constraintEqualToConstant:44].active = YES;
    [installBtn addTarget:self action:@selector(tapInstallLatest) forControlEvents:UIControlEventTouchUpInside];

    UIButton *copyBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [copyBtn setTitle:@"复制 IPA 直链" forState:UIControlStateNormal];
    copyBtn.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    copyBtn.backgroundColor = [UIColor secondarySystemBackgroundColor];
    copyBtn.layer.cornerRadius = 12;
    [copyBtn.heightAnchor constraintEqualToConstant:44].active = YES;
    [copyBtn addTarget:self action:@selector(tapCopyURL) forControlEvents:UIControlEventTouchUpInside];

    [btnRow addArrangedSubview:installBtn];
    [btnRow addArrangedSubview:copyBtn];
    [stack addArrangedSubview:btnRow];

    // Description
    NSString *descText = self.app.localizedDescription.length > 0 ? self.app.localizedDescription : self.app.subtitle;
    if (descText.length > 0) {
        UILabel *descTitle = [[UILabel alloc] init];
        descTitle.text = @"应用简介";
        descTitle.font = [UIFont systemFontOfSize:15 weight:UIFontWeightBold];
        [stack addArrangedSubview:descTitle];

        UILabel *descLbl = [[UILabel alloc] init];
        descLbl.text = descText;
        descLbl.font = [UIFont systemFontOfSize:14];
        descLbl.textColor = [UIColor secondaryLabelColor];
        descLbl.numberOfLines = 0;
        [stack addArrangedSubview:descLbl];
    }

    // Version History
    if (self.app.versions.count > 0) {
        UILabel *verTitle = [[UILabel alloc] init];
        verTitle.text = [NSString stringWithFormat:@"可用版本 (%lu)", (unsigned long)self.app.versions.count];
        verTitle.font = [UIFont systemFontOfSize:15 weight:UIFontWeightBold];
        [stack addArrangedSubview:verTitle];

        NSUInteger maxShow = MIN(self.app.versions.count, (NSUInteger)30);
        for (NSUInteger i = 0; i < maxShow; i++) {
            LCSGAppVersion *v = self.app.versions[i];
            UIView *row = [[UIView alloc] init];
            row.backgroundColor = [UIColor secondarySystemBackgroundColor];
            row.layer.cornerRadius = 12;
            row.translatesAutoresizingMaskIntoConstraints = NO;

            UILabel *vLbl = [[UILabel alloc] init];
            NSString *sizeStr = LCSGFormatByteSize(v.size);
            NSString *dateShort = v.date.length >= 10 ? [v.date substringToIndex:10] : (v.date ?: @"");
            vLbl.text = [NSString stringWithFormat:@"v%@  %@  %@", v.version ?: @"?", dateShort, sizeStr];
            vLbl.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
            vLbl.translatesAutoresizingMaskIntoConstraints = NO;

            UIButton *vBtn = [UIButton buttonWithType:UIButtonTypeSystem];
            [vBtn setTitle:@"安装" forState:UIControlStateNormal];
            vBtn.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightBold];
            vBtn.tag = (NSInteger)i;
            [vBtn addTarget:self action:@selector(tapInstallVersion:) forControlEvents:UIControlEventTouchUpInside];
            vBtn.translatesAutoresizingMaskIntoConstraints = NO;

            [row addSubview:vLbl];
            [row addSubview:vBtn];
            [NSLayoutConstraint activateConstraints:@[
                [row.heightAnchor constraintEqualToConstant:44],
                [vLbl.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:12],
                [vLbl.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
                [vBtn.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-12],
                [vBtn.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
                [vLbl.trailingAnchor constraintLessThanOrEqualToAnchor:vBtn.leadingAnchor constant:-8]
            ]];
            [stack addArrangedSubview:row];
        }
    }
}

- (void)tapInstallLatest {
    [self dismissViewControllerAnimated:YES completion:^{
        [[LCSGSourceManager shared] installAppWithDownloadURL:self.app.downloadURL fromVC:nil];
    }];
}

- (void)tapInstallVersion:(UIButton *)sender {
    NSInteger idx = sender.tag;
    if (idx >= 0 && (NSUInteger)idx < self.app.versions.count) {
        NSString *dl = self.app.versions[(NSUInteger)idx].downloadURL;
        [self dismissViewControllerAnimated:YES completion:^{
            [[LCSGSourceManager shared] installAppWithDownloadURL:dl fromVC:nil];
        }];
    }
}

- (void)tapCopyURL {
    [UIPasteboard generalPasteboard].string = self.app.downloadURL ?: @"";
    UIAlertController *ok = [UIAlertController alertControllerWithTitle:@"已复制" message:self.app.downloadURL preferredStyle:UIAlertControllerStyleAlert];
    [ok addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:ok animated:YES completion:nil];
}

@end

#pragma mark - Main Overlay Controller

@interface LCSGOverlayViewController : UIViewController <UICollectionViewDataSource, UICollectionViewDelegateFlowLayout, UISearchBarDelegate, UIImagePickerControllerDelegate, UINavigationControllerDelegate, UIDocumentPickerDelegate> // [PATCH] 改背景选图/导入
@property (nonatomic, assign) LCSGNavMode navMode;
@property (nonatomic, assign) LCSGLayoutMode layoutMode;
@property (nonatomic, assign) LCSGSortMode sortMode;
@property (nonatomic, assign) NSInteger selectedPillIndex;     // Mode A: 0 = All, 1..N = Repo[i-1]
@property (nonatomic, strong, nullable) LCSGSourceRepo *activeRepo; // Mode B Level 2
@property (nonatomic, copy) NSString *searchQuery;

@property (nonatomic, strong) UIImageView *backgroundImageView; // [PATCH] 改背景：背景图
@property (nonatomic, strong) UIView *backgroundDimView;        // [PATCH] 改背景：压暗层，保证玻璃卡片/文字可读
@property (nonatomic, strong) CAGradientLayer *backgroundGradientLayer; // [PATCH] 改背景：预置渐变
@property (nonatomic, strong) UIView *topBar;
@property (nonatomic, strong) UIButton *backButton;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UIButton *refreshButton;
@property (nonatomic, strong) UIButton *modeButton;
@property (nonatomic, strong) UIButton *settingsButton;
@property (nonatomic, strong) UISearchBar *searchBar;
@property (nonatomic, strong) UICollectionView *pillCollectionView;
@property (nonatomic, strong) NSLayoutConstraint *pillHeightConstraint;
@property (nonatomic, strong) UICollectionView *mainCollectionView;
@property (nonatomic, strong) UILabel *emptyLabel;
@property (nonatomic, strong) UIRefreshControl *refreshControl;

@property (nonatomic, strong) NSArray<LCSGAppItem *> *displayedApps;
// [PATCH] 源自由排序拖动状态
@property (nonatomic, assign) BOOL isDraggingSource;
@property (nonatomic, assign) BOOL sourceDragMoved;
@property (nonatomic, assign) CGPoint sourceDragStartPoint;
@property (nonatomic, strong, nullable) LCSGSourceRepo *sourceDragRepo;
@property (nonatomic, weak, nullable) UICollectionView *sourceDragCollectionView;

// [PATCH] 删除自定义源
- (void)presentDeleteSourceSheetForRepo:(LCSGSourceRepo *)repo fromView:(UIView *)sourceView;
- (void)presentDeleteSourceConfirmationForURL:(NSString *)urlString displayName:(NSString *)displayName;
- (void)deleteCustomSourceURL:(NSString *)urlString;
- (void)presentDeleteCustomSourcePicker;
// [PATCH] 源自由排序：统一长按手势（拖动排序 / 原地长按删除）
- (void)handleSourceLongPress:(UILongPressGestureRecognizer *)gr;
@end

@implementation LCSGOverlayViewController

- (instancetype)init {
    self = [super init];
    if (self) {
        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        _navMode = [ud integerForKey:kLCSGNavModeKey];
        _layoutMode = [ud integerForKey:kLCSGLayoutModeKey];
        _sortMode = [ud integerForKey:kLCSGSortModeKey];
        _selectedPillIndex = 0;
        _searchQuery = @"";
        _displayedApps = @[];
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor systemBackgroundColor];

    [self setupUI];
    [self applyCustomBackground]; // [PATCH] 改背景：启动时恢复上次背景
    [self reloadSourcesForce:NO];
}

// [PATCH] 改背景：渐变层跟随尺寸
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    _backgroundGradientLayer.frame = self.view.bounds;
}

// [PATCH] 改背景：按保存的模式应用背景（默认/图片/预置渐变）
- (void)applyCustomBackground {
    NSInteger mode = [[NSUserDefaults standardUserDefaults] integerForKey:kLCSGBackgroundModeKey];
    if (mode == 1) {
        UIImage *img = [UIImage imageWithContentsOfFile:LCSGBackgroundImagePath()];
        if (img) {
            _backgroundImageView.image = img;
            _backgroundImageView.hidden = NO;
            _backgroundGradientLayer.hidden = YES;
            _backgroundDimView.hidden = NO;
            _backgroundDimView.backgroundColor = [UIColor colorWithWhite:0 alpha:0.35];
            return;
        }
        mode = 0; // 图片文件丢了就回默认
    }
    if (mode == 2) {
        NSArray *presets = LCSGBackgroundPresets();
        NSInteger idx = [[NSUserDefaults standardUserDefaults] integerForKey:kLCSGBackgroundPresetKey];
        if (idx < 0 || idx >= (NSInteger)presets.count) idx = 0;
        NSDictionary *preset = presets[(NSUInteger)idx];
        _backgroundGradientLayer.colors = @[(id)LCSGColorFromRGBNumber(preset[@"top"]).CGColor,
                                            (id)LCSGColorFromRGBNumber(preset[@"bottom"]).CGColor];
        _backgroundGradientLayer.hidden = NO;
        _backgroundImageView.hidden = YES;
        _backgroundDimView.hidden = YES;
        return;
    }
    _backgroundImageView.hidden = YES;
    _backgroundGradientLayer.hidden = YES;
    _backgroundDimView.hidden = YES;
    self.view.backgroundColor = [UIColor systemBackgroundColor];
}

// [PATCH] 改背景：保存选中的图片（缩放后存 JPEG）并应用
- (void)saveBackgroundImage:(UIImage *)image {
    if (!image) return;
    CGFloat maxDim = 1600.0;
    CGFloat scale = MIN(1.0, maxDim / MAX(image.size.width, image.size.height));
    UIImage *toSave = image;
    if (scale < 1.0) {
        CGSize newSize = CGSizeMake(image.size.width * scale, image.size.height * scale);
        UIGraphicsBeginImageContextWithOptions(newSize, YES, 1.0);
        [image drawInRect:CGRectMake(0, 0, newSize.width, newSize.height)];
        toSave = UIGraphicsGetImageFromCurrentImageContext();
        UIGraphicsEndImageContext();
    }
    NSData *data = UIImageJPEGRepresentation(toSave, 0.85);
    if ([data writeToFile:LCSGBackgroundImagePath() atomically:YES]) {
        [[NSUserDefaults standardUserDefaults] setInteger:1 forKey:kLCSGBackgroundModeKey];
        [self applyCustomBackground];
        LCSGLog(@"[PATCH] Background image saved (%lu bytes)", (unsigned long)data.length);
    }
}

// [PATCH] 改背景：相册选图（UIImagePickerController，UIKit 自带，无需额外 framework）
- (void)presentBackgroundPhotoPicker {
    if (![UIImagePickerController isSourceTypeAvailable:UIImagePickerControllerSourceTypePhotoLibrary]) {
        [self presentBackgroundFilePicker];
        return;
    }
    UIImagePickerController *picker = [[UIImagePickerController alloc] init];
    picker.sourceType = UIImagePickerControllerSourceTypePhotoLibrary;
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)imagePickerController:(UIImagePickerController *)picker didFinishPickingMediaWithInfo:(NSDictionary<UIImagePickerControllerInfoKey, id> *)info {
    UIImage *img = info[UIImagePickerControllerOriginalImage];
    [picker dismissViewControllerAnimated:YES completion:^{
        [self saveBackgroundImage:img];
    }];
}

- (void)imagePickerControllerDidCancel:(UIImagePickerController *)picker {
    [picker dismissViewControllerAnimated:YES completion:nil];
}

// [PATCH] 改背景：从文件导入图片（相册不可用时的退路）
- (void)presentBackgroundFilePicker {
    UIDocumentPickerViewController *picker =
        [[UIDocumentPickerViewController alloc] initWithDocumentTypes:@[@"public.image"]
                                                               inMode:UIDocumentPickerModeImport];
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *url = urls.firstObject;
    if (!url) return;
    BOOL scoped = [url startAccessingSecurityScopedResource];
    NSData *data = [NSData dataWithContentsOfURL:url];
    if (scoped) [url stopAccessingSecurityScopedResource];
    UIImage *img = data ? [UIImage imageWithData:data] : nil;
    [self saveBackgroundImage:img];
}

// [PATCH] 改背景：设置子菜单（相册/文件/预置渐变/恢复默认）
- (void)presentBackgroundSettings {
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"改背景"
                                                                   message:@"图片背景下玻璃卡片半透明效果最佳"
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    [sheet addAction:[UIAlertAction actionWithTitle:@"从相册选图" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        [weakSelf presentBackgroundPhotoPicker];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"从文件导入图片" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        [weakSelf presentBackgroundFilePicker];
    }]];
    NSArray *presets = LCSGBackgroundPresets();
    NSInteger curMode = [[NSUserDefaults standardUserDefaults] integerForKey:kLCSGBackgroundModeKey];
    NSInteger curPreset = [[NSUserDefaults standardUserDefaults] integerForKey:kLCSGBackgroundPresetKey];
    for (NSUInteger i = 0; i < presets.count; i++) {
        NSString *name = presets[i][@"name"];
        NSString *title = (curMode == 2 && curPreset == (NSInteger)i)
            ? [NSString stringWithFormat:@"✓ 预置渐变：%@", name]
            : [NSString stringWithFormat:@"预置渐变：%@", name];
        [sheet addAction:[UIAlertAction actionWithTitle:title style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
            [ud setInteger:2 forKey:kLCSGBackgroundModeKey];
            [ud setInteger:(NSInteger)i forKey:kLCSGBackgroundPresetKey];
            [weakSelf applyCustomBackground];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"恢复默认背景" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
        [[NSUserDefaults standardUserDefaults] setInteger:0 forKey:kLCSGBackgroundModeKey];
        [[NSFileManager defaultManager] removeItemAtPath:LCSGBackgroundImagePath() error:nil];
        [weakSelf applyCustomBackground];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = _settingsButton;
    sheet.popoverPresentationController.sourceRect = _settingsButton.bounds;
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)setupUI {
    // [PATCH] 改背景：背景图/渐变/压暗层垫在最底下，玻璃卡片半透明透出背景
    _backgroundImageView = [[UIImageView alloc] init];
    _backgroundImageView.contentMode = UIViewContentModeScaleAspectFill;
    _backgroundImageView.clipsToBounds = YES;
    _backgroundImageView.hidden = YES;
    _backgroundImageView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_backgroundImageView];

    _backgroundGradientLayer = [CAGradientLayer layer];
    _backgroundGradientLayer.startPoint = CGPointMake(0, 0);
    _backgroundGradientLayer.endPoint = CGPointMake(0, 1);
    _backgroundGradientLayer.hidden = YES;
    [self.view.layer insertSublayer:_backgroundGradientLayer atIndex:0];

    _backgroundDimView = [[UIView alloc] init];
    _backgroundDimView.hidden = YES;
    _backgroundDimView.userInteractionEnabled = NO;
    _backgroundDimView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_backgroundDimView];

    [NSLayoutConstraint activateConstraints:@[
        [_backgroundImageView.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [_backgroundImageView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [_backgroundImageView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [_backgroundImageView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [_backgroundDimView.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [_backgroundDimView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [_backgroundDimView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [_backgroundDimView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor]
    ]];

    // Top Header Bar
    _topBar = [[UIView alloc] init];
    _topBar.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_topBar];

    _backButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_backButton setImage:[UIImage systemImageNamed:@"chevron.left"] forState:UIControlStateNormal];
    [_backButton setTitle:@" 源" forState:UIControlStateNormal];
    _backButton.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    [_backButton addTarget:self action:@selector(tapBack) forControlEvents:UIControlEventTouchUpInside];
    _backButton.hidden = YES;
    _backButton.translatesAutoresizingMaskIntoConstraints = NO;

    _titleLabel = [[UILabel alloc] init];
    _titleLabel.text = @"源 · 全部 IPA";
    _titleLabel.font = [UIFont systemFontOfSize:20 weight:UIFontWeightBold];
    _titleLabel.textColor = [UIColor labelColor];
    _titleLabel.translatesAutoresizingMaskIntoConstraints = NO;

    _refreshButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_refreshButton setImage:[UIImage systemImageNamed:@"arrow.clockwise"] forState:UIControlStateNormal];
    [_refreshButton addTarget:self action:@selector(tapRefresh) forControlEvents:UIControlEventTouchUpInside];
    _refreshButton.translatesAutoresizingMaskIntoConstraints = NO;

    _modeButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_modeButton setImage:[UIImage systemImageNamed:@"square.grid.2x2"] forState:UIControlStateNormal];
    [_modeButton addTarget:self action:@selector(tapCycleLayout) forControlEvents:UIControlEventTouchUpInside];
    _modeButton.translatesAutoresizingMaskIntoConstraints = NO;

    _settingsButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_settingsButton setImage:[UIImage systemImageNamed:@"slider.horizontal.3"] forState:UIControlStateNormal];
    [_settingsButton addTarget:self action:@selector(tapSettings) forControlEvents:UIControlEventTouchUpInside];
    _settingsButton.translatesAutoresizingMaskIntoConstraints = NO;

    [_topBar addSubview:_backButton];
    [_topBar addSubview:_titleLabel];
    [_topBar addSubview:_refreshButton];
    [_topBar addSubview:_modeButton];
    [_topBar addSubview:_settingsButton];

    // Search Bar
    _searchBar = [[UISearchBar alloc] init];
    _searchBar.placeholder = @"搜索全部源中的 IPA 名称 / Bundle ID";
    _searchBar.searchBarStyle = UISearchBarStyleMinimal;
    _searchBar.delegate = self;
    _searchBar.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_searchBar];

    // Top Source Pills (Mode A)
    UICollectionViewFlowLayout *pillLayout = [[UICollectionViewFlowLayout alloc] init];
    pillLayout.scrollDirection = UICollectionViewScrollDirectionHorizontal;
    pillLayout.minimumInteritemSpacing = 8;
    pillLayout.sectionInset = UIEdgeInsetsMake(0, 14, 0, 14);

    _pillCollectionView = [[UICollectionView alloc] initWithFrame:CGRectZero collectionViewLayout:pillLayout];
    _pillCollectionView.backgroundColor = [UIColor clearColor];
    _pillCollectionView.showsHorizontalScrollIndicator = NO;
    _pillCollectionView.dataSource = self;
    _pillCollectionView.delegate = self;
    [_pillCollectionView registerClass:[LCSGPillCell class] forCellWithReuseIdentifier:@"PillCell"];
    _pillCollectionView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_pillCollectionView];

    // Main Collection View
    UICollectionViewFlowLayout *mainLayout = [[UICollectionViewFlowLayout alloc] init];
    mainLayout.scrollDirection = UICollectionViewScrollDirectionVertical;
    mainLayout.minimumInteritemSpacing = 10;
    mainLayout.minimumLineSpacing = 12;
    mainLayout.sectionInset = UIEdgeInsetsMake(10, 14, 110, 14);

    _mainCollectionView = [[UICollectionView alloc] initWithFrame:CGRectZero collectionViewLayout:mainLayout];
    _mainCollectionView.backgroundColor = [UIColor clearColor];
    _mainCollectionView.alwaysBounceVertical = YES;
    _mainCollectionView.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    _mainCollectionView.dataSource = self;
    _mainCollectionView.delegate = self;
    [_mainCollectionView registerClass:[LCSGSourceCardCell class] forCellWithReuseIdentifier:@"SourceCardCell"];
    [_mainCollectionView registerClass:[LCSGAppGridCell class] forCellWithReuseIdentifier:@"AppGridCell"];
    [_mainCollectionView registerClass:[LCSGAppCardCell class] forCellWithReuseIdentifier:@"AppCardCell"];
    _mainCollectionView.translatesAutoresizingMaskIntoConstraints = NO;

    // [PATCH] 源自由排序：长按拖动源卡片（方案 B）/ 源胶囊（方案 A）；原地长按不移动则仍走删除流程
    UILongPressGestureRecognizer *mainReorderPress = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(handleSourceLongPress:)];
    mainReorderPress.minimumPressDuration = 0.35;
    [_mainCollectionView addGestureRecognizer:mainReorderPress];
    UILongPressGestureRecognizer *pillReorderPress = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(handleSourceLongPress:)];
    pillReorderPress.minimumPressDuration = 0.35;
    [_pillCollectionView addGestureRecognizer:pillReorderPress];

    _refreshControl = [[UIRefreshControl alloc] init];
    [_refreshControl addTarget:self action:@selector(tapRefresh) forControlEvents:UIControlEventValueChanged];
    _mainCollectionView.refreshControl = _refreshControl;

    [self.view addSubview:_mainCollectionView];

    _emptyLabel = [[UILabel alloc] init];
    _emptyLabel.textAlignment = NSTextAlignmentCenter;
    _emptyLabel.numberOfLines = 0;
    _emptyLabel.font = [UIFont systemFontOfSize:14];
    _emptyLabel.textColor = [UIColor secondaryLabelColor];
    _emptyLabel.hidden = YES;
    _emptyLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_emptyLabel];

    _pillHeightConstraint = [_pillCollectionView.heightAnchor constraintEqualToConstant:40];

    [NSLayoutConstraint activateConstraints:@[
        [_topBar.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:4],
        [_topBar.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:14],
        [_topBar.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-14],
        [_topBar.heightAnchor constraintEqualToConstant:40],

        [_backButton.leadingAnchor constraintEqualToAnchor:_topBar.leadingAnchor],
        [_backButton.centerYAnchor constraintEqualToAnchor:_topBar.centerYAnchor],

        [_titleLabel.leadingAnchor constraintEqualToAnchor:_topBar.leadingAnchor constant:2],
        [_titleLabel.centerYAnchor constraintEqualToAnchor:_topBar.centerYAnchor],
        [_titleLabel.trailingAnchor constraintLessThanOrEqualToAnchor:_refreshButton.leadingAnchor constant:-8],

        [_settingsButton.trailingAnchor constraintEqualToAnchor:_topBar.trailingAnchor],
        [_settingsButton.centerYAnchor constraintEqualToAnchor:_topBar.centerYAnchor],
        [_settingsButton.widthAnchor constraintEqualToConstant:34],

        [_modeButton.trailingAnchor constraintEqualToAnchor:_settingsButton.leadingAnchor constant:-6],
        [_modeButton.centerYAnchor constraintEqualToAnchor:_topBar.centerYAnchor],
        [_modeButton.widthAnchor constraintEqualToConstant:34],

        [_refreshButton.trailingAnchor constraintEqualToAnchor:_modeButton.leadingAnchor constant:-6],
        [_refreshButton.centerYAnchor constraintEqualToAnchor:_topBar.centerYAnchor],
        [_refreshButton.widthAnchor constraintEqualToConstant:34],

        [_searchBar.topAnchor constraintEqualToAnchor:_topBar.bottomAnchor constant:2],
        [_searchBar.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:6],
        [_searchBar.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-6],
        [_searchBar.heightAnchor constraintEqualToConstant:44],

        [_pillCollectionView.topAnchor constraintEqualToAnchor:_searchBar.bottomAnchor constant:2],
        [_pillCollectionView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [_pillCollectionView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        _pillHeightConstraint,

        [_mainCollectionView.topAnchor constraintEqualToAnchor:_pillCollectionView.bottomAnchor constant:4],
        [_mainCollectionView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [_mainCollectionView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [_mainCollectionView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],

        [_emptyLabel.centerXAnchor constraintEqualToAnchor:_mainCollectionView.centerXAnchor],
        [_emptyLabel.centerYAnchor constraintEqualToAnchor:_mainCollectionView.centerYAnchor constant:-30],
        [_emptyLabel.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:32],
        [_emptyLabel.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-32]
    ]];

    [self updateChromeState];
}

- (BOOL)isShowingSourceList {
    return (self.navMode == LCSGNavModeTwoLevel && self.activeRepo == nil && self.searchQuery.length == 0);
}

- (void)updateChromeState {
    BOOL showPills = (self.navMode == LCSGNavModeFlat);
    _pillHeightConstraint.constant = showPills ? 40 : 0;
    _pillCollectionView.hidden = !showPills;

    BOOL showBack = (self.navMode == LCSGNavModeTwoLevel && self.activeRepo != nil);
    _backButton.hidden = !showBack;
    _titleLabel.hidden = showBack;

    NSString *layoutIcon = @"square.grid.2x2";
    if (self.layoutMode == LCSGLayoutModeGrid4) layoutIcon = @"square.grid.3x3";
    else if (self.layoutMode == LCSGLayoutModeCards) layoutIcon = @"list.bullet.rectangle";
    [_modeButton setImage:[UIImage systemImageNamed:layoutIcon] forState:UIControlStateNormal];

    if (showBack) {
        [_backButton setTitle:[NSString stringWithFormat:@" %@ (%lu)", self.activeRepo.name, (unsigned long)self.displayedApps.count] forState:UIControlStateNormal];
    } else if ([self isShowingSourceList]) {
        _titleLabel.text = [NSString stringWithFormat:@"订阅源 (%lu)", (unsigned long)[LCSGSourceManager shared].repos.count];
    } else {
        _titleLabel.text = [NSString stringWithFormat:@"源 · 共 %lu 个 IPA", (unsigned long)self.displayedApps.count];
    }
}

- (void)rebuildDisplayedApps {
    NSArray<LCSGSourceRepo *> *repos = [LCSGSourceManager shared].repos;
    NSMutableArray<LCSGAppItem *> *result = [NSMutableArray array];

    if (self.navMode == LCSGNavModeTwoLevel && self.activeRepo != nil) {
        [result addObjectsFromArray:self.activeRepo.apps ?: @[]];
    } else if (self.navMode == LCSGNavModeFlat) {
        if (self.selectedPillIndex <= 0 || (NSUInteger)(self.selectedPillIndex - 1) >= repos.count) {
            for (LCSGSourceRepo *r in repos) {
                [result addObjectsFromArray:r.apps ?: @[]];
            }
        } else {
            LCSGSourceRepo *r = repos[(NSUInteger)(self.selectedPillIndex - 1)];
            [result addObjectsFromArray:r.apps ?: @[]];
        }
    } else if (self.searchQuery.length > 0) {
        // Two-level mode with active search searches across ALL repos
        for (LCSGSourceRepo *r in repos) {
            [result addObjectsFromArray:r.apps ?: @[]];
        }
    }

    // Search Filter
    if (self.searchQuery.length > 0) {
        NSString *q = self.searchQuery.lowercaseString;
        NSMutableArray<LCSGAppItem *> *filtered = [NSMutableArray array];
        for (LCSGAppItem *app in result) {
            if ([app.name.lowercaseString containsString:q] ||
                [app.bundleIdentifier.lowercaseString containsString:q] ||
                [app.subtitle.lowercaseString containsString:q] ||
                [app.sourceName.lowercaseString containsString:q]) {
                [filtered addObject:app];
            }
        }
        result = filtered;
    }

    // Sort
    if (self.sortMode == LCSGSortModeNameAsc) {
        [result sortUsingComparator:^NSComparisonResult(LCSGAppItem *a, LCSGAppItem *b) {
            return [a.name localizedCaseInsensitiveCompare:b.name];
        }];
    } else if (self.sortMode == LCSGSortModeDateDesc) {
        [result sortUsingComparator:^NSComparisonResult(LCSGAppItem *a, LCSGAppItem *b) {
            NSString *da = a.versionDate ?: @"";
            NSString *db = b.versionDate ?: @"";
            return [db compare:da];
        }];
    }

    self.displayedApps = result;
    [self updateChromeState];

    if (repos.count == 0) {
        _emptyLabel.hidden = NO;
        _emptyLabel.text = @"未自动检测到订阅源\n\n点击右上角设置按钮可「手动导入源链接」\n或查看「诊断信息」";
    } else if (![self isShowingSourceList] && self.displayedApps.count == 0) {
        _emptyLabel.hidden = NO;
        _emptyLabel.text = self.searchQuery.length > 0 ? @"没有匹配的 IPA" : @"正在拉取订阅源或该源为空";
    } else {
        _emptyLabel.hidden = YES;
    }

    // [PATCH] 拖动排序中不 reload，避免源数据陆续加载回来时打断拖动；松手后会统一刷新
    if (!self.isDraggingSource) {
        [_pillCollectionView reloadData];
        [_mainCollectionView reloadData];
    }
}

- (void)reloadSourcesForce:(BOOL)force {
    __weak typeof(self) weakSelf = self;
    [[LCSGSourceManager shared] reloadAllSourcesForceNetwork:force onUpdate:^{
        [weakSelf.refreshControl endRefreshing];
        [weakSelf rebuildDisplayedApps];
    }];
}

#pragma mark - Actions

- (void)tapBack {
    self.activeRepo = nil;
    [self rebuildDisplayedApps];
}

- (void)tapRefresh {
    [self reloadSourcesForce:YES];
}

- (void)tapCycleLayout {
    self.layoutMode = (self.layoutMode + 1) % 3;
    [[NSUserDefaults standardUserDefaults] setInteger:self.layoutMode forKey:kLCSGLayoutModeKey];
    [self updateChromeState];
    [_mainCollectionView reloadData];
}

- (void)tapSettings {
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"源视图设置 (LCSourceGrid)"
                                                                   message:@"支持一级平铺与两级进入自由切换，全量展示无截断"
                                                            preferredStyle:UIAlertControllerStyleActionSheet];

    NSString *navA = (self.navMode == LCSGNavModeFlat) ? @"✓ 方案 A：顶部胶囊平铺（全部源 + 单源）" : @"方案 A：顶部胶囊平铺（全部源 + 单源）";
    NSString *navB = (self.navMode == LCSGNavModeTwoLevel) ? @"✓ 方案 B：两级进入（源卡片 -> 全部 IPA）" : @"方案 B：两级进入（源卡片 -> 全部 IPA）";

    [sheet addAction:[UIAlertAction actionWithTitle:navA style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        self.navMode = LCSGNavModeFlat;
        self.activeRepo = nil;
        [[NSUserDefaults standardUserDefaults] setInteger:self.navMode forKey:kLCSGNavModeKey];
        [self rebuildDisplayedApps];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:navB style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        self.navMode = LCSGNavModeTwoLevel;
        self.activeRepo = nil;
        [[NSUserDefaults standardUserDefaults] setInteger:self.navMode forKey:kLCSGNavModeKey];
        [self rebuildDisplayedApps];
    }]];

    NSString *sortTitle = @"排序：默认顺序";
    if (self.sortMode == LCSGSortModeDateDesc) sortTitle = @"排序：最近更新优先";
    else if (self.sortMode == LCSGSortModeNameAsc) sortTitle = @"排序：按名称 A-Z";
    [sheet addAction:[UIAlertAction actionWithTitle:[NSString stringWithFormat:@"切换%@", sortTitle] style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        self.sortMode = (self.sortMode + 1) % 3;
        [[NSUserDefaults standardUserDefaults] setInteger:self.sortMode forKey:kLCSGSortModeKey];
        [self rebuildDisplayedApps];
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:@"手动添加 / 导入源链接" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        [self presentAddSourceAlert];
    }]];

    // [PATCH] 玻璃卡片风格开关（默认开）
    BOOL glassOn = LCSGGlassStyleEnabled();
    [sheet addAction:[UIAlertAction actionWithTitle:(glassOn ? @"✓ 玻璃卡片风格（点按关闭）" : @"玻璃卡片风格（点按开启）")
                                              style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        [[NSUserDefaults standardUserDefaults] setBool:!glassOn forKey:kLCSGGlassStyleKey];
        [self.mainCollectionView.collectionViewLayout invalidateLayout];
        [self.mainCollectionView reloadData];
    }]];

    // [PATCH] 改背景入口
    [sheet addAction:[UIAlertAction actionWithTitle:@"改背景…" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        [self presentBackgroundSettings];
    }]];

    // [PATCH] 源自由排序说明入口
    [sheet addAction:[UIAlertAction actionWithTitle:@"自由排序源（长按拖动）" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        UIAlertController *tip = [UIAlertController alertControllerWithTitle:@"自由排序源"
                                                                     message:@"长按源卡片（或顶部源胶囊）不要松手，拖到想要的位置再松开，顺序会自动保存，重启不丢。\n\n原地长按不移动、直接松手，仍是原来的删除自定义源流程。"
                                                              preferredStyle:UIAlertControllerStyleAlert];
        [tip addAction:[UIAlertAction actionWithTitle:@"知道了" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:tip animated:YES completion:nil];
    }]];

    // [PATCH] 删除自定义源入口（只删插件自己加的源）
    [sheet addAction:[UIAlertAction actionWithTitle:@"删除自定义源…" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        [self presentDeleteCustomSourcePicker];
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:@"查看源发现诊断信息" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        NSString *diag = [[LCSGSourceManager shared].diagnosticNotes componentsJoinedByString:@"\n"];
        if (diag.length == 0) diag = @"未发现匹配的 UserDefaults 键或本地 JSON 文件。";
        UIAlertController *dAlert = [UIAlertController alertControllerWithTitle:@"诊断信息" message:diag preferredStyle:UIAlertControllerStyleAlert];
        [dAlert addAction:[UIAlertAction actionWithTitle:@"复制" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) {
            [UIPasteboard generalPasteboard].string = diag;
        }]];
        [dAlert addAction:[UIAlertAction actionWithTitle:@"关闭" style:UIAlertActionStyleCancel handler:nil]];
        [self presentViewController:dAlert animated:YES completion:nil];
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = _settingsButton;
    sheet.popoverPresentationController.sourceRect = _settingsButton.bounds;
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)presentAddSourceAlert {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"添加订阅源 URL"
                                                                   message:@"输入 AltStore / SideStore 源 JSON 链接（支持粘贴）"
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"https://example.com/apps.json";
        tf.keyboardType = UIKeyboardTypeURL;
        NSString *clip = [UIPasteboard generalPasteboard].string;
        if (LCSGNormalizeURL(clip)) tf.text = clip;
    }];
    [alert addAction:[UIAlertAction actionWithTitle:@"添加并刷新" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        NSString *url = alert.textFields.firstObject.text;
        if (LCSGNormalizeURL(url)) {
            [[LCSGSourceManager shared] addCustomSourceURL:url];
            [self reloadSourcesForce:YES];
        }
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark - [PATCH] 删除自定义源

// [PATCH] 长按源卡片 / 胶囊：仅自定义源弹出红色“删除此源”，点后进入二次确认
- (void)presentDeleteSourceSheetForRepo:(LCSGSourceRepo *)repo fromView:(UIView *)sourceView {
    if (!repo || !repo.url) return;
    if (![[LCSGSourceManager shared] isCustomSourceURL:repo.url]) return; // 非自定义源不提供删除
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:repo.name ?: repo.url
                                                                   message:repo.url
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    [sheet addAction:[UIAlertAction actionWithTitle:@"删除此源" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
        [weakSelf presentDeleteSourceConfirmationForURL:repo.url displayName:repo.name];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    UIView *anchor = sourceView ?: self.view;
    sheet.popoverPresentationController.sourceView = anchor;
    sheet.popoverPresentationController.sourceRect = anchor.bounds;
    [self presentViewController:sheet animated:YES completion:nil];
}

// [PATCH] 删除二次确认弹窗：确认后才真正删除
- (void)presentDeleteSourceConfirmationForURL:(NSString *)urlString displayName:(NSString *)displayName {
    NSString *norm = LCSGNormalizeURL(urlString);
    if (!norm) return;
    if (![[LCSGSourceManager shared] isCustomSourceURL:norm]) return; // 只删自定义源
    NSString *msg = [NSString stringWithFormat:@"确定要删除此源吗？\n%@\n%@", displayName ?: norm, norm];
    UIAlertController *confirm = [UIAlertController alertControllerWithTitle:@"删除此源" message:msg preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [confirm addAction:[UIAlertAction actionWithTitle:@"删除" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
        [weakSelf deleteCustomSourceURL:norm];
    }]];
    [confirm addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:confirm animated:YES completion:nil];
}

// [PATCH] 执行删除：只删 kLCSGCustomSourcesKey 里的自定义源，然后刷新源列表
- (void)deleteCustomSourceURL:(NSString *)urlString {
    NSString *norm = LCSGNormalizeURL(urlString);
    if (!norm) return;
    if (![[LCSGSourceManager shared] isCustomSourceURL:norm]) return;
    [[LCSGSourceManager shared] removeCustomSourceURL:norm];
    LCSGLog(@"[PATCH] Removed custom source: %@", norm);
    // 若正好看的是这个源，先回到列表 / 全部，避免指向已删的源
    if (self.activeRepo && [self.activeRepo.url isEqualToString:norm]) self.activeRepo = nil;
    if (self.navMode == LCSGNavModeFlat && self.selectedPillIndex > 0) self.selectedPillIndex = 0;
    [self reloadSourcesForce:YES];
}

// [PATCH] 设置里的“删除自定义源…”：列出插件自己加的源，点一个再确认删除
- (void)presentDeleteCustomSourcePicker {
    NSArray *custom = [[NSUserDefaults standardUserDefaults] arrayForKey:kLCSGCustomSourcesKey];
    NSMutableArray<NSString *> *urls = [NSMutableArray array];
    for (id item in custom) {
        NSString *norm = LCSGNormalizeURL(LCSGString(item));
        if (norm && ![urls containsObject:norm]) [urls addObject:norm];
    }
    if (urls.count == 0) {
        UIAlertController *none = [UIAlertController alertControllerWithTitle:@"删除自定义源" message:@"当前没有插件添加的自定义源。" preferredStyle:UIAlertControllerStyleAlert];
        [none addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:none animated:YES completion:nil];
        return;
    }
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"删除自定义源" message:@"只会删除插件自己添加的源，LiveContainer 自带的源不会动。" preferredStyle:UIAlertControllerStyleActionSheet];
    for (NSString *url in urls) {
        NSString *display = url;
        for (LCSGSourceRepo *r in [LCSGSourceManager shared].repos) {
            if ([r.url isEqualToString:url]) {
                display = [NSString stringWithFormat:@"%@\n%@", r.name ?: url, url];
                break;
            }
        }
        [sheet addAction:[UIAlertAction actionWithTitle:display style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            LCSGSourceRepo *repo = nil;
            for (LCSGSourceRepo *r in [LCSGSourceManager shared].repos) {
                if ([r.url isEqualToString:url]) { repo = r; break; }
            }
            [self presentDeleteSourceConfirmationForURL:url displayName:repo.name];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = _settingsButton;
    sheet.popoverPresentationController.sourceRect = _settingsButton.bounds;
    [self presentViewController:sheet animated:YES completion:nil];
}

#pragma mark - UISearchBarDelegate

- (void)searchBar:(UISearchBar *)searchBar textDidChange:(NSString *)searchText {
    self.searchQuery = searchText ?: @"";
    [self rebuildDisplayedApps];
}

- (void)searchBarSearchButtonClicked:(UISearchBar *)searchBar {
    [searchBar resignFirstResponder];
}

#pragma mark - UICollectionViewDataSource & Delegate

- (NSInteger)collectionView:(UICollectionView *)collectionView numberOfItemsInSection:(NSInteger)section {
    if (collectionView == _pillCollectionView) {
        return (NSInteger)[LCSGSourceManager shared].repos.count + 1;
    }
    if ([self isShowingSourceList]) {
        return (NSInteger)[LCSGSourceManager shared].repos.count;
    }
    return (NSInteger)self.displayedApps.count;
}

- (__kindof UICollectionViewCell *)collectionView:(UICollectionView *)collectionView cellForItemAtIndexPath:(NSIndexPath *)indexPath {
    if (collectionView == _pillCollectionView) {
        LCSGPillCell *cell = [collectionView dequeueReusableCellWithReuseIdentifier:@"PillCell" forIndexPath:indexPath];
        if (indexPath.item == 0) {
            NSUInteger total = 0;
            for (LCSGSourceRepo *r in [LCSGSourceManager shared].repos) total += r.apps.count;
            [cell configureWithTitle:[NSString stringWithFormat:@"全部 (%lu)", (unsigned long)total] selected:(self.selectedPillIndex == 0)];
            cell.onLongPress = nil; // [PATCH] “全部”胶囊不可删除
        } else {
            LCSGSourceRepo *repo = [LCSGSourceManager shared].repos[(NSUInteger)(indexPath.item - 1)];
            NSString *t = [NSString stringWithFormat:@"%@ (%lu)", repo.name, (unsigned long)repo.apps.count];
            [cell configureWithTitle:t selected:(self.selectedPillIndex == indexPath.item)];
            // [PATCH] 长按统一由 VC 手势处理：拖动=排序，原地长按松手=删除（见 handleSourceLongPress:）
            cell.onLongPress = nil;
        }
        return cell;
    }

    if ([self isShowingSourceList]) {
        LCSGSourceCardCell *cell = [collectionView dequeueReusableCellWithReuseIdentifier:@"SourceCardCell" forIndexPath:indexPath];
        LCSGSourceRepo *repo = [LCSGSourceManager shared].repos[(NSUInteger)indexPath.item];
        [cell configureWithRepo:repo];
        // [PATCH] 长按统一由 VC 手势处理：拖动=排序，原地长按松手=删除（见 handleSourceLongPress:）
        cell.onLongPress = nil;
        return cell;
    }

    LCSGAppItem *app = self.displayedApps[(NSUInteger)indexPath.item];
    if (self.layoutMode == LCSGLayoutModeCards) {
        LCSGAppCardCell *cell = [collectionView dequeueReusableCellWithReuseIdentifier:@"AppCardCell" forIndexPath:indexPath];
        [cell configureWithApp:app];
        __weak typeof(self) weakSelf = self;
        cell.onInstallTap = ^{
            [[LCSGSourceManager shared] installAppWithDownloadURL:app.downloadURL fromVC:weakSelf];
        };
        return cell;
    } else {
        LCSGAppGridCell *cell = [collectionView dequeueReusableCellWithReuseIdentifier:@"AppGridCell" forIndexPath:indexPath];
        [cell configureWithApp:app];
        return cell;
    }
}

- (CGSize)collectionView:(UICollectionView *)collectionView layout:(UICollectionViewLayout *)collectionViewLayout sizeForItemAtIndexPath:(NSIndexPath *)indexPath {
    if (collectionView == _pillCollectionView) {
        NSString *title = @"";
        if (indexPath.item == 0) {
            NSUInteger total = 0;
            for (LCSGSourceRepo *r in [LCSGSourceManager shared].repos) total += r.apps.count;
            title = [NSString stringWithFormat:@"全部 (%lu)", (unsigned long)total];
        } else {
            LCSGSourceRepo *repo = [LCSGSourceManager shared].repos[(NSUInteger)(indexPath.item - 1)];
            title = [NSString stringWithFormat:@"%@ (%lu)", repo.name, (unsigned long)repo.apps.count];
        }
        CGSize textSize = [title sizeWithAttributes:@{NSFontAttributeName: [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold]}];
        return CGSizeMake(ceil(textSize.width) + 28.0, 32.0);
    }

    CGFloat width = collectionView.bounds.size.width - 28.0;
    if (width < 100) width = UIScreen.mainScreen.bounds.size.width - 28.0;

    if ([self isShowingSourceList]) {
        return CGSizeMake(width, 76);
    }
    if (self.layoutMode == LCSGLayoutModeCards) {
        return CGSizeMake(width, 78);
    }
    NSInteger cols = (self.layoutMode == LCSGLayoutModeGrid4) ? 4 : 3;
    CGFloat spacing = 10.0 * (cols - 1);
    CGFloat itemW = floor((width - spacing) / cols);
    // [PATCH] 玻璃卡片风格：卡片略高（图标居中偏上 + 名字/版本在卡内下方留白）
    CGFloat itemH = LCSGGlassStyleEnabled() ? (itemW * 0.60 + 74.0) : (itemW * 0.78 + 42.0);
    return CGSizeMake(itemW, itemH);
}

// [PATCH] 源自由排序：只有源卡片列表和源胶囊（“全部”除外）可拖动
- (BOOL)collectionView:(UICollectionView *)collectionView canMoveItemAtIndexPath:(NSIndexPath *)indexPath {
    if (collectionView == _pillCollectionView) return indexPath.item > 0;
    return [self isShowingSourceList];
}

// [PATCH] 源自由排序：胶囊拖动时不允许落到“全部”位置
- (NSIndexPath *)collectionView:(UICollectionView *)collectionView targetIndexPathForMoveFromItemAtIndexPath:(NSIndexPath *)originalIndexPath toProposedIndexPath:(NSIndexPath *)proposedIndexPath {
    if (collectionView == _pillCollectionView && proposedIndexPath.item == 0) {
        return [NSIndexPath indexPathForItem:1 inSection:0];
    }
    return proposedIndexPath;
}

// [PATCH] 源自由排序：拖动换位时同步 repos 数据、选中胶囊下标并持久化
- (void)collectionView:(UICollectionView *)collectionView moveItemAtIndexPath:(NSIndexPath *)sourceIndexPath toIndexPath:(NSIndexPath *)destinationIndexPath {
    NSInteger from = sourceIndexPath.item;
    NSInteger to = destinationIndexPath.item;
    if (collectionView == _pillCollectionView) { from -= 1; to -= 1; }
    if (from < 0 || to < 0) return;
    [[LCSGSourceManager shared] moveRepoFromIndex:(NSUInteger)from toIndex:(NSUInteger)to];
    // 方案 A 选中胶囊跟随被拖的源 / 被挤开的源
    if (self.selectedPillIndex > 0) {
        NSInteger sel = self.selectedPillIndex - 1;
        if (sel == from) sel = to;
        else if (from < sel && sel <= to) sel -= 1;
        else if (to <= sel && sel < from) sel += 1;
        self.selectedPillIndex = sel + 1;
    }
}

// [PATCH] 源自由排序统一长按手势：
//   按住并移动 -> interactive movement 拖动排序；
//   原地长按后直接松手（没移动）-> 保留原删除流程（仅自定义源弹窗）。
- (void)handleSourceLongPress:(UILongPressGestureRecognizer *)gr {
    UICollectionView *cv = (UICollectionView *)gr.view;
    if (![cv isKindOfClass:[UICollectionView class]]) return;
    BOOL isPill = (cv == _pillCollectionView);
    if (!isPill && ![self isShowingSourceList]) return;

    CGPoint point = [gr locationInView:cv];
    switch (gr.state) {
        case UIGestureRecognizerStateBegan: {
            NSIndexPath *ip = [cv indexPathForItemAtPoint:point];
            if (!ip) return;
            NSInteger repoIndex = isPill ? ip.item - 1 : ip.item;
            NSArray<LCSGSourceRepo *> *repos = [LCSGSourceManager shared].repos;
            if (repoIndex < 0 || (NSUInteger)repoIndex >= repos.count) return;
            self.sourceDragRepo = repos[(NSUInteger)repoIndex];
            self.sourceDragCollectionView = cv;
            self.sourceDragStartPoint = point;
            self.sourceDragMoved = NO;
            self.isDraggingSource = YES;
            [cv beginInteractiveMovementForItemAtIndexPath:ip];
            break;
        }
        case UIGestureRecognizerStateChanged: {
            if (!self.isDraggingSource || self.sourceDragCollectionView != cv) return;
            if (hypot(point.x - self.sourceDragStartPoint.x, point.y - self.sourceDragStartPoint.y) > 12.0) {
                self.sourceDragMoved = YES;
            }
            [cv updateInteractiveMovementTargetPosition:point];
            break;
        }
        case UIGestureRecognizerStateEnded: {
            if (!self.isDraggingSource || self.sourceDragCollectionView != cv) return;
            BOOL moved = self.sourceDragMoved;
            LCSGSourceRepo *repo = self.sourceDragRepo;
            [cv endInteractiveMovement];
            self.isDraggingSource = NO;
            self.sourceDragRepo = nil;
            self.sourceDragCollectionView = nil;
            if (moved) {
                [[LCSGSourceManager shared] saveCurrentSourceOrder]; // [PATCH] 松手再存一次，确保最终顺序落盘
                [self rebuildDisplayedApps]; // 同步另一模式（胶囊/卡片）的顺序
            } else if (repo) {
                // [PATCH] 原地长按：保留删除自定义源流程
                UIView *anchor = nil;
                NSUInteger idx = [[LCSGSourceManager shared].repos indexOfObject:repo];
                if (idx != NSNotFound) {
                    NSInteger item = isPill ? (NSInteger)idx + 1 : (NSInteger)idx;
                    anchor = [cv cellForItemAtIndexPath:[NSIndexPath indexPathForItem:item inSection:0]];
                }
                [self presentDeleteSourceSheetForRepo:repo fromView:anchor ?: cv];
            }
            break;
        }
        case UIGestureRecognizerStateCancelled:
        case UIGestureRecognizerStateFailed: {
            if (!self.isDraggingSource || self.sourceDragCollectionView != cv) return;
            [cv cancelInteractiveMovement];
            self.isDraggingSource = NO;
            self.sourceDragRepo = nil;
            self.sourceDragCollectionView = nil;
            [[LCSGSourceManager shared] saveCurrentSourceOrder];
            [self rebuildDisplayedApps];
            break;
        }
        default:
            break;
    }
}

- (void)collectionView:(UICollectionView *)collectionView didSelectItemAtIndexPath:(NSIndexPath *)indexPath {
    if (collectionView == _pillCollectionView) {
        self.selectedPillIndex = indexPath.item;
        [self rebuildDisplayedApps];
        [collectionView scrollToItemAtIndexPath:indexPath atScrollPosition:UICollectionViewScrollPositionCenteredHorizontally animated:YES];
        return;
    }

    if ([self isShowingSourceList]) {
        LCSGSourceRepo *repo = [LCSGSourceManager shared].repos[(NSUInteger)indexPath.item];
        self.activeRepo = repo;
        [self rebuildDisplayedApps];
        return;
    }

    LCSGAppItem *app = self.displayedApps[(NSUInteger)indexPath.item];
    LCSGAppDetailViewController *detail = [[LCSGAppDetailViewController alloc] init];
    detail.app = app;
    if (@available(iOS 15.0, *)) {
        UISheetPresentationController *sheet = detail.sheetPresentationController;
        sheet.detents = @[UISheetPresentationControllerDetent.mediumDetent, UISheetPresentationControllerDetent.largeDetent];
        sheet.prefersGrabberVisible = YES;
    }
    [self presentViewController:detail animated:YES completion:nil];
}

@end

#pragma mark - Host Tab Observer & Floating Switcher

// [PATCH] 防闪旧界面：tab 切换 hook 安装函数（实现见文件末尾）
static void LCSGInstallTabSelectionHooks(void);

@interface LCSGHostCoordinator : NSObject
@property (nonatomic, weak) UITabBarController *tabBarController;
@property (nonatomic, strong) LCSGOverlayViewController *overlayVC;
@property (nonatomic, strong) UIButton *floatingToggleButton;
@property (nonatomic, assign) BOOL overlayActive;
+ (instancetype)shared;
- (void)start;
// [PATCH] 防闪旧界面：tab 选中变化时同步调用（在同一 runloop 内挂好 overlay，原生界面来不及渲染）
- (void)handleTabSelectionChanged:(UITabBarController *)tbc;
- (void)tickSoon;
- (void)mountOverlayOnViewController:(UIViewController *)targetVC;
@end

@implementation LCSGHostCoordinator {
    NSTimer *_pollTimer;
}

+ (instancetype)shared {
    static LCSGHostCoordinator *inst;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [[LCSGHostCoordinator alloc] init];
    });
    return inst;
}

- (void)start {
    self.overlayActive = [[NSUserDefaults standardUserDefaults] boolForKey:kLCSGEnabledKey];
    LCSGLog(@"Coordinator starting (initial overlayActive=%d)", self.overlayActive);

    // [PATCH] 防闪旧界面：hook tab 切换做同步接管；轮询只作兜底（找 tbc / 悬浮按钮 / 模态状态）
    LCSGInstallTabSelectionHooks();
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(tickSoon)
                                                 name:UIWindowDidBecomeKeyNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(tickSoon)
                                                 name:UIApplicationDidBecomeActiveNotification
                                               object:nil];

    dispatch_async(dispatch_get_main_queue(), ^{
        self->_pollTimer = [NSTimer scheduledTimerWithTimeInterval:0.25
                                                            target:self
                                                          selector:@selector(tick)
                                                          userInfo:nil
                                                           repeats:YES];
        [self tick];
    });
}

- (UIWindow *)activeKeyWindow {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (scene.activationState == UISceneActivationStateForegroundActive && [scene isKindOfClass:[UIWindowScene class]]) {
            UIWindowScene *ws = (UIWindowScene *)scene;
            for (UIWindow *w in ws.windows) {
                if (w.isKeyWindow) return w;
            }
            if (ws.windows.firstObject) return ws.windows.firstObject;
        }
    }
    return nil;
}

- (UITabBarController *)findTabBarControllerFrom:(UIViewController *)vc {
    if (!vc) return nil;
    if ([vc isKindOfClass:[UITabBarController class]]) return (UITabBarController *)vc;
    if (vc.presentedViewController) {
        UITabBarController *found = [self findTabBarControllerFrom:vc.presentedViewController];
        if (found) return found;
    }
    for (UIViewController *child in vc.childViewControllers) {
        UITabBarController *found = [self findTabBarControllerFrom:child];
        if (found) return found;
    }
    return nil;
}

- (BOOL)isOnSourcesTab:(UITabBarController *)tbc {
    if (!tbc) return NO;
    NSString *title = (tbc.tabBar.selectedItem.title ?: tbc.selectedViewController.tabBarItem.title ?: @"").lowercaseString;
    if ([title isEqualToString:@"源"] || [title isEqualToString:@"sources"] || [title isEqualToString:@"repos"]) {
        return YES;
    }
    // LiveContainer 3.8.x has 4 tabs: 0=源, 1=App, 2=模块, 3=设置
    if (tbc.viewControllers.count >= 4 && tbc.selectedIndex == 0) {
        return YES;
    }
    return NO;
}

- (void)ensureFloatingButtonInWindow:(UIWindow *)window {
    if (!window) return;
    if (!self.floatingToggleButton) {
        UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
        btn.backgroundColor = [UIColor systemBlueColor];
        btn.tintColor = [UIColor whiteColor];
        btn.layer.cornerRadius = 24;
        btn.layer.shadowColor = [UIColor blackColor].CGColor;
        btn.layer.shadowOpacity = 0.25;
        btn.layer.shadowOffset = CGSizeMake(0, 3);
        btn.layer.shadowRadius = 6;
        [btn addTarget:self action:@selector(toggleOverlay) forControlEvents:UIControlEventTouchUpInside];
        btn.translatesAutoresizingMaskIntoConstraints = NO;
        self.floatingToggleButton = btn;
    }
    if (self.floatingToggleButton.superview != window) {
        [self.floatingToggleButton removeFromSuperview];
        [window addSubview:self.floatingToggleButton];
        [NSLayoutConstraint activateConstraints:@[
            [self.floatingToggleButton.trailingAnchor constraintEqualToAnchor:window.safeAreaLayoutGuide.trailingAnchor constant:-18],
            [self.floatingToggleButton.bottomAnchor constraintEqualToAnchor:window.safeAreaLayoutGuide.bottomAnchor constant:-68],
            [self.floatingToggleButton.widthAnchor constraintEqualToConstant:48],
            [self.floatingToggleButton.heightAnchor constraintEqualToConstant:48]
        ]];
    }
    NSString *iconName = self.overlayActive ? @"list.bullet" : @"square.grid.2x2.fill";
    [self.floatingToggleButton setImage:[UIImage systemImageNamed:iconName] forState:UIControlStateNormal];
    [window bringSubviewToFront:self.floatingToggleButton];
}

// [PATCH] 防闪旧界面：定位「源」页 VC 本身（不管当前选中哪个 tab），overlay 预挂在它身上，
// 切过来时新界面已经盖好，原生界面没有机会先渲染一帧。
- (UIViewController *)sourcesViewControllerForTabBarController:(UITabBarController *)tbc {
    for (UIViewController *vc in tbc.viewControllers) {
        NSString *title = (vc.tabBarItem.title ?: @"").lowercaseString;
        if ([title isEqualToString:@"源"] || [title isEqualToString:@"sources"] || [title isEqualToString:@"repos"]) {
            return vc;
        }
    }
    // LiveContainer 3.8.x has 4 tabs: 0=源, 1=App, 2=模块, 3=设置
    if (tbc.viewControllers.count >= 4) {
        return tbc.viewControllers.firstObject;
    }
    return nil;
}

- (void)mountOverlayOnTabBarController:(UITabBarController *)tbc {
    UIViewController *targetVC = tbc.selectedViewController;
    if (!targetVC) return;
    [self mountOverlayOnViewController:targetVC];
}

- (void)mountOverlayOnViewController:(UIViewController *)targetVC {
    if (!targetVC) return;

    if (!self.overlayVC) {
        self.overlayVC = [[LCSGOverlayViewController alloc] init];
    }

    if (self.overlayVC.parentViewController != targetVC) {
        [self.overlayVC willMoveToParentViewController:nil];
        [self.overlayVC.view removeFromSuperview];
        [self.overlayVC removeFromParentViewController];

        [targetVC addChildViewController:self.overlayVC];
        self.overlayVC.view.frame = targetVC.view.bounds;
        self.overlayVC.view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [targetVC.view addSubview:self.overlayVC.view];
        [self.overlayVC didMoveToParentViewController:targetVC];
    }
    if (self.overlayVC.view.superview != targetVC.view) {
        self.overlayVC.view.frame = targetVC.view.bounds;
        self.overlayVC.view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [targetVC.view addSubview:self.overlayVC.view];
    }
    self.overlayVC.view.hidden = NO;
    [targetVC.view bringSubviewToFront:self.overlayVC.view];
}

- (void)hideOverlay {
    if (self.overlayVC) {
        self.overlayVC.view.hidden = YES;
    }
}

- (void)toggleOverlay {
    self.overlayActive = !self.overlayActive;
    [[NSUserDefaults standardUserDefaults] setBool:self.overlayActive forKey:kLCSGEnabledKey];
    [[NSUserDefaults standardUserDefaults] synchronize];

    UIImpactFeedbackGenerator *haptic = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    [haptic impactOccurred];

    [self tick];
}

// [PATCH] 防闪旧界面：窗口成为 key / App 回到前台时尽快 tick 一次，尽早预挂 overlay
- (void)tickSoon {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self tick];
    });
}

// [PATCH] 防闪旧界面：setSelectedIndex:/setSelectedViewController: 的 swizzle 回调。
// 原方法执行完后在同一调用栈内同步挂好/藏好 overlay，下一帧渲染前就已就位。
- (void)handleTabSelectionChanged:(UITabBarController *)tbc {
    if (!tbc) return;
    // 只认宿主的 tabBarController，避免误伤 guest app 里的 UITabBarController
    if (self.tabBarController && self.tabBarController != tbc) return;
    if (!self.tabBarController) {
        if (!tbc.view.window.isKeyWindow) return;
        if (![self sourcesViewControllerForTabBarController:tbc]) return;
        self.tabBarController = tbc;
    }
    if (self.overlayActive) {
        UIViewController *sourcesVC = [self sourcesViewControllerForTabBarController:tbc];
        if (sourcesVC) {
            [self mountOverlayOnViewController:sourcesVC];
        } else if ([self isOnSourcesTab:tbc]) {
            [self mountOverlayOnTabBarController:tbc];
        }
    } else {
        [self hideOverlay];
    }
    UIWindow *window = tbc.view.window;
    if (window) {
        BOOL onSources = [self isOnSourcesTab:tbc];
        BOOL hasModal = (tbc.presentedViewController != nil || self.overlayVC.presentedViewController != nil);
        [self ensureFloatingButtonInWindow:window];
        self.floatingToggleButton.hidden = (!onSources || hasModal);
    }
}

- (void)tick {
    UIWindow *window = [self activeKeyWindow];
    if (!window) return;

    UITabBarController *tbc = self.tabBarController;
    if (!tbc || tbc.view.window != window) {
        tbc = [self findTabBarControllerFrom:window.rootViewController];
        self.tabBarController = tbc;
    }
    if (!tbc) return;

    BOOL onSources = [self isOnSourcesTab:tbc];
    BOOL hasModal = (tbc.presentedViewController != nil || self.overlayVC.presentedViewController != nil);

    [self ensureFloatingButtonInWindow:window];
    self.floatingToggleButton.hidden = (!onSources || hasModal);

    // [PATCH] 防闪旧界面：overlay 常驻预挂在「源」页 VC 上（切到别的 tab 时该 VC 的 view
    // 不在窗口层级里，天然不可见），不再切走就 hide、切回等轮询才 unhide——那正是闪旧界面的原因。
    // 只有用户关掉插件（overlayActive=NO）时才藏起来露出原生界面。
    if (self.overlayActive) {
        UIViewController *sourcesVC = [self sourcesViewControllerForTabBarController:tbc];
        if (sourcesVC) {
            [self mountOverlayOnViewController:sourcesVC];
        } else if (onSources) {
            [self mountOverlayOnTabBarController:tbc];
        }
    } else {
        [self hideOverlay];
    }
}

@end

#pragma mark - Tab Selection Hook

// [PATCH] 防闪旧界面：swizzle UITabBarController 的选中切换方法。
// 旧版只靠 0.25s 定时器轮询发现切页，切到「源」页后原生界面先渲染、
// 最多 250ms 后 overlay 才挂上，用户看到先闪旧界面再变新界面。
// 现在原方法返回前（同一 runloop）就同步接管，配合 overlay 预挂，双保险。
@interface UITabBarController (LCSGTabSelectionHook)
- (void)lcsg_setSelectedIndex:(NSUInteger)selectedIndex;
- (void)lcsg_setSelectedViewController:(UIViewController *)selectedViewController;
@end

@implementation UITabBarController (LCSGTabSelectionHook)

- (void)lcsg_setSelectedIndex:(NSUInteger)selectedIndex {
    [self lcsg_setSelectedIndex:selectedIndex]; // swizzle 后此处调用原实现
    [[LCSGHostCoordinator shared] handleTabSelectionChanged:self];
}

- (void)lcsg_setSelectedViewController:(UIViewController *)selectedViewController {
    [self lcsg_setSelectedViewController:selectedViewController]; // swizzle 后此处调用原实现
    [[LCSGHostCoordinator shared] handleTabSelectionChanged:self];
}

@end

static void LCSGInstallTabSelectionHooks(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class cls = [UITabBarController class];
        struct { SEL original; SEL swizzled; } hooks[] = {
            { @selector(setSelectedIndex:), @selector(lcsg_setSelectedIndex:) },
            { @selector(setSelectedViewController:), @selector(lcsg_setSelectedViewController:) },
        };
        for (NSUInteger i = 0; i < sizeof(hooks) / sizeof(hooks[0]); i++) {
            Method originalMethod = class_getInstanceMethod(cls, hooks[i].original);
            Method swizzledMethod = class_getInstanceMethod(cls, hooks[i].swizzled);
            if (originalMethod && swizzledMethod) {
                method_exchangeImplementations(originalMethod, swizzledMethod);
            }
        }
        LCSGLog(@"Tab selection hooks installed");
    });
}

#pragma mark - Entry Point

__attribute__((constructor))
static void LCSGInit(void) {
    @autoreleasepool {
        // Host gate: only run inside LiveContainer host process, never inside guest apps
        if (!NSClassFromString(@"LCSharedUtils")) {
            return;
        }
        NSDictionary *info = [[NSBundle mainBundle] infoDictionary];
        if (info[@"lcGuestAppId"] != nil) {
            return;
        }
        LCSGLog(@"Loaded inside LiveContainer %@ (%@)",
                info[@"CFBundleShortVersionString"] ?: @"?",
                info[@"CFBundleVersion"] ?: @"?");
        [[LCSGHostCoordinator shared] start];
    }
}
