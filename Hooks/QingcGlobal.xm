//
//  QingcGlobal.xm  ·  全局键盘栏  ·  阶段 0 已完成，进入阶段 1 取证
//
//  阶段 0 真机结论（2026-12-04，0.1.7-47）：
//    橙条出现  → { Filter: { Bundles: ['com.apple.springboard'] } } 注入成立
//    蓝条出现  → { Filter: { Bundles: ['com.tencent.xin'] } }         注入成立
//    红条没出现 → { Filter: { Executables: ['SpringBoard'] } }        本环境不可用
//    绿条出现  → 普通 App 也能注入
//  ⇒ SpringBoard 路线成立，不需要换通道。此后 filter 固定用 Bundles 写法。
//
//  0.2.0 为什么是「把窗口列表画在屏幕上」而不是直接画栏：
//    要画那条 44pt 栏，必须先知道 SpringBoard 里键盘窗口的真实类名、windowLevel、
//    frame，以及它内部第一层子视图叫什么。这些数据此前八轮从未拿到（那时 dylib
//    压根没加载）。现在加载了，但「写日志」这条路在 SpringBoard 里可能仍被沙盒拒，
//    所以把扫描结果**直接渲染成屏幕上的文字**——不依赖任何文件权限，截图即可取证。
//
//  数据三条出口（互为备份）：
//    ① 屏幕横幅（主）：实时显示窗口列表，键盘窗口优先
//    ② CFPreferences：winReport / classCensus / loaded / logTail
//    ③ 文件：11 个候选路径 + syslog
//
//  安全边界：零 hook、零 frame 改动、横幅 userInteractionEnabled=NO、
//  只 hidden=NO 不 makeKeyAndVisible、不抢 key window。
//  逃生阀：/var/mobile/qingc_global.off 存在即完全不做事。
//
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <stdarg.h>
#import <unistd.h>
#import <sys/stat.h>

#define QC_VERSION      @"0.2.0"
#define QC_LOG_MAX      (192 * 1024)
#define QC_MAX_NODES    400
#define QC_TAG          @"SB"
#define QC_PREF_DOMAIN  CFSTR("com.qingc.globalbar")
#define QC_TICK_MAX     600          // 2s × 600 = 20 分钟，装完一小时之内测都够
#define QC_BANNER_LINES 12           // 横幅最多 12 行：2 个键盘窗口 ×(1+3 子视图) + 3 个普通窗口 + 头部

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

static NSString *QingcWho(void) {
    return [NSString stringWithFormat:@"bundle=%@ exec=%@",
            [[NSBundle mainBundle] bundleIdentifier] ?: @"nil",
            [[NSProcessInfo processInfo] processName] ?: @"nil"];
}

#pragma mark - 偏好域

// cfprefsd 是有权限的独立进程，本进程只要有 XPC 权限就能落盘。
// 这是 SpringBoard 里最稳的一条数据出口。
static void QingcPrefSetNow(NSString *key, NSString *val) {
    if (!key.length || !val) {
        return;
    }
    @try {
        CFPreferencesSetAppValue((__bridge CFStringRef)key,
                                 (__bridge CFStringRef)val,
                                 QC_PREF_DOMAIN);
        CFPreferencesAppSynchronize(QC_PREF_DOMAIN);
    } @catch (__unused NSException *e) {
    }
}

#define QC_TAIL_MAX (48 * 1024)
static NSMutableString *gTail = nil;
static CFAbsoluteTime sLastFlush = 0.0;

static void QingcTailFlush(void) {
    if (!gTail || !gTail.length) {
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
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - sLastFlush > 0.4) {
        sLastFlush = now;
        QingcTailFlush();
    }
}

#pragma mark - 文件通道

