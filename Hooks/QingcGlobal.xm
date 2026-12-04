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

#define QC_VERSION      @"0.2.1"
#define QC_LOG_MAX      (192 * 1024)
#define QC_MAX_NODES    400
#define QC_TAG          @"SB"
#define QC_PREF_DOMAIN  CFSTR("com.qingc.globalbar")
#define QC_TICK_MAX     600          // 2s × 600 = 20 分钟，装完一小时之内测都够
#define QC_BANNER_LINES 15           // 15 行：头部 + HOST + 3 个键盘窗口 ×(1+3) + 3 个普通窗口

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
    // 0.2.0 真机实测：SpringBoard 进程里 jb=0 / jbTmp=0 —— roothide 的 jbroot
    // 是 per-process 重定向，Filza 看得到的 /var/jb 在这个进程里不存在，
    // 两条 /var/jb 路径全部 PROBE FAIL。所以 /var/mobile 系列排在前面。
    NSMutableArray<NSString *> *c = [NSMutableArray arrayWithArray:@[
        @"/var/mobile/Library/Caches/qingc_global.log",
        @"/var/mobile/tmp/qingc_global.log",
        @"/var/mobile/Library/Logs/qingc_global.log",
        @"/var/mobile/Library/Preferences/qingc_global.log",
        @"/var/mobile/Documents/qingc_global.log",
        @"/var/tmp/qingc_global.log",
        @"/var/jb/tmp/qingc_global.log",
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
    // 深度 12：0.2.0 用 8 层时，UIInputSetHostView → 远程视图那一段刚好被截断，
    // 看不到键盘本体。键盘树本身不深，12 层足够到根。
    if (!v || depth > 12 || *budget <= 0) {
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

#pragma mark - 键盘宿主定位

// QingcAllWindows 定义在后面的「窗口」段，这里先声明，避免隐式声明告警/报错。
static NSArray<UIWindow *> *QingcAllWindows(void);

// 0.2.0 真机 dump 定案（这是画栏唯一的落点）：
//   UITextEffectsWindow L=10 (0,0,430,932)  rootVC=UIInputWindowController
//     UIInputSetContainerView (0,0,430,932) CLIP
//       UIInputSetHostView (0,932,430,H)      ← H=243 弹出 / H=0 收起；y=932 表示在屏幕外
//         UIKeyboardDockView (0,0,150,75) HID ← 地球/语音 dock，就在这一层
//       UIEditingOverlayGestureView (0,0,430,932)
// 所以「键盘在哪里、多高」= UIInputSetHostView 的 frame。它是 SpringBoard 侧唯一能拿到的
// 键盘几何真相，也是以后隐藏 dock、还高度给键区的操作对象。
static UIView *QingcFindByClass(UIView *root, NSString *cls, int depth) {
    if (!root || depth > 14) {
        return nil;
    }
    if ([NSStringFromClass([root class]) isEqualToString:cls]) {
        return root;
    }
    for (UIView *c in root.subviews) {
        UIView *r = QingcFindByClass(c, cls, depth + 1);
        if (r) {
            return r;
        }
    }
    return nil;
}

static CGRect QingcWinRect(UIView *v) {
    if (!v) {
        return CGRectZero;
    }
    return [v convertRect:v.bounds toView:nil];
}

#pragma mark - 宿主快照

// 键盘弹出那一刻的完整子树。上一次失败的根因就在这里：30 秒节流把
// UIKeyboardDidShow 那一刻让过去了，落盘的永远是「键盘已收起、host 高度 0」的空树。
// 本版改成：每次键盘通知无条件 dump，保留最近 3 份，按 kbSnap0/1/2 轮转。
static int gSnapSeq = 0;

static void QingcDumpHost(UIView *host, NSString *reason) {
    @try {
        if (!host) {
            QingcLog(@"HOSTSNAP %@ skipped —— no UIInputSetHostView", reason);
            return;
        }
        CGRect wf = QingcWinRect(host);
        UIView *sup = host.superview;

        NSMutableString *out = [NSMutableString string];
        [out appendFormat:@"\n=== HOSTSNAP #%d %@ t=%.0f ===\n",
         gSnapSeq, reason, CFAbsoluteTimeGetCurrent()];
        [out appendFormat:@"HOST %@ self=(%.0f,%.0f,%.0f,%.0f) win=(%.0f,%.0f,%.0f,%.0f) hid=%d a=%.2f clip=%d\n",
         NSStringFromClass([host class]),
         host.frame.origin.x, host.frame.origin.y, host.frame.size.width, host.frame.size.height,
         wf.origin.x, wf.origin.y, wf.size.width, wf.size.height,
         (int)host.hidden, host.alpha, (int)host.clipsToBounds];
        if (sup) {
            CGRect sf = QingcWinRect(sup);
            [out appendFormat:@"SUPER %@ self=(%.0f,%.0f,%.0f,%.0f) win=(%.0f,%.0f,%.0f,%.0f) clip=%d\n",
             NSStringFromClass([sup class]),
             sup.frame.origin.x, sup.frame.origin.y, sup.frame.size.width, sup.frame.size.height,
             sf.origin.x, sf.origin.y, sf.size.width, sf.size.height,
             (int)sup.clipsToBounds];
            // host 的 frame 是不是被 Auto Layout 管着：只看和 host 相关的约束
            NSMutableString *cons = [NSMutableString string];
            NSUInteger n = 0;
            for (NSLayoutConstraint *c in sup.constraints) {
                if (c.firstItem != host && c.secondItem != host) {
                    continue;
                }
                [cons appendFormat:@"  CON %@ f=%@.a%ld r%ld s=%@.a%ld c=%.1f p=%.0f\n",
                 c.identifier ?: @"-",
                 c.firstItem ? NSStringFromClass([(id)c.firstItem class]) : @"-", (long)c.firstAttribute,
                 (long)c.relation,
                 c.secondItem ? NSStringFromClass([(id)c.secondItem class]) : @"-", (long)c.secondAttribute,
                 c.constant, c.priority];
                if (++n >= 12) {
                    break;
                }
            }
            [out appendFormat:@"HOSTCONS %lu in super, listed %lu\n",
             (unsigned long)sup.constraints.count, (unsigned long)n];
            [out appendString:cons];
        }
        [out appendFormat:@"HOSTCONS_SELF %lu\n", (unsigned long)host.constraints.count];

        int budget = 600;
        QingcDump(host, 1, out, &budget);
        [out appendFormat:@"=== SNAP END nodes=%d ===\n", 600 - budget];

        NSString *key = [NSString stringWithFormat:@"kbSnap%d", gSnapSeq % 3];
        QingcPrefSetNow(key, out);
        QingcPrefSetNow(@"kbSnapLatest", key);
        gSnapSeq++;
        QingcLog(@"%@", out);
        QingcTailFlush();
    } @catch (NSException *e) {
        QingcLog(@"HOSTSNAP exception: %@", e.reason);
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
static UIView *gHostView = nil;      // UIInputSetHostView，键盘几何的唯一真相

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

    // HOST 行是这一版的核心：键盘到底在屏幕的哪儿、多高。
    // UP = 在屏幕内（键盘已弹出）；DOWN = 高度 0 或还在屏幕外（键盘已收起）。
    if (gHostView) {
        CGRect wf = QingcWinRect(gHostView);
        [lines addObject:[NSString stringWithFormat:@"HOST %@ y=%.0f h=%.0f %@",
                          NSStringFromClass([gHostView class]),
                          wf.origin.y, wf.size.height,
                          (wf.size.height > 50.0 ? @"UP" : @"DOWN")]];
    } else {
        [lines addObject:@"HOST (none)"];
    }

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
static NSString *gLastDumpKey = nil;
static NSMutableArray<NSString *> *gHostTrace = nil;
static NSString *gLastTraceKey = nil;

// host 的 y/h 变化序列。用来判断系统会不会周期性重设它 ——
// 以后要在这一层改 frame，先得知道系统是不是每次布局都覆盖回去。
static void QingcTraceHost(UIView *host) {
    if (!host) {
        return;
    }
    CGRect wf = QingcWinRect(host);
    CGFloat screenH = [UIScreen mainScreen].bounds.size.height;
    BOOL shown = (wf.size.height > 50.0 &&
                  wf.origin.y > 60.0 &&
                  wf.origin.y + wf.size.height <= screenH + 1.0);
    NSString *key = [NSString stringWithFormat:@"y%.0f h%.0f %@", wf.origin.y, wf.size.height,
                     shown ? @"UP" : @"DOWN"];
    if (gLastTraceKey && [gLastTraceKey isEqualToString:key]) {
        return;
    }
    gLastTraceKey = key;
    if (!gHostTrace) {
        gHostTrace = [NSMutableArray array];
    }
    [gHostTrace addObject:[NSString stringWithFormat:@"t=%.0f %@", CFAbsoluteTimeGetCurrent(), key]];
    if (gHostTrace.count > 80) {
        [gHostTrace removeObjectAtIndex:0];
    }
    QingcPrefSetNow(@"hostTrace", [gHostTrace componentsJoinedByString:@"\n"]);
}

static void QingcRefresh(void) {
    if (QingcDisabled()) {
        return;
    }
    @try {
        NSArray<UIWindow *> *wins = QingcAllWindows();
        // 先把 host 找出来，BuildReport 和 dump 都要用
        UIView *host = nil;
        for (UIWindow *w in wins) {
            host = QingcFindByClass(w, @"UIInputSetHostView", 0);
            if (host) {
                break;
            }
        }
        gHostView = host;
        NSString *text = QingcBuildReport(wins);
        UIWindow *kbWin = gKbWindow;

        // scene 优先用键盘窗口所在的那个：键盘弹出时横幅就在同一个 scene 里，一定看得见。
        UIWindowScene *scene = kbWin ? kbWin.windowScene : nil;
        if (!scene) {
            scene = QingcPickScene();
        }
        QingcBadgeShow(text, scene);
        QingcTraceHost(host);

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

        // 宿主快照：0.2.0 用 30 秒节流，结果每次落盘都是「host 高度 0 的空树」。
        // 本版改成「只要 host 在屏幕内且 y/h 与上次不同就 dump」，0.5 秒最小间隔。
        if (gHostView) {
            CGRect wf = QingcWinRect(gHostView);
            CGFloat screenH = [UIScreen mainScreen].bounds.size.height;
            BOOL shown = (wf.size.height > 50.0 &&
                          wf.origin.y > 60.0 &&
                          wf.origin.y + wf.size.height <= screenH + 1.0);
            if (shown) {
                NSString *key = [NSString stringWithFormat:@"%.0f/%.0f", wf.origin.y, wf.size.height];
                if ((!gLastDumpKey || ![gLastDumpKey isEqualToString:key]) &&
                    now - gLastFullDump > 0.5) {
                    gLastDumpKey = key;
                    gLastFullDump = now;
                    QingcDumpHost(host, [NSString stringWithFormat:@"shown %@", key]);
                }
            }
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
