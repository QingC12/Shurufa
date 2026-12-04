//
//  KbState.xm
//  键盘扩展进程侧：只读取几何，不修改微信的任何视图。
//
//  这一层唯一的工作，是把「候选栏（=微信工具栏那一行）现在多高、在键盘第几行」
//  写进共享状态文件。键盘矩形在屏幕上的坐标由宿主侧自己取（宿主进程里能拿到
//  _UIHostedWindow 的真实 frame，扩展进程拿不到）。
//
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <unistd.h>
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

// 候选行有多份实例（微信留了一个 0×0 的隐藏占位），按「在屏 + 有文字 + 够高」打分择优。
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

#pragma mark - Reporting

static CFAbsoluteTime sLastWrite = 0.0;
static NSString *sLastSignature = nil;
static BOOL sInReport = NO;

// 让位：键盘整体加高 sExpandHeight，键区下推同样距离，空出一条给鱿鱼栏。
// 只对当前这个输入视图实例生效（弱引用比对），不碰微信其它视图。
static __weak UIView *sTargetInputView = nil;
static CGFloat sExpandHeight = 0.0;
static BOOL sInReflow = NO;
// 微信给的原始高度，只锚定一次。之后无论它写 280 还是已经放大过的 330，
// 输出永远是 base + sExpandHeight，从根上杜绝逐帧累积。
static CGFloat sBaseHeight = 0.0;
static BOOL sBaseLocked = NO;

static void qingc_reflow(UIView *panel, CGFloat barHeight) {
    if (!panel || sInReflow || barHeight < 8.0) {
        return;
    }
    sInReflow = YES;
    // expand 被关掉时也走这里，把键区推回原位，不留半截空隙。
    CGFloat wantedY = barHeight + (sExpandHeight > 0.5 ? sExpandHeight : 0.0);
    CGRect frame = panel.frame;
    if (fabs(frame.origin.y - wantedY) > 0.5) {
        frame.origin.y = wantedY;
        panel.frame = frame;
    }
    sInReflow = NO;
}

// 上一版把「窗口 = 输入 + 81」当成了正常值，实际真机是 window == input。
// 结果加载瞬间那帧（输入视图整屏 932、窗口也 932）被误判成系统拒绝，
// 直接把 sExpandHeight 清成 0 —— 整个进程再也不加高，表现就是「没效果、恢复默认」。
//
// 正确判据只有一条：加高之后窗口有没有跟着长。窗口高度 < 输入视图高度，
// 说明内容被裁，立刻撤回；否则就是生效了。加载瞬间那帧高度不可信，直接跳过。
static NSInteger sClipSamples = 0;
static BOOL sLoggedClip = NO;
static BOOL sLoggedOk = NO;

static void qingc_checkExpand(CGFloat inputHeight, CGFloat windowHeight) {
    if (sExpandHeight <= 0.5 || windowHeight <= 0.0) {
        return;
    }
    // 只评价真实键盘的几何。932 那种整屏尺寸是控制器还没被塞进键盘窗口时的样子。
    if (inputHeight < 180.0 || inputHeight > 620.0) {
        return;
    }
    if (windowHeight + 4.0 >= inputHeight) {
        sClipSamples = 0;
        if (!sLoggedOk && sBaseLocked && inputHeight >= sBaseHeight + sExpandHeight - 2.0) {
            sLoggedOk = YES;
            qingc_logLine(kLogTag,
                @"EXPAND OK base=%.0f -> input=%.0f win=%.0f (+%.0f accepted)",
                sBaseHeight, inputHeight, windowHeight, sExpandHeight);
        }
        return;
    }
    // 动画中窗口会比内容慢一两帧，连续三次才算真被裁。
    sClipSamples++;
    if (sClipSamples < 3) {
        return;
    }
    sExpandHeight = 0.0;
    sBaseLocked = NO;
    if (!sLoggedClip) {
        sLoggedClip = YES;
        qingc_logLine(kLogTag,
            @"EXPAND CLIPPED input=%.0f win=%.0f, window did not follow; reverted",
            inputHeight, windowHeight);
    }
}

#pragma mark - Hierarchy dump

