//
//  HostBar.xm
//  宿主 App 进程侧：找到 SquidExtender 那条独立窗口，按键盘侧上报的候选栏高度给它定位。
//
//  为什么必须在宿主侧做：键盘扩展进程里只有 _UIHostedWindow 一个窗口（设备日志
//  WINDOWS count=1），鱿鱼栏由宿主侧绘制，键盘进程既看不到也改不到它的 frame。
//
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <unistd.h>
#import <math.h>
#import "QingcShared.h"

// 无 filter 的包会被注入到很多进程，每个进程单独一份详细日志，
// 否则互相 reset 会把彼此的记录清掉。
static NSString *sHostLogTag = @"QingcHostBar";

#pragma mark - Window access

// 不走 UIApplication 的强类型调用：本包无 filter，也会被注入 SpringBoard 这类
// 没有正常 UIApplication 生命周期的进程，全部用运行时取，拿不到就返回空。
static NSArray<UIWindow *> *qingc_allWindows(void) {
    NSMutableArray<UIWindow *> *result = [NSMutableArray array];

    Class appClass = NSClassFromString(@"UIApplication");
    if (appClass) {
        id app = nil;
        SEL sharedSel = NSSelectorFromString(@"sharedApplication");
        if ([appClass respondsToSelector:sharedSel]) {
            app = ((id (*)(id, SEL))objc_msgSend)(appClass, sharedSel);
        }
        if (app) {
            SEL windowsSel = NSSelectorFromString(@"windows");
            if ([app respondsToSelector:windowsSel]) {
                id windows = ((id (*)(id, SEL))objc_msgSend)(app, windowsSel);
                if ([windows isKindOfClass:[NSArray class]]) {
                    for (id window in (NSArray *)windows) {
                        if ([window isKindOfClass:[UIWindow class]] && ![(UIWindow *)window isHidden]) {
                            [result addObject:window];
                        }
                    }
                }
            }
            SEL scenesSel = NSSelectorFromString(@"connectedScenes");
            if ([app respondsToSelector:scenesSel]) {
                id scenes = ((id (*)(id, SEL))objc_msgSend)(app, scenesSel);
                if ([scenes isKindOfClass:[NSSet class]]) {
                    for (UIScene *scene in (NSSet *)scenes) {
                        if (![scene isKindOfClass:[UIWindowScene class]]) {
                            continue;
                        }
                        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
                            if (window && !window.isHidden && ![result containsObject:window]) {
                                [result addObject:window];
                            }
                        }
                    }
                }
            }
        }
    }
    return result;
}

#pragma mark - Keyboard frame

static CGFloat sKbTop = -1.0;
static CGFloat sKbHeight = 0.0;
static BOOL sKbFromNotification = NO;

static void qingc_observeKeyboard(void) {
    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    void (^handler)(NSNotification *) = ^(NSNotification *note) {
        NSDictionary *info = note.userInfo;
        CGRect end = [info[UIKeyboardFrameEndUserInfoKey] CGRectValue];
        CGFloat screenHeight = UIScreen.mainScreen.bounds.size.height;
        if (end.size.height < 40.0 || end.origin.y >= screenHeight - 1.0) {
            sKbFromNotification = NO;
            return;
        }
        sKbTop = CGRectGetMinY(end);
        sKbHeight = CGRectGetHeight(end);
        sKbFromNotification = YES;
    };
    for (NSString *name in @[UIKeyboardWillChangeFrameNotification,
                             UIKeyboardDidChangeFrameNotification,
                             UIKeyboardWillShowNotification,
                             UIKeyboardDidShowNotification]) {
        [center addObserverForName:name object:nil queue:[NSOperationQueue mainQueue] usingBlock:handler];
    }
    [center addObserverForName:UIKeyboardWillHideNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(__unused NSNotification *note) {
        sKbFromNotification = NO;
        sKbTop = -1.0;
    }];
}