// 真 append 一次才算数。isWritableFileAtPath 只看 POSIX 权限，看不到沙盒 profile。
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
    NSMutableArray<NSString *> *c = [NSMutableArray arrayWithArray:@[
        @"/var/jb/tmp/qingc_global.log",
        @"/var/mobile/Library/Caches/qingc_global.log",
        @"/var/mobile/Library/Logs/qingc_global.log",
        @"/var/mobile/Library/Preferences/qingc_global.log",
        @"/var/mobile/Documents/qingc_global.log",
        @"/var/jb/var/mobile/Library/Preferences/qingc_global.log",
        @"/var/tmp/qingc_global.log",
    ]];
    NSString *home = NSHomeDirectory();
    if (home.length) {
        [c addObject:[home stringByAppendingPathComponent:@"qingc_global.log"]];
    }
    NSString *tmp = NSTemporaryDirectory();
    if (tmp.length) {
        [c addObject:[tmp stringByAppendingPathComponent:@"qingc_global.log"]];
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
    if (gPaths.count == 0) {
        [report appendString:@"PROBE ALL FAILED —— 只能靠横幅与偏好域\n"];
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

    QingcTailAppend(line);
    NSLog(@"[QingcGlobal] %@", msg);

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
    return [[NSFileManager defaultManager] fileExistsAtPath:@"/var/mobile/qingc_global.off"];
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
     pad, NSStringFromClass([v class]),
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

static NSString *QingcClassCensus(void) {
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
        "UIStatusBar_Modern",
        NULL,
    };
    NSMutableString *out = [NSMutableString string];
    for (int i = 0; names[i]; i++) {
        Class c = objc_getClass(names[i]);
        [out appendFormat:@"CLS %@ %@\n", @(names[i]), c ? @"YES" : @"no"];
    }
    return out;
}

#pragma mark - 窗口

static NSArray<UIWindow *> *QingcAllWindows(void) {
    NSMutableArray<UIWindow *> *out = [NSMutableArray array];
    @try {
        id app = (id)[UIApplication sharedApplication];
        if (!app) {
            return out;
        }
        // 全程走 id + respondsToSelector：connectedScenes 是 iOS 13+，
        // UIApplication.windows 在 iOS 15 被标废弃。走 id 既绕 availability
        // 也绕 deprecation，且判定是运行时的。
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

static UIWindowScene *QingcPickScene(void) {
    id app = (id)[UIApplication sharedApplication];
    if (!app || ![app respondsToSelector:@selector(connectedScenes)]) {
        return nil;
    }
    id scenes = [app connectedScenes];
    UIWindowScene *fallback = nil;
    for (id s in (id)scenes) {
        if (![s isKindOfClass:[UIWindowScene class]]) {
            continue;
        }
        if (!fallback) {
            fallback = (UIWindowScene *)s;
        }
        if ([s respondsToSelector:@selector(activationState)] &&
            [s activationState] == UISceneActivationStateForegroundActive) {
            return (UIWindowScene *)s;
        }
    }
    return fallback;
}

// 「像键盘窗口」的判定刻意放宽：level 极低、类名带关键字、或第一层子视图带关键字。
// 宁可多抓几个供人工排除，也不要漏掉真的那个。
static BOOL QingcLooksLikeKeyboardWindow(UIWindow *w) {
    if (w.windowLevel <= -1000.0) {
        return YES;
    }
    // C 字符串数组：函数内 static 的 __strong 对象数组在 ARC 下会生成额外守卫代码，
    // 而且初始化语义不直观。这里只做子串匹配，用 C 字符串最干净。
    static const char *keys[] = { "Keyboard", "InputSet", "Remote", "Pinyin", "Candidate" };
    NSString *cn = NSStringFromClass([w class]);
    for (int i = 0; i < 5; i++) {
        if ([cn rangeOfString:@(keys[i]) options:NSCaseInsensitiveSearch].location != NSNotFound) {
            return YES;
        }
    }
    for (UIView *v in w.subviews) {
        NSString *vn = NSStringFromClass([v class]);
        for (int i = 0; i < 5; i++) {
            if ([vn rangeOfString:@(keys[i]) options:NSCaseInsensitiveSearch].location != NSNotFound) {
                return YES;
            }
        }
    }
    return NO;
}

#pragma mark - 屏幕横幅（零权限通道）

static UIWindow *gBadge = nil;
static UILabel *gBadgeLabel = nil;

// 把所有窗口压成若干行文本：键盘窗口优先（含它第一层子视图），其余按 level 降序补几条。
// 头一行固定写版本 + 进程 + 窗口总数 + 键盘窗口数，方便一眼判断"扫描有没有在跑"。
// BuildReport 通过这两个全局回传「找到的键盘窗口」与「键盘窗口总数」，
// 避免 ARC 下 out 参数的 writeback 语义（把 __strong 变量地址传给 UIWindow ** 会生成临时对象）。
static UIWindow *gKbWindow = nil;
static NSUInteger gKbCount = 0;

static NSString *QingcBuildReport(NSArray<UIWindow *> *wins) {
    NSMutableArray<UIWindow *> *kb = [NSMutableArray array];
    NSMutableArray<UIWindow *> *other = [NSMutableArray array];
    for (UIWindow *w in wins) {
        if (gBadge && w == gBadge) {
            continue;
        }
        if (QingcLooksLikeKeyboardWindow(w)) {
            [kb addObject:w];
        } else {
            [other addObject:w];
        }
    }
    [kb sortUsingComparator:^NSComparisonResult(UIWindow *a, UIWindow *b) {
        if (a.windowLevel < b.windowLevel) return NSOrderedAscending;
        if (a.windowLevel > b.windowLevel) return NSOrderedDescending;
        return NSOrderedSame;
    }];
    [other sortUsingComparator:^NSComparisonResult(UIWindow *a, UIWindow *b) {
        if (a.windowLevel > b.windowLevel) return NSOrderedAscending;
        if (a.windowLevel < b.windowLevel) return NSOrderedDescending;
        return NSOrderedSame;
    }];
    gKbWindow = kb.count ? kb.firstObject : nil;
    gKbCount = kb.count;

    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    [lines addObject:[NSString stringWithFormat:@"QINGC %@ %@ wins=%lu kb=%lu",
                      QC_VERSION, QC_TAG,
                      (unsigned long)wins.count, (unsigned long)kb.count]];

    NSUInteger kbShown = 0;
    for (UIWindow *w in kb) {
        if (kbShown >= 2 || lines.count >= QC_BANNER_LINES) {
            break;
        }
        kbShown++;
        [lines addObject:[NSString stringWithFormat:@"KB %@ L=%.0f %.0fx%.0f@%.0f,%.0f%@",
                          NSStringFromClass([w class]), w.windowLevel,
                          w.frame.size.width, w.frame.size.height,
                          w.frame.origin.x, w.frame.origin.y,
                          w.hidden ? @" H" : @""]];
        NSUInteger n = 0;
        for (UIView *v in w.subviews) {
            if (n >= 3 || lines.count >= QC_BANNER_LINES) {
                break;
            }
            n++;
            [lines addObject:[NSString stringWithFormat:@"  >%@ %.0fx%.0f@%.0f,%.0f%@",
                              NSStringFromClass([v class]),
                              v.frame.size.width, v.frame.size.height,
                              v.frame.origin.x, v.frame.origin.y,
                              v.hidden ? @" H" : @""]];
        }
    }

    NSUInteger winShown = 0;
    for (UIWindow *w in other) {
        if (winShown >= 3 || lines.count >= QC_BANNER_LINES) {
            break;
        }
        winShown++;
        [lines addObject:[NSString stringWithFormat:@"W %@ L=%.0f %.0fx%.0f%@",
                          NSStringFromClass([w class]), w.windowLevel,
                          w.frame.size.width, w.frame.size.height,
                          w.hidden ? @" H" : @""]];
    }
    if (lines.count == 1) {
        [lines addObject:@"(没有可见窗口)"];
    }
    return [lines componentsJoinedByString:@"\n"];
}

static void QingcBadgeShow(NSString *text, UIWindowScene *scene) {
    if (!text.length || !scene) {
        return;
    }
    @try {
        CGRect bounds = scene.coordinateSpace.bounds;
        if (bounds.size.width < 1.0 || bounds.size.height < 1.0) {
            bounds = [UIScreen mainScreen].bounds;
        }
        CGFloat lineH = 11.5;
        NSUInteger nLines = [[text componentsSeparatedByString:@"\n"] count];
        CGFloat h = nLines * lineH + 8.0;

        if (!gBadge) {
            gBadge = [[UIWindow alloc] initWithFrame:CGRectMake(0, 0, bounds.size.width, h)];
            gBadge.windowScene = scene;
            // StatusBar + 1：高于状态栏，低于 alert。比键盘窗口的 -10000000 高，
            // 所以键盘弹出时也盖得住，能直接看清内容。
            gBadge.windowLevel = UIWindowLevelStatusBar + 1;
            gBadge.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.74];
            gBadge.userInteractionEnabled = NO;      // 触摸穿透，不挡任何操作
            gBadge.rootViewController = [[UIViewController alloc] init];
            gBadge.rootViewController.view.backgroundColor = [UIColor clearColor];
            gBadge.rootViewController.view.userInteractionEnabled = NO;

            gBadgeLabel = [[UILabel alloc] initWithFrame:CGRectZero];
            gBadgeLabel.numberOfLines = 0;
            gBadgeLabel.lineBreakMode = NSLineBreakByClipping;
            gBadgeLabel.adjustsFontSizeToFitWidth = NO;
            gBadgeLabel.font = [UIFont monospacedSystemFontOfSize:9.0
                                                           weight:UIFontWeightMedium];
            gBadgeLabel.textColor = [UIColor colorWithRed:1.0 green:0.66 blue:0.10 alpha:1.0];
            gBadgeLabel.backgroundColor = [UIColor clearColor];
            gBadgeLabel.userInteractionEnabled = NO;
            [gBadge.rootViewController.view addSubview:gBadgeLabel];
        } else if (gBadge.windowScene != scene) {
            // 键盘出现时把横幅搬到键盘所在的 scene，保证它在当前前台这一层可见。
            gBadge.windowScene = scene;
        }

        gBadge.frame = CGRectMake(0, 0, bounds.size.width, h);
        gBadgeLabel.frame = CGRectMake(6, 4, bounds.size.width - 12, h - 8);
        gBadgeLabel.text = text;
        gBadge.hidden = NO;   // 只 hidden = NO，绝不 makeKeyAndVisible
    } @catch (NSException *e) {
        QingcLog(@"badge exception: %@", e.reason);
    }
}

#pragma mark - 刷新主循环

static int gTick = 0;
static BOOL gCensusDone = NO;
static CFAbsoluteTime gLastFullDump = 0.0;

static void QingcRefresh(void) {
    if (QingcDisabled()) {
        return;
    }
    @try {
        NSArray<UIWindow *> *wins = QingcAllWindows();
        NSString *text = QingcBuildReport(wins);
        UIWindow *kbWin = gKbWindow;

        // scene 优先用键盘窗口所在的那个：键盘弹出时横幅就在同一个 scene 里，一定看得见。
        UIWindowScene *scene = kbWin ? kbWin.windowScene : nil;
        if (!scene) {
            scene = QingcPickScene();
        }
        QingcBadgeShow(text, scene);

        // 偏好域镜像：4 秒一次，避免频繁 CFPreferencesAppSynchronize 拖慢 SpringBoard
        static CFAbsoluteTime lastPref = 0.0;
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        if (now - lastPref > 4.0) {
            lastPref = now;
            QingcPrefSetNow(@"winReport", text);
            QingcPrefSetNow(@"winReportAt",
                            [NSString stringWithFormat:@"%.0f", now]);
        }

        // 类普查只做一次
        if (!gCensusDone) {
            gCensusDone = YES;
            NSString *census = QingcClassCensus();
            QingcPrefSetNow(@"classCensus", census);
            QingcLog(@"=== CLASS CENSUS ===\n%@", census);
        }

        // 键盘窗口一出现就 dump 一次完整视图树（30 秒内最多一次），写偏好域 + 文件
        if (kbWin && now - gLastFullDump > 30.0) {
            gLastFullDump = now;
            NSMutableString *out = [NSMutableString string];
            [out appendFormat:@"\n=== KBWIN DUMP %@ L=%.0f (%.0f,%.0f,%.0f,%.0f) ===\n",
             NSStringFromClass([kbWin class]), kbWin.windowLevel,
             kbWin.frame.origin.x, kbWin.frame.origin.y,
             kbWin.frame.size.width, kbWin.frame.size.height];
            int budget = QC_MAX_NODES;
            if (kbWin.rootViewController) {
                [out appendFormat:@"rootVC %@ view=%@\n",
                 NSStringFromClass([kbWin.rootViewController class]),
                 NSStringFromClass([kbWin.rootViewController.view class])];
            }
            for (UIView *v in kbWin.subviews) {
                QingcDump(v, 1, out, &budget);
            }
            [out appendFormat:@"=== KBWIN DUMP END nodes=%d ===\n", QC_MAX_NODES - budget];
            QingcPrefSetNow(@"keyboardDump", out);
            QingcLog(@"%@", out);
            QingcTailFlush();
        }
    } @catch (NSException *e) {
        QingcLog(@"refresh exception: %@", e.reason);
    }
}

static void QingcScheduleTick(void) {
    if (gTick >= QC_TICK_MAX || QingcDisabled()) {
        return;
    }
    gTick++;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        QingcRefresh();
        QingcScheduleTick();
    });
}