// 键盘容器是唯一被证实可写的目录，所以「鱿鱼栏到底在不在键盘进程里」这件事
// 只能用键盘侧的日志回答。这里把输入视图与整个键盘窗口按帧打印一次，
// 有非 WB* 的视图就能直接看到它的类名与父视图。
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
    UIView *candidate = bar ? qingc_bestCandidate(bar) : qingc_bestCandidate(inputView);

    if (!sTargetInputView) {
        sTargetInputView = inputView;
    }
    CGFloat barHeight = bar ? CGRectGetHeight(bar.frame) : 0.0;
    CGFloat inputHeight = CGRectGetHeight(inputView.bounds);
    // 键盘宿主窗口的高度：系统是否接受「输入视图变高」全看这个值跟不跟。
    CGFloat windowHeight = inputView.window ? CGRectGetHeight(inputView.window.frame) : 0.0;
    qingc_checkExpand(inputHeight, windowHeight);
    qingc_reflow(panel, barHeight);

    CGFloat barY = bar ? CGRectGetMinY(bar.frame) : 0.0;
    CGFloat panelY = panel ? CGRectGetMinY(panel.frame) : 0.0;
    CGFloat panelHeight = panel ? CGRectGetHeight(panel.frame) : 0.0;

    // 微信的候选词不是 UILabel（是自绘/文本图层），带 text 判定会让 cand 永远是 0。
    // 只按几何判：有高度、没隐藏、没透明 = 候选行在屏上。空闲态高度是 0，天然区分。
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

    NSString *signature = [NSString stringWithFormat:@"%.0f|%.0f|%.0f|%.0f|%.0f|%.0f|%d|%.0f",
                           barHeight, barY, panelY, panelHeight, inputHeight, windowHeight,
                           candidateVisible ? 1 : 0, candidateHeight];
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
        @"screenW": @(UIScreen.mainScreen.bounds.size.width),
        @"screenH": @(UIScreen.mainScreen.bounds.size.height),
        @"pid": @(getpid()),
        @"bundle": [[NSBundle mainBundle] bundleIdentifier] ?: @"?",
    };
    qingc_stateWrite(state);
    qingc_notifyPost(kQingcNotifyKbShown);
    // 重复发：宿主侧可能比键盘侧晚注册观察者，一次发不到就永远收不到。
    if (sLoggedOk) {
        qingc_notifyPost(kQingcNotifyKbExpanded);
    }

    sLastSignature = [signature copy];
    sLastWrite = now;
    sInReport = NO;

    qingc_logLine(kLogTag,
        @"KB bar=%.0f@%.0f cand=%d/%.0f txt=%d panel=%.0f@%.0f input=%.0f win=%.0f base=%.0f exp=%.0f screen=%.0fx%.0f",
        barHeight, barY, candidateVisible ? 1 : 0, candidateHeight,
        candidateHasText ? 1 : 0,
        panelHeight, panelY, inputHeight, windowHeight,
        sBaseHeight, sExpandHeight,
        UIScreen.mainScreen.bounds.size.width, UIScreen.mainScreen.bounds.size.height);
}

/// 键盘从屏上收走时把状态清成 inactive，宿主侧据此停止摆放快捷栏。
static void qingc_markInactive(void) {
    qingc_stateWrite(@{ @"active": @NO, @"ts": @(CFAbsoluteTimeGetCurrent()) });
    qingc_notifyPost(kQingcNotifyKbHidden);
    qingc_logLine(kLogTag, @"KB inactive");
}

#pragma mark - Hooks

// 控制器生命周期 + 微信自己的两个布局回调，三处覆盖到，只为「读到最新几何」。
@interface WBTopBar : UIView
@end

@interface WBKeyboardView : UIView
@end

@interface WBCandidateView : UIView
@end

// UIInputView 已经由 UIKit 的头文件带进来了，这里不能再声明一遍。

// 键盘高度唯一的合法入口：微信每次布局都会写 inputView 的 frame。
// 这里把输出固定成「原始高度 + sExpandHeight」，base 只锚定一次。
// 上一版用「记住上次写出去的值」来判断是否已被放大，结果在多个输入视图
// 对象之间来回切换时反复重置，累加成 +100（照抄成 380）。
%hook UIInputView

- (void)setFrame:(CGRect)frame {
    if (sExpandHeight <= 0.5 || (UIView *)self != sTargetInputView) {
        %orig(frame);
        return;
    }
    CGFloat height = frame.size.height;
    // 932 是加载瞬间的整屏尺寸，不能当成键盘高度锁定成基准（上一版就是这么错的）。
    if (height < 180.0 || height > 700.0) {
        %orig(frame);
        return;
    }
    if (!sBaseLocked) {
        sBaseHeight = height;
        sBaseLocked = YES;
    }
    frame.size.height = sBaseHeight + sExpandHeight;
    %orig(frame);
}

%end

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
    // 每次重新弹出都从偏好重取一次，并清掉「被裁」的结论，
    // 这样上一轮失败不会把后面所有会话一起废掉。
    BOOL expand = qingc_prefBool(@"expandKeyboard", YES);
    sExpandHeight = expand ? qingc_prefDouble(@"extenderHeight", 50.0) : 0.0;
    if (sExpandHeight < 0.0 || sExpandHeight > 120.0) {
        sExpandHeight = 0.0;
    }
    sBaseLocked = NO;
    sClipSamples = 0;
    sLoggedClip = NO;
    sLoggedOk = NO;
    sLastSignature = nil;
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

        BOOL expand = qingc_prefBool(@"expandKeyboard", YES);
        sExpandHeight = expand ? qingc_prefDouble(@"extenderHeight", 50.0) : 0.0;
        if (sExpandHeight < 0.0 || sExpandHeight > 120.0) {
            sExpandHeight = 0.0;
        }

        qingc_logLine(kLogTag,
            @"=== QingcKbState loaded pid=%d proc=%@ bundle=%@ log=%@ state=%@ classes bar=%d panel=%d cand=%d expand=%.0f ===",
            getpid(), processName, bundleID,
            qingc_logPath(kLogTag), qingc_statePath(),
            NSClassFromString(@"WBTopBar") != Nil ? 1 : 0,
            NSClassFromString(@"WBKeyboardView") != Nil ? 1 : 0,
            NSClassFromString(@"WBCandidateView") != Nil ? 1 : 0,
            sExpandHeight);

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
            if (sLoggedHbBar) {
                return;
            }
            sLoggedHbBar = YES;
            qingc_logLine(kLogTag, @"HOST SIGNAL: host found the shortcut bar (hb.bar)");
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
