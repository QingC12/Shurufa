//
//  QingcProbe.xm  ·  全局键盘栏 · 注入判据探针 0.1.5
//
//  为什么有这个文件：
//  0.1.4 在真机上表现出「postinst 标记在、plist 只有 installed、日志 0 字节」，
//  两条独立通道（cfprefsd + 11 个文件路径）全部哑掉 —— 这说明 dylib 根本
//  没有被注入进 SpringBoard，而不是写日志的方法有问题。
//
//  于是把「注入」这一层单独拿出来做成 A/B/C/D 四份探针，一次安装同时验四种过滤器：
//    A  { Executables: SpringBoard }                        → 只认可执行文件名
//    B  { Bundles: com.apple.springboard / SpringBoard }    → 只认 bundle id（两种大小写）
//    C  { Bundles + Executables }                           → 0.1.4 用的原形式（对照）
//    D  { Bundles: com.apple.Preferences, Executables: Preferences }
//                                                           → 注入引擎对照组
//
//  D 是刻意设计的：它注入的是「设置」App，不是 SpringBoard。
//  App 每次启动都是新进程，所以 **D 不需要 Respring 就能被注入**。
//  于是判据变成：
//    D 出现 + A/B/C 不出现 → 注入引擎好的，问题只在 SpringBoard 的过滤器写法
//    D 也不出现            → ElleKit 没在这个越狱环境里接管注入，跟过滤器无关
//    A 或 B 出现           → 直接按出现的那个写法定版
//
//  每份探针只做一件事：写自己的标记文件（带 pid / bundle / 进程名 / 时间戳 / 环境），
//  再把偏好域里自己的键写一遍。A 额外做完整的键盘窗口扫描。
//
//  标记文件：/var/jb/tmp/qingc_A.txt（B/C/D 同构）
//  偏好域键：com.qingc.globalbar 的 loadedA / loadedB / loadedC / loadedD
//  逃生阀  ：/var/mobile/qingc_global.off 存在即完全不做事
//
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <stdarg.h>
#import <unistd.h>
#import <sys/stat.h>

#define QC_VERSION      @"0.1.5"
#define QC_LOG_MAX      (192 * 1024)
#define QC_MAX_NODES    400

#ifndef QC_VARIANT
#define QC_VARIANT 1
#endif

#if QC_VARIANT == 2
#define QC_TAG      @"B"
#define QC_MARK     @"/var/jb/tmp/qingc_B.txt"
#define QC_FULL     0
#elif QC_VARIANT == 3
#define QC_TAG      @"C"
#define QC_MARK     @"/var/jb/tmp/qingc_C.txt"
#define QC_FULL     0
#elif QC_VARIANT == 4
#define QC_TAG      @"D"
#define QC_MARK     @"/var/jb/tmp/qingc_D.txt"
#define QC_FULL     0
#else
#define QC_TAG      @"A"
#define QC_MARK     @"/var/jb/tmp/qingc_A.txt"
#define QC_FULL     1
#endif

// 同一个偏好域里按变体分键，避免四份探针互相覆盖
static NSString *QCKey(NSString *base) {
    return [base stringByAppendingString:QC_TAG];
}

#pragma mark - 环境画像

static NSString *QingcEnvLine(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    return [NSString stringWithFormat:
            @"uid=%d euid=%d home=%@ tmp=%@ jb=%d jbTmp=%d",
            getuid(), geteuid(),
            NSHomeDirectory(), NSTemporaryDirectory(),
            (int)[fm fileExistsAtPath:@"/var/jb"],
            (int)[fm fileExistsAtPath:@"/var/jb/tmp"]];
}

#pragma mark - 偏好域