#pragma mark - 入口

__attribute__((constructor))
static void QingcInit(void) {
    // 第一句不碰文件系统：写在偏好域，用来单独回答「dylib 有没有被注入」。
    QingcPrefSetNow(@"loaded",
                    [NSString stringWithFormat:@"ver=%@ pid=%d %@",
                     QC_VERSION, getpid(), QingcWho()]);

    if (QingcDisabled()) {
        QingcPrefSetNow(@"disabled", @"1");
        NSLog(@"[QingcGlobal] disabled by /var/mobile/qingc_global.off");
        return;
    }

    QingcLog(@"\n=== QingcGlobal %@ loaded pid=%d %@ ===",
             QC_VERSION, getpid(), QingcWho());
    QingcLog(@"env = %@", QingcEnvLine());

    // 1.0s 后开始刷：等 SpringBoard 首帧场景就绪，否则拿不到 windowScene。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        QingcRefresh();
        QingcScheduleTick();
    });

    // 键盘生命周期里立刻刷一次，保证截图时看到的是当前这一刻的状态。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
        NSArray<NSString *> *notes = @[
            @"UIKeyboardWillShowNotification",
            @"UIKeyboardDidShowNotification",
            @"UIKeyboardWillHideNotification",
            @"UIKeyboardDidHideNotification",
            @"UIApplicationDidBecomeActiveNotification",
        ];
        for (NSString *n in notes) {
            [nc addObserverForName:n object:nil queue:[NSOperationQueue mainQueue]
                        usingBlock:^(NSNotification *note) {
                QingcLog(@"NOTIFY %@", note.name);
                QingcRefresh();
                QingcTailFlush();
            }];
        }
    });
}