// 通知没来（比如键盘一直复用、或高度被键盘侧改动后系统不发通知）时，
// 从窗口列表里认键盘宿主窗口。每一帧都重新取，保证跟随高度变化。
static BOOL qingc_adoptHostedWindow(NSArray<UIWindow *> *windows) {
    CGFloat screenHeight = UIScreen.mainScreen.bounds.size.height;
    CGFloat screenWidth = UIScreen.mainScreen.bounds.size.width;
    for (UIWindow *window in windows) {
        NSString *name = NSStringFromClass([window class]);
        if (![name containsString:@"Hosted"]) {
            continue;
        }
        CGRect frame = window.frame;
        if (frame.size.height < 160.0 || frame.size.height > screenHeight * 0.7) {
            continue;
        }
        if (frame.size.width < screenWidth * 0.8) {
            continue;
        }
        sKbTop = CGRectGetMinY(frame);
        sKbHeight = CGRectGetHeight(frame);
        sKbFromNotification = YES;
        return YES;
    }
    return sKbFromNotification;
}

#pragma mark - Bar detection

// 一条快捷栏的全部外形特征：整屏宽、浅条、贴在键盘顶边之上、层级不低于普通窗口。
// 特意不依赖类名——鱿鱼栏的窗口类是私有的，随版本会变。
static BOOL qingc_looksLikeBar(UIWindow *window, CGFloat kbTop, CGFloat screenWidth) {
    if (!window || window.isHidden || window.alpha < 0.1) {
        return NO;
    }
    CGRect frame = window.frame;
    CGFloat height = CGRectGetHeight(frame);
    if (height < 18.0 || height > 96.0) {
        return NO;
    }
    if (CGRectGetWidth(frame) < screenWidth * 0.9) {
        return NO;
    }
    if (window.windowLevel < UIWindowLevelNormal - 1.0) {
        return NO;
    }
    CGFloat bottom = CGRectGetMaxY(frame);
    // 允许它已经待在键盘矩形内部（那正是摆好之后的状态），
    // 但不能低到键区中段，也不能高到状态栏区域。
    if (bottom > kbTop + 260.0) {
        return NO;
    }
    if (bottom < kbTop - 320.0) {
        return NO;                // 太靠上，那是状态栏 / 导航栏区域
    }
    NSString *name = NSStringFromClass([window class]);
    for (NSString *skip in @[@"StatusBar", @"Keyboard", @"Alert", @"HUD", @"TextEffects", @"Accessibility"]) {
        if ([name containsString:skip]) {
            return NO;
        }
    }
    return YES;
}

#pragma mark - Scan loop

static NSString *sLastSignature = nil;
static CFAbsoluteTime sLastLog = 0.0;
static NSInteger sResetCount = 0;
// 键盘侧通过 Darwin 通知明确告知「已经在窗口空隙里开了位置」，只有那一刻才允许
// 把快捷栏搬进键盘；空隙关闭（键盘侧超过 1.5 秒没再确认）就搬回键盘上方。
static BOOL sKbExpanded = NO;
static CFAbsoluteTime sLastExpandedAt = 0.0;
// 我们有没有动过它的 frame。没动过就不要去动，免得把正常布局弄乱。
static BOOL sHasMoved = NO;
static CFAbsoluteTime sLastBarSignal = 0.0;