// 走 cfprefsd：它是有权限的独立进程，本进程只需要有 XPC 权限。
static void QingcPrefSetNow(NSString *key, NSString *val) {
    if (!key.length || !val) {
        return;
    }
    @try {
        CFPreferencesSetAppValue((__bridge CFStringRef)key,
                                 (__bridge CFStringRef)val,
                                 CFSTR("com.qingc.globalbar"));
        CFPreferencesAppSynchronize(CFSTR("com.qingc.globalbar"));
    } @catch (__unused NSException *e) {
    }
}

#define QC_TAIL_MAX (48 * 1024)
static NSMutableString *gTail = nil;
static CFAbsoluteTime sLastFlush = 0.0;

static void QingcTailFlush(void) {
    if (!gTail) {
        return;
    }
    QingcPrefSetNow(QCKey(@"logTail"), gTail);
}

static void QingcTailAppend(NSString *s) {
    if (!s.length) {
        return;
    }
    if (!gTail) {
        gTail = [NSMutableString string];
    }
    [gTail appendString:s];
    if (gTail.length > QC_TAIL_MAX) {
        [gTail deleteCharactersInRange:NSMakeRange(0, gTail.length - QC_TAIL_MAX)];
    }
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - sLastFlush > 0.4) {
        sLastFlush = now;
        QingcTailFlush();
    }
}

#pragma mark - 文件通道

// 真实 append 一次才算数：isWritableFileAtPath 只看 POSIX 权限，看不到沙盒 profile。
static BOOL QingcAppendProbe(NSString *path) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = [path stringByDeletingLastPathComponent];
    if (dir.length && ![fm fileExistsAtPath:dir]) {
        [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    }
    if (![fm fileExistsAtPath:path]) {
        [fm createFileAtPath:path contents:nil attributes:nil];
    }
    chmod(path.fileSystemRepresentation, 0666);
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
    if (!fh) {
        return NO;
    }
    BOOL ok = NO;
    @try {
        [fh seekToEndOfFile];
        [fh writeData:[@"probe\n" dataUsingEncoding:NSUTF8StringEncoding]];
        ok = YES;
    } @catch (__unused NSException *e) {
        ok = NO;
    }
    [fh closeFile];
    return ok;
}

static NSArray<NSString *> *QingcCandidates(void) {
    NSString *name = [NSString stringWithFormat:@"qingc_global_%@.log", QC_TAG];
    NSMutableArray<NSString *> *c = [NSMutableArray arrayWithArray:@[
        [@"/var/jb/tmp/" stringByAppendingString:name],
        [@"/var/mobile/Library/Preferences/" stringByAppendingString:name],
        [@"/var/mobile/Library/Caches/" stringByAppendingString:name],
        [@"/var/mobile/Library/Logs/" stringByAppendingString:name],
        [@"/var/mobile/Documents/" stringByAppendingString:name],
        [@"/var/tmp/" stringByAppendingString:name],
    ]];
    NSString *home = NSHomeDirectory();
    if (home.length) {
        [c addObject:[home stringByAppendingPathComponent:name]];
    }
    NSString *tmp = NSTemporaryDirectory();
    if (tmp.length) {
        [c addObject:[tmp stringByAppendingPathComponent:name]];
    }
    return c;
}

static NSMutableArray<NSString *> *gPaths = nil;
static BOOL gPathsReady = NO;

static void QingcResolvePaths(void) {
    if (gPathsReady) {
        return;
    }
    gPathsReady = YES;
    gPaths = [NSMutableArray array];

    NSMutableString *report = [NSMutableString string];
    [report appendFormat:@"ENV %@\n", QingcEnvLine()];
    for (NSString *p in QingcCandidates()) {
        BOOL ok = QingcAppendProbe(p);
        [report appendFormat:@"PROBE %@ %@\n", ok ? @"OK  " : @"FAIL", p];
        if (ok) {
            [gPaths addObject:p];
        }
    }
    [report appendFormat:@"PATHS = %lu\n", (unsigned long)gPaths.count];

    QingcTailAppend(report);
    QingcPrefSetNow(QCKey(@"logPaths"),
                    gPaths.count ? [gPaths componentsJoinedByString:@","] : @"NONE");
    QingcPrefSetNow(QCKey(@"env"), QingcEnvLine());
}

