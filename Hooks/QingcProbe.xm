//
//  QingcProbe.xm  ·  全局键盘栏 · 注入判据探针 0.1.6
//
//  为什么换载体：
//  0.1.6 四个标记文件全是 0KB、四条横幅一条都没出现 —— 连普通 App 都注入不进去。
//  把 9.1.0（能加载）和 0.1.6（不能加载）的 deb 并排比对，根因只有一处：
//  9.1.0 的 plist 是 {'Filter': {'Bundles': [...]}}，0.1.6 写成了 {'Bundles': [...]}，
//  **丢了顶层 Filter 这一层**。MobileSubstrate / ElleKit 只读 Filter 字典，
//  没有这一层就等于过滤器为空 —— 静默跳过，不报错，不加载。
//  0.1.7 把四份 plist 全部补回 Filter 外层，其余代码一行没动。
//  但「写文件」本身就是可能被沙盒拦住的那一环，所以四个 0KB 分不清两件事：
//    ① dylib 没被注入（代码一行没跑）
//    ② dylib 被注入了，但文件 / cfprefsd 两条写入通道都被拒
//  这一版加了一条**零文件系统依赖**的通道：直接在屏幕上画一条横幅。
//  只要 dylib 被执行，横幅就会出现——不需要任何权限，眼睛就能验证。
//
//  四份探针（一次安装同时验）：
//    A  { Executables: SpringBoard }            → 红条
//    B  { Bundles: com.apple.springboard }      → 橙条
//    D  { Bundles: com.apple.Preferences }      → 绿条（设置 App，注入引擎对照）
//    E  { Bundles: com.tencent.xin }            → 蓝条（微信 App，注入引擎对照）
//
//  D / E 是刻意设计的对照：它们是普通 App，启动即新进程，**不需要 Respring**。
//  所以判据是：
//    D 或 E 出现横幅、A/B 没有 → 我们的包能注入 App，只是注入不进 SpringBoard
//    四条横幅全都没有          → 我们的包压根没被注入引擎接管（跟过滤器无关）
//    A 或 B 出现横幅           → SpringBoard 注入是通的，可以直接进阶段 1
//
//  横幅：屏幕顶部 26pt 高的色条，不可触摸（userInteractionEnabled = NO），
//  不抢 key window（只 hidden = NO，不 makeKeyAndVisible），不 hook 任何方法。
//
//  兜底标记文件仍然写：/var/jb/tmp/qingc_A.txt（B/D/E 同构）
//  逃生阀：/var/mobile/qingc_global.off 存在即完全不做事
//
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <stdarg.h>
#import <unistd.h>
#import <sys/stat.h>

#define QC_VERSION      @"0.1.7"
#define QC_LOG_MAX      (192 * 1024)
#define QC_MAX_NODES    400

#ifndef QC_VARIANT
#define QC_VARIANT 1
#endif

#if QC_VARIANT == 2
#define QC_TAG      @"B"
#define QC_MARK     @"/var/jb/tmp/qingc_B.txt"
#define QC_FULL     0
#define QC_R 1.0
#define QC_G 0.55
#define QC_B 0.0
#elif QC_VARIANT == 3
#define QC_TAG      @"D"
#define QC_MARK     @"/var/jb/tmp/qingc_D.txt"
#define QC_FULL     0
#define QC_R 0.10
#define QC_G 0.65
#define QC_B 0.30
#elif QC_VARIANT == 4
#define QC_TAG      @"E"
#define QC_MARK     @"/var/jb/tmp/qingc_E.txt"
#define QC_FULL     0
#define QC_R 0.15
#define QC_G 0.45
#define QC_B 0.95
#else
#define QC_TAG      @"A"
#define QC_MARK     @"/var/jb/tmp/qingc_A.txt"
#define QC_FULL     1
#define QC_R 0.90
#define QC_G 0.15
#define QC_B 0.15
#endif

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

static NSString *QingcWho(void) {
    return [NSString stringWithFormat:@"bundle=%@ exec=%@",
            [[NSBundle mainBundle] bundleIdentifier] ?: @"nil",
            [[NSProcessInfo processInfo] processName] ?: @"nil"];
}

#pragma mark - 偏好域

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
    [report appendFormat:@"ENV %@ %@\n", QingcEnvLine(), QingcWho()];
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

