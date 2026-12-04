//
//  QingcGlobal.xm  ·  全局键盘栏 · 阶段 0（只读探针）
//
//  目标：确认 SpringBoard 进程里到底有什么。
//
//  这一版**不画任何东西、不改任何布局、不 swizzle 任何方法**。
//  只做四件事：
//    1) 确认 dylib 注入成功（写一行 loaded）
//    2) 键盘相关类的存在性普查（类名在不在本进程）
//    3) 列出所有 UIWindow 的类名 / level / frame
//    4) 把键盘窗口的视图树（类名 / frame / zPosition / hidden）dump 出来
//
//  日志：/var/mobile/qingc_global.log（postinst 已预建并 chmod 666）
//
//  逃生阀：在 /var/mobile/qingc_global.off 建一个空文件，本插件立刻完全不做事。
//          出任何问题先用 Filza 建这个文件，再删插件。
//
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <stdarg.h>
#import <unistd.h>
#import <sys/stat.h>
#import <math.h>

#define QC_VERSION      @"0.1.4"
#define QC_LOG_MAX      (192 * 1024)
#define QC_MAX_NODES    400

#pragma mark - 环境画像

// 把 SpringBoard 自己看到的沙盒视图打出来：uid / home / tmp / /var/jb 在不在。
// 没有这一段就只能猜「为什么写不进去」。
static NSString *QingcEnvLine(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    return [NSString stringWithFormat:
            @"uid=%d euid=%d home=%@ tmp=%@ jb=%d jbLib=%d jbTmp=%d",
            getuid(), geteuid(),
            NSHomeDirectory(), NSTemporaryDirectory(),
            (int)[fm fileExistsAtPath:@"/var/jb"],
            (int)[fm fileExistsAtPath:@"/var/jb/Library/MobileSubstrate/DynamicLibraries"],
            (int)[fm fileExistsAtPath:@"/var/jb/tmp"]];
}

#pragma mark - 偏好域落盘

// 走 cfprefsd：它是有权限的独立进程，SpringBoard 只需要有 XPC 权限。
// 这条路绕开本进程沙盒，是目前唯一确定能把数据带出 SpringBoard 的通道。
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
    QingcPrefSetNow(@"logTail", gTail);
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
    // 节流：一次 scan 可能输出几百行，每行都 sync 会拖慢 SpringBoard。
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - sLastFlush > 0.4) {
        sLastFlush = now;
        QingcTailFlush();
    }
}

#pragma mark - 文件通道

// 试一个路径：真实 append 一行，写得进去才算数，成功后把权限放到 0666。
// isWritableFileAtPath 只看 POSIX 权限，看不到 SpringBoard 的沙盒 profile，
// 0.1.0 就是被它骗了 —— /var/mobile 根目录权限是 666，但沙盒照样拒。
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

// 候选顺序：越狱根（Filza 里你正在看的那棵树）→ 常规 mobile 目录 → 进程临时目录。
// /var/jb/tmp 排第一是刻意的：那是 roothide 引导区自己的 tmp，通常 0777，
// 而且就长在你截图的 /var/jb 树里，找到它不用切目录。
static NSArray<NSString *> *QingcCandidates(void) {
    NSMutableArray<NSString *> *c = [NSMutableArray arrayWithArray:@[
        @"/var/jb/tmp/qingc_global.log",
        @"/var/mobile/Library/Preferences/qingc_global.log",
        @"/var/mobile/Library/Caches/qingc_global.log",
        @"/var/mobile/Library/Logs/qingc_global.log",
        @"/var/mobile/Library/Caches/com.apple.springboard/qingc_global.log",
        @"/var/mobile/Documents/qingc_global.log",
        @"/var/jb/var/mobile/Library/Preferences/qingc_global.log",
        @"/var/tmp/qingc_global.log",
    ]];
    // SpringBoard 自己认为的 home（通常是 /var/mobile）与它的 tmp 目录。
    // 这两处由进程自己算出来，不靠写死的路径，能覆盖沙盒 profile 里
    // 可能只放行「自家目录」的情况。
    NSString *home = NSHomeDirectory();
    if (home.length) {
        [c addObject:[home stringByAppendingPathComponent:@"qingc_global.log"]];
        [c addObject:[home stringByAppendingPathComponent:@"Library/Caches/qingc_global.log"]];
    }
    NSString *tmp = NSTemporaryDirectory();
    if (tmp.length) {
        [c addObject:[tmp stringByAppendingPathComponent:@"qingc_global.log"]];
    }
    return c;
}