static void qingc_scan(void) {
    NSDictionary *state = qingc_stateRead();
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();

    // 键盘侧的状态文件只能落在它自己的沙盒里，宿主侧未必读得到。
    // 读不到也必须继续：候选栏那一行在微信上是固定 56pt，用默认值先摆正，
    // 等状态通了再换成真实值。只有键盘完全不在屏上时才停手。
    BOOL haveState = NO;
    CGFloat barHeight = 56.0;          // 微信工具栏 / 候选栏整行高度
    BOOL candidateVisible = NO;
    CGFloat candidateHeight = 0.0;
    CGFloat screenWidth = UIScreen.mainScreen.bounds.size.width;

    if (state) {
        BOOL active = [state[@"active"] boolValue];
        NSTimeInterval stamp = [state[@"ts"] doubleValue];
        if (active && now - stamp <= 5.0) {
            haveState = YES;
            CGFloat value = [state[@"barHeight"] doubleValue];
            if (value > 8.0) {
                barHeight = value;
            }
            candidateVisible = [state[@"candVisible"] boolValue];
            candidateHeight = [state[@"candHeight"] doubleValue];
            CGFloat width = [state[@"screenW"] doubleValue];
            if (width > 100.0) {
                screenWidth = width;
            }
        }
    }

    NSArray<UIWindow *> *windows = qingc_allWindows();
    if (!qingc_adoptHostedWindow(windows)) {
        if (now - sLastLog > 2.0) {
            sLastLog = now;
            qingc_logLine(sHostLogTag, @"HOST keyboard not on screen (windows=%lu state=%d)",
                          (unsigned long)windows.count, haveState ? 1 : 0);
        }
        return;
    }

    UIWindow *best = nil;
    NSMutableString *dump = [NSMutableString string];
    for (NSUInteger i = 0; i < windows.count; i++) {
        UIWindow *window = windows[i];
        CGRect frame = window.frame;
        BOOL looksLikeBar = qingc_looksLikeBar(window, sKbTop, screenWidth);
        [dump appendFormat:@"\n    W%lu %@ f=(%.0f,%.0f,%.0f,%.0f) lvl=%.0f hid=%d a=%.2f v=%lu%@",
         (unsigned long)i,
         NSStringFromClass([window class]),
         frame.origin.x, frame.origin.y, frame.size.width, frame.size.height,
         window.windowLevel,
         window.isHidden ? 1 : 0,
         window.alpha,
         (unsigned long)window.subviews.count,
         looksLikeBar ? @"  << BAR" : @""];
        if (looksLikeBar && !best) {
            best = window;
        }
    }

    // 先把「认没认出快捷栏」告诉键盘侧：它据此决定要不要在窗口空隙里开位。
    // 必须放在摆放门禁之前，否则会变成「等开位才发信号、键盘侧等信号才开位」的死锁。
    if (now - sLastBarSignal > 0.5) {
        sLastBarSignal = now;
        qingc_notifyPost(best ? kQingcNotifyHbBar : kQingcNotifyHbNone);
    }

    // 候选栏那一行就是微信的 WBTopBar（空闲态图标行 / 打字态候选词行，都是 56）。
    // 键盘侧只有在窗口自带空隙装得下时才会开位；开了就把快捷栏放进
    // kbTop + 56 这条空隙里（候选栏下方、键区上方），空隙关了再搬回键盘上方。
    BOOL forcePlace = qingc_prefBool(@"forcePlace", NO);
    if (sKbExpanded && (now - sLastExpandedAt > 1.5)) {
        sKbExpanded = NO;
    }
    BOOL gapOpen = sKbExpanded || forcePlace;
    CGFloat targetY = gapOpen ? (sKbTop + barHeight) : (sKbTop - barHeight);
    if (!gapOpen && !sHasMoved) {
        if (now - sLastLog > 3.0) {
            sLastLog = now;
            qingc_logLine(sHostLogTag,
                @"HOST wait: no gap opened by the keyboard yet (h=%.0f bar=%.0f) — bar untouched",
                sKbHeight, barHeight);
        }
        return;
    }

    NSString *signature = [NSString stringWithFormat:@"%.0f|%.0f|%d|%d|%.0f|%@|%@",
                           sKbTop, barHeight, haveState ? 1 : 0,
                           candidateVisible ? 1 : 0, candidateHeight,
                           best ? NSStringFromClass([best class]) : @"-",
                           best ? NSStringFromCGRect(best.frame) : @"-"];
    if ([signature isEqualToString:sLastSignature] && now - sLastLog < 3.0) {
        return;
    }
    sLastSignature = [signature copy];
    sLastLog = now;

    NSMutableString *report = [NSMutableString stringWithFormat:
        @"HOST kb=(top=%.0f h=%.0f) bar=%.0f src=%@ cand=%d/%.0f windows=%lu%@",
        sKbTop, sKbHeight, barHeight,
        haveState ? @"state" : @"default",
        candidateVisible ? 1 : 0, candidateHeight,
        (unsigned long)windows.count, dump];
    if (best) {
        [report appendFormat:@"\n    BAR FOUND %@ frame=%@ -> target y=%.0f (%@) covers=%.0fpt",
         NSStringFromClass([best class]), NSStringFromCGRect(best.frame),
         targetY, gapOpen ? @"inside gap" : @"above keyboard", barHeight];
        qingc_probeSet(@"barFound",
            [NSString stringWithFormat:@"proc=%@ class=%@ from=%.0f to=%.0f kb=%.0f bar=%.0f",
             [[NSProcessInfo processInfo] processName],
             NSStringFromClass([best class]),
             CGRectGetMinY(best.frame), targetY, sKbTop, barHeight]);
    } else {
        [report appendString:@"\n    BAR not found in this process"];
        qingc_probeSet(@"barMissing",
            [NSString stringWithFormat:@"proc=%@ kb=%.0f windows=%lu",
             [[NSProcessInfo processInfo] processName], sKbTop, (unsigned long)windows.count]);
    }

    BOOL autoPlace = qingc_prefBool(@"autoPlace", YES);
    double offset = qingc_prefDouble(@"autoPlaceOffset", 0.0);
    if (!autoPlace) {
        [report appendString:@"\n    MODE probe (autoPlace=NO, nothing moved)"];
        qingc_logLine(sHostLogTag, @"%@", report);
        return;
    }
    if (!best) {
        [report appendString:@"\n    MODE place requested but no bar to move"];
        qingc_logLine(sHostLogTag, @"%@", report);
        return;
    }

    CGRect frame = best.frame;
    CGFloat wantedY = targetY + (CGFloat)offset;
    if (fabs(CGRectGetMinY(frame) - wantedY) > 1.5) {
        frame.origin.y = wantedY;
        best.frame = frame;
        sResetCount = 0;
        sHasMoved = YES;
        [report appendFormat:@"\n    MOVED -> y=%.0f", wantedY];
    } else if (fabs(CGRectGetMinY(best.frame) - wantedY) > 1.5) {
        // 刚写完就被宿主改回去，说明这条 window 的坐标不归我们管。
        sResetCount++;
        [report appendFormat:@"\n    RESET x%ld (host rewrote frame back to y=%.0f)",
         (long)sResetCount, CGRectGetMinY(best.frame)];
    }
    qingc_logLine(sHostLogTag, @"%@", report);
}

