//
//  KbState.xm
//  键盘扩展进程侧：读取几何，并且只在「键盘窗口自带的空隙」里给快捷栏腾位置。
//
//  两条铁律，都是真机日志换来的：
//  1. 绝不改输入视图的高度。_UIHostedWindow 的高度由系统决定，扩展进程顶高之后
//     窗口不会跟，多出来的部分直接掉到窗口外 —— 表现就是键盘底部按键被切掉
//     （18:08:54 日志：input=411 win=361，EXPAND CLIPPED）。
//  2. 只把键区在窗口内部往下挪。窗口比微信内容高出来的那段才是可用的地方：
//     18:08:54 那次窗口 361、微信内容 280，正好有 81pt。
//
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <unistd.h>
#import <math.h>
#import "QingcShared.h"

static NSString *const kLogTag = @"QingcKbState";

#pragma mark - View lookup

// 按类名片段做广度优先查找；不依赖具体类实例，微信改版只要名字还含片段就还能命中。
static UIView *qingc_findView(UIView *root, NSString *token, NSInteger maxDepth) {
    if (!root || token.length == 0) {
        return nil;
    }
    NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:root];
    NSMutableArray<NSNumber *> *depths = [NSMutableArray arrayWithObject:@(0)];
    NSUInteger index = 0;
    while (index < queue.count) {
        UIView *view = queue[index];
        NSInteger depth = depths[index].integerValue;
        index++;
        if (depth > maxDepth) {
            continue;
        }
        if ([NSStringFromClass([view class]) containsString:token]) {
            return view;
        }
        for (UIView *child in view.subviews) {
            [queue addObject:child];
            [depths addObject:@(depth + 1)];
        }
    }
    return nil;
}

// 候选词扫描：微信候选词不是 UILabel，所以「有没有文字」只能当参考，不能当可见判据。
static BOOL qingc_subtreeHasText(UIView *view, NSInteger depth) {
    if (!view || depth < 0) {
        return NO;
    }
    if ([view isKindOfClass:[UILabel class]]) {
        UILabel *label = (UILabel *)view;
        if (!label.hidden && label.alpha > 0.05 && label.text.length > 0) {
            return YES;
        }
    }
    if ([view isKindOfClass:[UITextView class]]) {
        UITextView *textView = (UITextView *)view;
        if (!textView.hidden && textView.text.length > 0) {
            return YES;
        }
    }
    for (UIView *child in view.subviews) {
        if (qingc_subtreeHasText(child, depth - 1)) {
            return YES;
        }
    }
    return NO;
}

static NSInteger qingc_candidateScore(UIView *view) {
    NSInteger score = 0;
    if (view.hidden || view.alpha < 0.05) {
        score -= 500;
    }
    CGFloat height = view.frame.size.height;
    CGFloat width = view.frame.size.width;
    if (height < 10.0 || width < 40.0) {
        score -= 300;
    }
    score += (NSInteger)(height * 4.0);
    score += (NSInteger)(width * 0.1);
    if (qingc_subtreeHasText(view, 4)) {
        score += 200;
    }
    return score;
}

static UIView *qingc_bestCandidate(UIView *root) {
    NSMutableArray<UIView *> *found = [NSMutableArray array];
    static const char *tokens[] = {"Candidate", "Suggestion", "Predict"};
    NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:root];
    NSUInteger index = 0;
    while (index < queue.count && index < 400) {
        UIView *view = queue[index++];
        NSString *name = NSStringFromClass([view class]);
        for (size_t i = 0; i < sizeof(tokens) / sizeof(tokens[0]); i++) {
            if ([name containsString:[NSString stringWithUTF8String:tokens[i]]]) {
                [found addObject:view];
                break;
            }
        }
        for (UIView *child in view.subviews) {
            [queue addObject:child];
        }
    }
    UIView *best = nil;
    NSInteger bestScore = NSIntegerMin;
    for (UIView *view in found) {
        NSInteger score = qingc_candidateScore(view);
        if (score > bestScore) {
            bestScore = score;
            best = view;
        }
    }
    return best;
}

static UIView *qingc_inputViewAncestor(UIView *view) {
    Class inputViewClass = NSClassFromString(@"UIInputView");
    Class controllerViewClass = [UIInputViewController class];
    UIView *cursor = view;
    while (cursor) {
        if (inputViewClass && [cursor isKindOfClass:inputViewClass]) {
            return cursor;
        }
        if (controllerViewClass && [cursor isKindOfClass:controllerViewClass]) {
            return cursor;
        }
        cursor = cursor.superview;
    }
    return nil;
}

#pragma mark - Hierarchy dump