static void QingcMark(void) {
    NSString *name = QC_MARK.lastPathComponent;
    NSString *line = [NSString stringWithFormat:
                      @"variant=%@ ver=%@ pid=%d %@ ts=%.0f %@\n",
                      QC_TAG, QC_VERSION, getpid(), QingcWho(),
                      CFAbsoluteTimeGetCurrent(), QingcEnvLine()];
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

#pragma mark - 可见横幅（零权限通道）

// 这一条是本版的核心：不写文件、不碰偏好域，只在屏幕上画一条色条。
// 能不能画出来，只取决于「dylib 的构造函数有没有被执行」。
static UIWindow *gBadge = nil;

static void QingcBadgeNow(void) {
    @try {
        if (gBadge) {
            gBadge.hidden = NO;
            return;
        }
        id app = (id)[UIApplication sharedApplication];
        if (!app) {
            return;
        }
        id scene = nil;
        if ([app respondsToSelector:@selector(connectedScenes)]) {
            id scenes = [app connectedScenes];
            for (id s in (id)scenes) {
                if (![s isKindOfClass:NSClassFromString(@"UIWindowScene")]) {
                    continue;
                }
                if (!scene) {
                    scene = s;
                }
                if ([s respondsToSelector:@selector(activationState)] &&
                    [s activationState] == 0) {   // UISceneActivationStateForegroundActive
                    scene = s;
                    break;
                }
            }
        }
        if (!scene && [app respondsToSelector:@selector(windows)]) {
            for (id w in (id)[app windows]) {
                if ([w isKindOfClass:[UIWindow class]] && ((UIWindow *)w).windowScene) {
                    scene = ((UIWindow *)w).windowScene;
                    break;
                }
            }
        }
        if (!scene) {
            return;
        }

        CGRect bounds = [scene respondsToSelector:@selector(coordinateSpace)]
                        ? [((id)scene) coordinateSpace].bounds
                        : [UIScreen mainScreen].bounds;
        UIColor *color = [UIColor colorWithRed:QC_R green:QC_G blue:QC_B alpha:0.92];

        gBadge = [[UIWindow alloc] initWithFrame:CGRectMake(0, 0, bounds.size.width, 26)];
        gBadge.windowScene = (UIWindowScene *)scene;
        gBadge.windowLevel = UIWindowLevelStatusBar + 1;
        gBadge.backgroundColor = color;
        gBadge.userInteractionEnabled = NO;   // 触摸穿透，不挡任何操作
        gBadge.rootViewController = [[UIViewController alloc] init];
        gBadge.rootViewController.view.backgroundColor = color;
        gBadge.rootViewController.view.userInteractionEnabled = NO;

        UILabel *label = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, bounds.size.width, 26)];
        label.text = [NSString stringWithFormat:@"  QINGC %@ · %@ · %@",
                      QC_TAG, QC_VERSION,
                      [[NSProcessInfo processInfo] processName] ?: @"?"];
        label.textColor = [UIColor whiteColor];
        label.backgroundColor = [UIColor clearColor];
        label.font = [UIFont boldSystemFontOfSize:12.5];
        [gBadge.rootViewController.view addSubview:label];

        // 只 hidden = NO，不 makeKeyAndVisible：绝不去抢 SpringBoard 的 key window
        gBadge.hidden = NO;

        QingcLog(@"badge shown variant=%@ scene=%@ W=%.0f",
                 QC_TAG, NSStringFromClass([(id)scene class]), bounds.size.width);
    } @catch (NSException *e) {
        QingcLog(@"badge exception: %@", e.reason);
    }
}

static void QingcBadge(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            QingcBadgeNow();
        });
        return;
    }
    QingcBadgeNow();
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

#pragma mark - 入口

__attribute__((constructor))
static void QingcInit(void) {
    // 第一句：写标记文件（可能被沙盒拒，所以它不是唯一证据）
    QingcMark();

    QingcPrefSetNow(QCKey(@"loaded"),
                    [NSString stringWithFormat:@"variant=%@ ver=%@ pid=%d %@",
                     QC_TAG, QC_VERSION, getpid(), QingcWho()]);

    if (QingcDisabled()) {
        QingcPrefSetNow(QCKey(@"disabled"), @"1");
        NSLog(@"[QingcGlobal%@] disabled by /var/mobile/qingc_global.off", QC_TAG);
        return;
    }

    QingcLog(@"\n=== QingcProbe %@ variant=%@ loaded pid=%d %@ ===",
             QC_VERSION, QC_TAG, getpid(), QingcWho());
    QingcLog(@"env = %@", QingcEnvLine());

    // 立刻排一次横幅（1.5s 后，等 App / SpringBoard 的首帧场景就绪），
    // 之后每 4 秒补一次，共 6 次 —— 只补不删，保证用户能看见。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        QingcBadge();
        for (int i = 1; i <= 6; i++) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(i * 4.0 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                QingcBadge();
            });
        }
    });

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (QingcDisabled()) {
            return;
        }
        QingcClassCensus();
        QingcScan(0);
#if QC_FULL
        // 只有 A 跑满 12 轮 + 键盘通知，其余变体只扫一次
        for (int i = 1; i <= 12; i++) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                         (int64_t)(i * 2.5 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                QingcScan(i);
            });
        }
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