static void QingcLog(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);

    NSString *line = [msg stringByAppendingString:@"\n"];
    QingcTailAppend(line);
    NSLog(@"[QingcGlobal%@] %@", QC_TAG, msg);

    @try {
        QingcResolvePaths();
        if (gPaths.count == 0) {
            return;
        }
        NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
        for (NSString *path in gPaths) {
            @try {
                NSFileManager *fm = [NSFileManager defaultManager];
                NSDictionary *attr = [fm attributesOfItemAtPath:path error:nil];
                if (attr && [attr fileSize] > QC_LOG_MAX) {
                    [fm removeItemAtPath:path error:nil];
                    attr = nil;
                }
                if (!attr) {
                    [data writeToFile:path atomically:YES];
                    continue;
                }
                NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
                if (!fh) {
                    continue;
                }
                @try {
                    [fh seekToEndOfFile];
                    [fh writeData:data];
                } @finally {
                    [fh closeFile];
                }
            } @catch (__unused NSException *e) {
            }
        }
    } @catch (__unused NSException *e) {
    }
}

#pragma mark - 标记文件

// 构造函数第一句就调它。写三个位置：/var/jb/tmp 主位、Documents 副本、进程 tmp。
// 只要有一处写得进去，用户就能看见；一处都写不进时偏好域还有一份。
static void QingcMark(void) {
    NSString *name = QC_MARK.lastPathComponent;
    NSString *line = [NSString stringWithFormat:
                      @"variant=%@ ver=%@ pid=%d bundle=%@ exec=%@ ts=%.0f %@\n",
                      QC_TAG, QC_VERSION, getpid(),
                      [[NSBundle mainBundle] bundleIdentifier] ?: @"nil",
                      [[NSProcessInfo processInfo] processName] ?: @"nil",
                      CFAbsoluteTimeGetCurrent(),
                      QingcEnvLine()];
    NSMutableArray<NSString *> *paths = [NSMutableArray arrayWithObject:QC_MARK];
    [paths addObject:[@"/var/mobile/Documents/" stringByAppendingString:name]];
    NSString *tmp = NSTemporaryDirectory();
    if (tmp.length) {
        [paths addObject:[tmp stringByAppendingPathComponent:name]];
    }

    NSMutableString *report = [NSMutableString string];
    for (NSString *p in paths) {
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *dir = [p stringByDeletingLastPathComponent];
        if (dir.length && ![fm fileExistsAtPath:dir]) {
            [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        }
        if (![fm fileExistsAtPath:p]) {
            [fm createFileAtPath:p contents:nil attributes:nil];
        }
        chmod(p.fileSystemRepresentation, 0666);
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:p];
        if (!fh) {
            [report appendFormat:@"MARK FAIL %@\n", p];
            continue;
        }
        BOOL ok = NO;
        @try {
            [fh seekToEndOfFile];
            [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
            ok = YES;
        } @catch (__unused NSException *e) {
            ok = NO;
        }
        [fh closeFile];
        [report appendFormat:@"MARK %@ %@\n", ok ? @"OK  " : @"FAIL", p];
    }
    QingcPrefSetNow(QCKey(@"mark"), [report stringByAppendingString:line]);
}

#pragma mark - 逃生阀

static BOOL QingcDisabled(void) {
    return [[NSFileManager defaultManager]
            fileExistsAtPath:@"/var/mobile/qingc_global.off"];
}

#pragma mark - 视图树

static void QingcDump(UIView *v, int depth, NSMutableString *out, int *budget) {
    if (!v || depth > 8 || *budget <= 0) {
        return;
    }
    *budget -= 1;
    NSMutableString *pad = [NSMutableString string];
    for (int i = 0; i < depth; i++) {
        [pad appendString:@"  "];
    }
    [out appendFormat:@"%@%@ (%.0f,%.0f,%.0f,%.0f) z=%.0f%@%@\n",
     pad,
     NSStringFromClass([v class]),
     v.frame.origin.x, v.frame.origin.y,
     v.frame.size.width, v.frame.size.height,
     v.layer.zPosition,
     v.hidden ? @" HID" : @"",
     v.clipsToBounds ? @" CLIP" : @""];
    for (UIView *c in v.subviews) {
        QingcDump(c, depth + 1, out, budget);
    }
}

#pragma mark - 类普查

static void QingcClassCensus(void) {
    static const char *names[] = {
        "UIKeyboardSceneDelegate",
        "_UIRemoteKeyboards",
        "UIInputWindowController",
        "UIInputSetHostView",
        "UIInputSetContainerView",
        "_UIKeyboardWindow",
        "UIKeyboardWindow",
        "_UIHostedWindow",
        "UIRemoteKeyboardWindow",
        "UIKeyboardImpl",
        "UIKeyboardAutomatic",
        "UIKeyboardLayout",
        "UIKeyboardPredictionBar",
        "_UIRemoteView",
        "_UIRemoteViewController",
        "_UIViewServiceInterface",
        "_UISystemGestureManager",
        NULL,
    };
    for (int i = 0; names[i]; i++) {
        Class c = objc_getClass(names[i]);
        QingcLog(@"CLS %s %s", names[i], c ? "YES" : "no");
    }
}

#pragma mark - 窗口

static NSArray<UIWindow *> *QingcAllWindows(void) {
    NSMutableArray<UIWindow *> *out = [NSMutableArray array];
    @try {
        // 全程走 id + respondsToSelector：connectedScenes 是 iOS 13+、
        // UIApplication.windows 在 iOS 15 被标记废弃，直接按类型调会被 -Werror 挡掉。
        // 走 id 既不触发 availability 检查，也不触发 deprecation 检查，且是运行时判定。
        id app = (id)[UIApplication sharedApplication];
        if (!app) {
            return out;
        }
        if ([app respondsToSelector:@selector(connectedScenes)]) {
            id scenes = [app connectedScenes];
            if ([scenes isKindOfClass:[NSSet class]] || [scenes isKindOfClass:[NSArray class]]) {
                for (id s in (id)scenes) {
                    if (![s respondsToSelector:@selector(windows)]) {
                        continue;
                    }
                    id ws = [s windows];
                    if (![ws isKindOfClass:[NSArray class]]) {
                        continue;
                    }
                    for (id w in (id)ws) {
                        if ([w isKindOfClass:[UIWindow class]] && ![out containsObject:w]) {
                            [out addObject:(UIWindow *)w];
                        }
                    }
                }
            }
        }
        if ([app respondsToSelector:@selector(windows)]) {
            id ws = [app windows];
            if ([ws isKindOfClass:[NSArray class]]) {
                for (id w in (id)ws) {
                    if ([w isKindOfClass:[UIWindow class]] && ![out containsObject:w]) {
                        [out addObject:(UIWindow *)w];
                    }
                }
            }
        }
    } @catch (NSException *e) {
        QingcLog(@"windows exception: %@", e.reason);
    }
    return out;
}

static BOOL QingcLooksLikeKeyboardWindow(UIWindow *w) {
    if (w.windowLevel < -1000.0) {
        return YES;
    }
    NSString *cn = NSStringFromClass([w class]);
    if ([cn rangeOfString:@"Keyboard" options:NSCaseInsensitiveSearch].location != NSNotFound) {
        return YES;
    }
    for (UIView *v in w.subviews) {
        NSString *vn = NSStringFromClass([v class]);
        if ([vn rangeOfString:@"Keyboard" options:NSCaseInsensitiveSearch].location != NSNotFound) {
            return YES;
        }
        if ([vn rangeOfString:@"InputSet" options:NSCaseInsensitiveSearch].location != NSNotFound) {
            return YES;
        }
    }
    return NO;
}

#pragma mark - 扫描

static void QingcScan(int round) {
    if (QingcDisabled()) {
        return;
    }
    @try {
        NSArray<UIWindow *> *wins = QingcAllWindows();
        NSMutableString *out = [NSMutableString string];
        [out appendFormat:@"\n=== SCAN %@ r%d wins=%lu ===\n",
         QC_TAG, round, (unsigned long)wins.count];

        for (UIWindow *w in wins) {
            [out appendFormat:@"WIN %@ L=%.0f (%.0f,%.0f,%.0f,%.0f) hid=%d a=%.2f root=%@\n",
             NSStringFromClass([w class]),
             w.windowLevel,
             w.frame.origin.x, w.frame.origin.y,
             w.frame.size.width, w.frame.size.height,
             (int)w.hidden, w.alpha,
             w.rootViewController ? NSStringFromClass([w.rootViewController class]) : @"-"];
        }

        for (UIWindow *w in wins) {
            if (!QingcLooksLikeKeyboardWindow(w)) {
                continue;
            }
            [out appendFormat:@"--- KBWIN %@ L=%.0f ---\n",
             NSStringFromClass([w class]), w.windowLevel];
            int budget = QC_MAX_NODES;
            for (UIView *v in w.subviews) {
                QingcDump(v, 1, out, &budget);
            }
            [out appendFormat:@"--- KBWIN END nodes=%d ---\n", QC_MAX_NODES - budget];
        }

        [out appendString:@"=== SCAN END ===\n"];
        QingcLog(@"%@", out);
        QingcTailFlush();
    } @catch (NSException *e) {
        QingcLog(@"scan r%d exception: %@", round, e.reason);
    }
}

static void QingcScheduleScan(int round) {
    if (round > 12 || QingcDisabled()) {
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        QingcScan(round);
        QingcScheduleScan(round + 1);
    });
}