// 键盘容器是唯一被证实可写的目录，所以「鱿鱼栏到底在不在键盘进程里」这件事
// 只能用键盘侧的日志回答。
static NSString *qingc_describeView(UIView *view) {
    CGRect frame = view.frame;
    return [NSString stringWithFormat:@"%@ (%.0f,%.0f,%.0f,%.0f)%@%@ a=%.2f sub=%lu",
            NSStringFromClass([view class]),
            frame.origin.x, frame.origin.y, frame.size.width, frame.size.height,
            view.hidden ? @" HIDDEN" : @"", view.clipsToBounds ? @" CLIP" : @"",
            view.alpha, (unsigned long)view.subviews.count];
}

static void qingc_dumpTree(NSMutableString *out, UIView *view, NSInteger depth,
                           NSInteger maxDepth, NSString *indent) {
    if (!view || depth > maxDepth || out.length > 14000) {
        return;
    }
    [out appendFormat:@"\n%@%@", indent, qingc_describeView(view)];
    NSString *next = [indent stringByAppendingString:@"  "];
    for (UIView *child in view.subviews) {
        qingc_dumpTree(out, child, depth + 1, maxDepth, next);
    }
}

static BOOL sDumpedBase = NO;
static BOOL sDumpedTyping = NO;

static void qingc_dumpOnce(UIView *inputView, NSString *reason) {
    NSMutableString *out = [NSMutableString stringWithFormat:@"=== %@ ===", reason];
    [out appendString:@"\n-- input view --"];
    qingc_dumpTree(out, inputView, 0, 7, @"");

    UIWindow *window = inputView.window;
    if (window) {
        [out appendFormat:@"\n-- window %@ frame=%@ level=%.0f --",
            NSStringFromClass([window class]), NSStringFromCGRect(window.frame), window.windowLevel];
        qingc_dumpTree(out, window, 0, 7, @"");
    } else {
        [out appendString:@"\n-- window nil --"];
    }

    UIWindowScene *scene = window.windowScene;
    [out appendFormat:@"\n-- scene windows=%lu --", (unsigned long)scene.windows.count];
    for (UIWindow *other in scene.windows) {
        if (other == window) {
            continue;
        }
        [out appendFormat:@"\n  %@ frame=%@ level=%.0f hidden=%d",
            NSStringFromClass([other class]), NSStringFromCGRect(other.frame),
            other.windowLevel, other.hidden ? 1 : 0];
        qingc_dumpTree(out, other, 0, 5, @"  ");
    }
    qingc_logLine(kLogTag, @"%@", out);
}

#pragma mark - Reporting

static CFAbsoluteTime sLastWrite = 0.0;
static NSString *sLastSignature = nil;
static BOOL sInReport = NO;

// 想给快捷栏开出的高度。只有窗口自带的空隙装得下、并且宿主侧确认已经抓到
// 快捷栏窗口，才真的开。宿主侧没抓到就别开，否则只是多一条空白色带。
static CGFloat sWantedGap = 0.0;
static BOOL sHostBarFound = NO;
static CFAbsoluteTime sHostBarAt = 0.0;
static BOOL sLoggedGapOpen = NO;
static BOOL sLoggedGapNone = NO;

static void qingc_reflow(UIView *panel, CGFloat barHeight, CGFloat gap) {
    if (!panel || barHeight < 8.0) {
        return;
    }
    CGFloat wantedY = barHeight + gap;
    CGRect frame = panel.frame;
    if (fabs(frame.origin.y - wantedY) > 0.5) {
        frame.origin.y = wantedY;
        panel.frame = frame;
    }
}

