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
#import <math.h>

#define QC_VERSION      @"0.1.2"
#define QC_LOG_MAX      (192 * 1024)
#define QC_MAX_NODES    400

#pragma mark - 日志

// 试一个路径：真实 append 一行，写得进去才算数。
// isWritableFileAtPath 只看 POSIX 权限，看不到 SpringBoard 的沙盒 profile，
// 上一版就是被它骗了 —— /var/mobile 根目录权限是 666，但沙盒照样拒。
static BOOL QingcAppendProbe(NSString *path) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = [path stringByDeletingLastPathComponent];
    if (dir.length && ![fm fileExistsAtPath:dir]) {
        [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    }
    if (![fm fileExistsAtPath:path]) {
        [fm createFileAtPath:path contents:nil attributes:nil];
    }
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

#pragma mark - 偏好域落盘

// 走 cfprefsd：它是有权限的独立进程，SpringBoard 只需要有 XPC 权限。
// 这条路绕开本进程沙盒，是目前唯一确定能把数据带出 SpringBoard 的通道。
// 文件那条路全军覆没时，这里是最后一根绳子。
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

#define QC_TAIL_MAX (24 * 1024)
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
    // 0.4 秒一次，加上每个 scan 结尾强制 flush，正常操作不会丢内容。
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - sLastFlush > 0.4) {
        sLastFlush = now;
        QingcTailFlush();
    }
}

// 候选顺序 = 从「最可能在沙盒白名单里、又最容易被 Filza 找到」开始往下退。
static NSString *QingcLogPath(void) {
    static NSString *cached = nil;
    if (cached) {
        return cached;
    }
    NSMutableArray<NSString *> *cands =
        [NSMutableArray arrayWithArray:@[
            @"/var/mobile/Library/Caches/qingc_global.log",
            @"/var/mobile/Library/Caches/com.apple.springboard/qingc_global.log",
            @"/var/mobile/Library/Preferences/qingc_global.log",
            @"/var/mobile/Library/Logs/qingc_global.log",
            @"/var/mobile/tmp/qingc_global.log",
            @"/var/jb/tmp/qingc_global.log",
            @"/var/tmp/qingc_global.log",
        ]];
    NSString *tmp = [NSTemporaryDirectory() stringByAppendingPathComponent:@"qingc_global.log"];
    if (tmp.length) {
        [cands addObject:tmp];
    }

    // 每个候选的成败都记下来，写进 logTail —— 用户在 plist 里能直接看到
    // 是"全被沙盒拒了"还是"某一个能用"。
    NSMutableString *report = [NSMutableString string];
    for (NSString *p in cands) {
        BOOL ok = QingcAppendProbe(p);
        [report appendFormat:@"PROBE %@ %@\n", ok ? @"OK  " : @"FAIL", p];
        if (ok && !cached) {
            cached = p;
        }
    }
    if (!cached) {
        cached = tmp.length ? tmp : @"/dev/null";
    }
    [report appendFormat:@"LOG PATH = %@\n", cached];
    QingcTailAppend(report);
    QingcPrefSetNow(@"logPath", cached);
    return cached;
}

static void QingcLog(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);

    NSString *line = [msg stringByAppendingString:@"\n"];

    // 先落偏好域：这条路不依赖文件权限，绝不能因为文件写失败把内容丢掉
    QingcTailAppend(line);

    @try {
        NSString *path = QingcLogPath();
        if ([path isEqualToString:@"/dev/null"]) {
            return;
        }
        NSFileManager *fm = [NSFileManager defaultManager];
        NSDictionary *attr = [fm attributesOfItemAtPath:path error:nil];
        if (attr && [attr fileSize] > QC_LOG_MAX) {
            [fm removeItemAtPath:path error:nil];
            attr = nil;
        }
        NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
        if (!attr) {
            [data writeToFile:path atomically:YES];
        } else {
            NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
            if (fh) {
                @try {
                    [fh seekToEndOfFile];
                    [fh writeData:data];
                } @finally {
                    [fh closeFile];
                }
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
        return;
    }
    QingcLog(@"\n=== QingcGlobal %@ loaded pid=%d bundle=%@ ===",
             QC_VERSION, getpid(), [[NSBundle mainBundle] bundleIdentifier]);
    QingcLog(@"log path = %@", QingcLogPath());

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