#pragma mark - 入口

__attribute__((constructor))
static void QingcInit(void) {
    // 第一句：写标记文件。这一句能不能落地，就是「注入成功」本身。
    QingcMark();

    QingcPrefSetNow(QCKey(@"loaded"),
                    [NSString stringWithFormat:@"variant=%@ ver=%@ pid=%d bundle=%@ exec=%@",
                     QC_TAG, QC_VERSION, getpid(),
                     [[NSBundle mainBundle] bundleIdentifier] ?: @"nil",
                     [[NSProcessInfo processInfo] processName] ?: @"nil"]);

    if (QingcDisabled()) {
        QingcPrefSetNow(QCKey(@"disabled"), @"1");
        NSLog(@"[QingcGlobal%@] disabled by /var/mobile/qingc_global.off", QC_TAG);
        return;
    }

    QingcLog(@"\n=== QingcProbe %@ variant=%@ loaded pid=%d bundle=%@ exec=%@ ===",
             QC_VERSION, QC_TAG, getpid(),
             [[NSBundle mainBundle] bundleIdentifier] ?: @"nil",
             [[NSProcessInfo processInfo] processName] ?: @"nil");
    QingcLog(@"env = %@", QingcEnvLine());

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (QingcDisabled()) {
            return;
        }
        QingcClassCensus();
        QingcScan(0);
#if QC_FULL
        // 只有 A（Executables 形式）跑满 12 轮 + 键盘通知，其余变体只扫一次，
        // 免得在设置 App 里留一堆无用代码。
        QingcScheduleScan(1);
        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
        NSArray<NSString *> *notes = @[
            @"UIKeyboardWillShowNotification",
            @"UIKeyboardDidShowNotification",
            @"UIKeyboardWillHideNotification",
        ];
        for (NSString *n in notes) {
            [nc addObserverForName:n object:nil queue:[NSOperationQueue mainQueue]
                        usingBlock:^(NSNotification *note) {
                QingcLog(@"NOTIFY %@", note.name);
                QingcScan(100);
            }];
        }
#endif
    });
}