static void qingc_report(UIView *inputView) {
    if (!inputView || sInReport) {
        return;
    }
    sInReport = YES;

    UIView *bar = qingc_findView(inputView, @"TopBar", 4);
    UIView *panel = qingc_findView(inputView, @"KeyboardView", 4);
    if (!panel) {
        panel = qingc_findView(inputView, @"KeyPlane", 4);
    }
    UIView *content = qingc_findView(inputView, @"MainInput", 4);
    UIView *candidate = bar ? qingc_bestCandidate(bar) : qingc_bestCandidate(inputView);

    CGFloat barHeight = bar ? CGRectGetHeight(bar.frame) : 0.0;
    CGFloat panelHeight = panel ? CGRectGetHeight(panel.frame) : 0.0;
    CGFloat contentHeight = content ? CGRectGetHeight(content.frame) : 0.0;
    CGFloat windowHeight = inputView.window ? CGRectGetHeight(inputView.window.frame) : 0.0;

    // 窗口比微信内容高出来的那段，是唯一可以动用的空间。
    // 装不下就一点不动 —— 宁可没效果，也不能把键区推出窗口（那就是上一版被切掉的底排）。
    CGFloat slack = 0.0;
    if (windowHeight > 60.0 && contentHeight > 60.0) {
        slack = windowHeight - contentHeight;
    }
    CGFloat gap = 0.0;
    BOOL hostFresh = (sHostBarFound && (CFAbsoluteTimeGetCurrent() - sHostBarAt < 2.0));
    if (hostFresh && sWantedGap > 0.5 && barHeight >= 8.0 && panelHeight > 60.0 &&
        slack >= sWantedGap - 2.0 &&
        windowHeight + 2.0 >= barHeight + panelHeight + sWantedGap) {
        gap = sWantedGap;
    }
    if (gap > 0.5 && !sLoggedGapOpen) {
        sLoggedGapOpen = YES;
        qingc_logLine(kLogTag,
            @"GAP OPEN %.0fpt (window=%.0f content=%.0f slack=%.0f) — keys pushed down, nothing resized",
            gap, windowHeight, contentHeight, slack);
    }
    if (gap < 0.5 && !sLoggedGapNone && sDumpedBase) {
        sLoggedGapNone = YES;
        qingc_logLine(kLogTag,
            @"GAP NONE window=%.0f content=%.0f slack=%.0f hostBar=%d — layout left untouched",
            windowHeight, contentHeight, slack, sHostBarFound ? 1 : 0);
    }
    qingc_reflow(panel, barHeight, gap);

    CGFloat barY = bar ? CGRectGetMinY(bar.frame) : 0.0;
    CGFloat panelY = panel ? CGRectGetMinY(panel.frame) : 0.0;
    CGFloat inputHeight = CGRectGetHeight(inputView.bounds);

    BOOL candidateVisible = (candidate &&
                             !candidate.hidden &&
                             candidate.alpha > 0.05 &&
                             CGRectGetHeight(candidate.frame) > 10.0);
    BOOL candidateHasText = candidate ? qingc_subtreeHasText(candidate, 4) : NO;
    CGFloat candidateHeight = candidate ? CGRectGetHeight(candidate.frame) : 0.0;

    if (!sDumpedBase && barHeight >= 8.0 && inputHeight >= 180.0 && inputHeight < 620.0) {
        sDumpedBase = YES;
        qingc_dumpOnce(inputView, @"dump: idle keyboard layout");
    }
    if (!sDumpedTyping && candidateVisible) {
        sDumpedTyping = YES;
        qingc_dumpOnce(inputView, @"dump: candidate row visible");
    }

    NSString *signature = [NSString stringWithFormat:@"%.0f|%.0f|%.0f|%.0f|%.0f|%.0f|%.0f|%d|%.0f",
                           barHeight, barY, panelY, panelHeight, inputHeight, windowHeight,
                           contentHeight, candidateVisible ? 1 : 0, candidateHeight];
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if ([signature isEqualToString:sLastSignature] && now - sLastWrite < 0.5) {
        sInReport = NO;
        return;
    }
    if (now - sLastWrite < 0.08) {
        sInReport = NO;
        return;
    }

    NSDictionary *state = @{
        @"active": @YES,
        @"ts": @(now),
        @"barHeight": @(barHeight),
        @"barY": @(barY),
        @"candVisible": @(candidateVisible),
        @"candHeight": @(candidateHeight),
        @"panelY": @(panelY),
        @"panelHeight": @(panelHeight),
        @"inputHeight": @(inputHeight),
        @"windowHeight": @(windowHeight),
        @"contentHeight": @(contentHeight),
        @"gap": @(gap),
        @"screenW": @(UIScreen.mainScreen.bounds.size.width),
        @"screenH": @(UIScreen.mainScreen.bounds.size.height),
        @"pid": @(getpid()),
        @"bundle": [[NSBundle mainBundle] bundleIdentifier] ?: @"?",
    };
    qingc_stateWrite(state);
    qingc_notifyPost(kQingcNotifyKbShown);
    // 只有真开出了空隙才通知宿主侧搬快捷栏；重复发，防止它晚注册收不到。
    if (gap > 0.5) {
        qingc_notifyPost(kQingcNotifyKbExpanded);
    }

    sLastSignature = [signature copy];
    sLastWrite = now;
    sInReport = NO;

    qingc_logLine(kLogTag,
        @"KB bar=%.0f@%.0f cand=%d/%.0f txt=%d panel=%.0f@%.0f input=%.0f win=%.0f content=%.0f slack=%.0f gap=%.0f",
        barHeight, barY, candidateVisible ? 1 : 0, candidateHeight,
        candidateHasText ? 1 : 0,
        panelHeight, panelY, inputHeight, windowHeight, contentHeight, slack, gap);
}

/// 键盘从屏上收走时把状态清成 inactive，宿主侧据此把快捷栏放回键盘上方。
static void qingc_markInactive(void) {
    qingc_stateWrite(@{ @"active": @NO, @"ts": @(CFAbsoluteTimeGetCurrent()) });
    qingc_notifyPost(kQingcNotifyKbHidden);
    qingc_logLine(kLogTag, @"KB inactive");
}

