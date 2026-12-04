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

#define QC_VERSION      @"0.1.1"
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

// 候选顺序 = 从「最可能在沙盒白名单里、又最容易被 Filza 找到」开始往下退。
// 前三项是 SpringBoard 自己的缓存 / 偏好目录，越狱环境下这几处几乎必可写。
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
            @"/var/mobile/Documents/qingc_global.log",
            @"/private/var/log/qingc_global.log",
            @"/var/tmp/qingc_global.log",
        ]];
    NSString *tmp = [NSTemporaryDirectory() stringByAppendingPathComponent:@"qingc_global.log"];
    if (tmp.length) {
        [cands addObject:tmp];
    }

    for (NSString *p in cands) {
        if (QingcAppendProbe(p)) {
            cached = p;
            // 路径本身写进偏好域，用户在 Filza 里看
            // /var/mobile/Library/Preferences/com.qingc.globalbar.plist 的 logPath 就知道写哪了
            @try {
                CFPreferencesSetAppValue(CFSTR("logPath"),
                                         (__bridge CFStringRef)p,
                                         CFSTR("com.qingc.globalbar"));
                CFPreferencesAppSynchronize(CFSTR("com.qingc.globalbar"));
            } @catch (__unused NSException *e) {
            }
            return cached;
        }
    }
    cached = tmp.length ? tmp : @"/dev/null";
    return cached;
}

static void QingcLog(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);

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
        NSString *line = [msg stringByAppendingString:@"\n"];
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
    if (QingcDisabled()) {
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