#pragma mark - Entry

%ctor {
    @autoreleasepool {
        NSString *processName = [[NSProcessInfo processInfo] processName] ?: @"unknown";
        NSString *bundleID = [[NSBundle mainBundle] bundleIdentifier] ?: @"?";

        // index 日志：每个被注入的进程都追加一行，永不清空。
        // 只要这个文件里出现任意一行，就证明 plist 的 filter 生效、dylib 真的加载了。
        qingc_logLine(@"QingcHostBar.index",
            @"INJECTED pid=%d proc=%@ bundle=%@ root=%@",
            getpid(), processName, bundleID, qingc_statePath());

        // 探针：写系统偏好域，用户在 Filza 里打开
        // /var/mobile/Library/Preferences/com.qingc.hostprobe.plist 就能看到
        // 哪些进程被注入，不必去翻每个 App 容器的 UUID 目录。
        qingc_probeSet([NSString stringWithFormat:@"injected-%@", processName],
                       [NSString stringWithFormat:@"pid=%d bundle=%@", getpid(), bundleID]);

        // 宿主侧被注入这件事，键盘侧看不到它的日志（沙盒只允许写自己容器），
        // 所以用 Darwin 通知把「我活着」送回键盘进程，写进键盘那份日志里。
        qingc_notifyPost(kQingcNotifyHbLoaded);
        qingc_notifyObserve(kQingcNotifyKbExpanded, ^{
            sKbExpanded = YES;
            sLastExpandedAt = CFAbsoluteTimeGetCurrent();
        });
        qingc_notifyObserve(kQingcNotifyKbHidden, ^{
            sKbExpanded = NO;
        });

        sHostLogTag = [NSString stringWithFormat:@"QingcHostBar-%@", processName];

        // 只做一件事，绝不能拖慢任何进程：判定不是常规 App 宿主就直接返回。
        if ([[[NSBundle mainBundle] bundlePath] hasSuffix:@".appex"]) {
            qingc_logLine(sHostLogTag, @"skip: appex process");
            return;
        }
        if (!NSClassFromString(@"UIApplication") || !NSClassFromString(@"UIWindow")) {
            qingc_logLine(sHostLogTag, @"skip: no UIKit app host");
            return;
        }

        qingc_logLine(sHostLogTag, @"=== host pid=%d proc=%@ bundle=%@ state=%@ ===",
                      getpid(), processName, bundleID, qingc_statePath());

        dispatch_async(dispatch_get_main_queue(), ^{
            qingc_observeKeyboard();

            dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                                             dispatch_get_main_queue());
            uint64_t interval = (uint64_t)(0.12 * NSEC_PER_SEC);
            dispatch_source_set_timer(timer,
                                      dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                                      interval,
                                      (uint64_t)(0.02 * NSEC_PER_SEC));
            dispatch_source_set_event_handler(timer, ^{
                @autoreleasepool {
                    qingc_scan();
                }
            });
            dispatch_resume(timer);
        });
    }
}