#pragma mark - Hooks

// 控制器生命周期 + 微信自己的三个布局回调，覆盖到就只为「读到最新几何」。
@interface WBTopBar : UIView
@end

@interface WBKeyboardView : UIView
@end

@interface WBCandidateView : UIView
@end

// 这里刻意没有 UIInputView 的 setFrame / setBounds hook。
// 真机两次证明：扩展进程把输入视图顶高，_UIHostedWindow 不会跟，多出来的部分
// 直接落到窗口外，键区底排被切掉。高度这条路是死的，不再尝试。

%hook UIInputViewController

- (void)viewDidLayoutSubviews {
    %orig;
    qingc_report(self.view);
}

- (void)viewDidAppear:(BOOL)animated {
    %orig;
    qingc_report(self.view);
}

- (void)viewDidDisappear:(BOOL)animated {
    %orig;
    qingc_markInactive();
    sLastSignature = nil;
    sLoggedGapOpen = NO;
    sLoggedGapNone = NO;
}

%end

%hook WBTopBar

- (void)layoutSubviews {
    %orig;
    UIView *inputView = qingc_inputViewAncestor(self);
    if (inputView) {
        qingc_report(inputView);
    }
}

%end

%hook WBKeyboardView

- (void)layoutSubviews {
    %orig;
    UIView *inputView = qingc_inputViewAncestor(self);
    if (inputView) {
        qingc_report(inputView);
    }
}

%end

%hook WBCandidateView

- (void)layoutSubviews {
    %orig;
    UIView *inputView = qingc_inputViewAncestor(self);
    if (inputView) {
        qingc_report(inputView);
    }
}

%end

// 宿主侧信令的一次性闸门（block 内不能声明 static 变量）。
static BOOL sLoggedHbLoaded = NO;
static BOOL sLoggedHbBar = NO;
static BOOL sLoggedHbNone = NO;

%ctor {
    @autoreleasepool {
        NSString *bundleID = [[NSBundle mainBundle] bundleIdentifier] ?: @"?";
        NSString *processName = [[NSProcessInfo processInfo] processName] ?: @"unknown";

        // index：证明 filter 命中、dylib 已加载。永不清空。
        qingc_logLine(@"QingcKbState.index",
            @"INJECTED pid=%d proc=%@ bundle=%@ root=%@",
            getpid(), processName, bundleID, qingc_statePath());

        qingc_logReset(kLogTag);

        BOOL gapEnabled = qingc_prefBool(@"openGap", YES);
        sWantedGap = gapEnabled ? qingc_prefDouble(@"extenderHeight", 50.0) : 0.0;
        if (sWantedGap < 0.0 || sWantedGap > 120.0) {
            sWantedGap = 0.0;
        }

        qingc_logLine(kLogTag,
            @"=== QingcKbState loaded pid=%d proc=%@ bundle=%@ log=%@ state=%@ classes bar=%d panel=%d cand=%d wantGap=%.0f ===",
            getpid(), processName, bundleID,
            qingc_logPath(kLogTag), qingc_statePath(),
            NSClassFromString(@"WBTopBar") != Nil ? 1 : 0,
            NSClassFromString(@"WBKeyboardView") != Nil ? 1 : 0,
            NSClassFromString(@"WBCandidateView") != Nil ? 1 : 0,
            sWantedGap);

        // 宿主侧的存活与识别结果，通过 Darwin 通知回到键盘侧日志里。
        // 键盘容器是唯一确定可写的目录，所以「宿主侧到底有没有注入」这件事
        // 只能借这条通道在这里留下证据。
        qingc_notifyObserve(kQingcNotifyHbLoaded, ^{
            if (sLoggedHbLoaded) {
                return;
            }
            sLoggedHbLoaded = YES;
            qingc_logLine(kLogTag, @"HOST SIGNAL: host tweak injected (hb.loaded)");
        });
        qingc_notifyObserve(kQingcNotifyHbBar, ^{
            sHostBarFound = YES;
            sHostBarAt = CFAbsoluteTimeGetCurrent();
            if (sLoggedHbBar) {
                return;
            }
            sLoggedHbBar = YES;
            qingc_logLine(kLogTag, @"HOST SIGNAL: host found the shortcut bar (hb.bar) — gap allowed");
        });
        qingc_notifyObserve(kQingcNotifyHbNone, ^{
            if (sLoggedHbNone) {
                return;
            }
            sLoggedHbNone = YES;
            qingc_logLine(kLogTag, @"HOST SIGNAL: host injected but no bar window (hb.none)");
        });
    }
}