static NSMutableArray<NSString *> *gPaths = nil;
static BOOL gPathsReady = NO;

// 0.1.3 的核心改动：不再「挑一个能写的」，而是把能写的全部留下，逐条都写。
// 上一版只挑第一个能写的，用户恰好只翻了另一个目录，就等于什么都没看到。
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
    if (gPaths.count == 0) {
        [report appendString:@"PROBE ALL FAILED —— 只能靠 logTail\n"];
    }
    [report appendFormat:@"PATHS = %lu\n", (unsigned long)gPaths.count];

    QingcTailAppend(report);
    QingcPrefSetNow(@"logPaths",
                    gPaths.count ? [gPaths componentsJoinedByString:@","] : @"NONE");
    QingcPrefSetNow(@"env", QingcEnvLine());
}

static void QingcLog(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);

    NSString *line = [msg stringByAppendingString:@"\n"];

    // 第一落点：偏好域。不依赖文件权限，绝不能因为文件写失败把内容丢掉。
    QingcTailAppend(line);

    // 第二落点：syslog。Console / idevicesyslog 能直接看，多一条后路不花钱。
    NSLog(@"[QingcGlobal] %@", msg);

    // 第三落点：所有探测成功的文件，全部写。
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
        // 键盘命中控
        "UIKeyboardSceneDelegate",
        "_UIRemoteKeyboards",
        "UIInputWindowController",
        "UIInputSetHostView",
        "UIInputSetContainerView",
        // 键盘窗口
        "_UIKeyboardWindow",
        "UIKeyboardWindow",
        "_UIHostedWindow",
        "UIRemoteKeyboardWindow",
        // 键盘本体（原生键盘在 App 进程，这里只为确认"不在"）
        "UIKeyboardImpl",
        "UIKeyboardAutomatic",
        "UIKeyboardLayout",
        "UIKeyboardPredictionBar",
        // 远程视图（第三方键盘在 SpringBoard 侧的表现）
        "_UIRemoteView",
        "_UIRemoteViewController",
        "_UIViewServiceInterface",
        // 手势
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
        [out appendFormat:@"\n=== SCAN r%d wins=%lu ===\n",
         round, (unsigned long)wins.count];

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
    // 心跳：整条链路里最先执行、且不碰文件系统的一句话。
    // 用户看 /var/mobile/Library/Preferences/com.qingc.globalbar.plist
    // 有没有 loaded 这个 key，就能判定 dylib 到底加载了没有：
    //   有 loaded  → 加载了，问题在落盘通道，看 logPath / logTail
    //   没有 plist → 根本没加载，问题在 filter，跟沙盒无关
    QingcPrefSetNow(@"loaded",
                    [NSString stringWithFormat:@"ver=%@ pid=%d t=%.0f",
                     QC_VERSION, getpid(), CFAbsoluteTimeGetCurrent()]);

    if (QingcDisabled()) {
        QingcPrefSetNow(@"disabled", @"1");
        NSLog(@"[QingcGlobal] disabled by /var/mobile/qingc_global.off");
        return;
    }
    QingcLog(@"\n=== QingcGlobal %@ loaded pid=%d bundle=%@ ===",
             QC_VERSION, getpid(), [[NSBundle mainBundle] bundleIdentifier]);
    QingcLog(@"env = %@", QingcEnvLine());

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (QingcDisabled()) {
            return;
        }
        QingcClassCensus();
        QingcScan(0);
        QingcScheduleScan(1);

        // 键盘弹出时立刻抓一次，比定时器准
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
    });
}
