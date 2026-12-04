#import "QingcWeTypeBareViewTools.h"
#import "QingcWeTypeBarePaths.h"
#import "QingcWeTypeBareConfig.h"
#import <objc/runtime.h>
#import <objc/message.h>
#import <mach-o/dyld.h>
#import <math.h>
#import <string.h>

#pragma mark - Logging

NSString *qingc_wetypebare_logFilePath(void) {
    // Keyboard extensions run in their own sandbox. /var/jb/tmp is the preferred
    // shared spot (easy to open in Filza); if the sandbox denies it, fall back to
    // the extension's own temp/Documents directory. Resolve once per process.
    static NSString *resolved = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSMutableArray<NSString *> *candidates = [NSMutableArray array];
        [candidates addObject:qingc_wetypebare_resourcePath(@"/tmp/QingcWeTypeBare.log")];
        [candidates addObject:[NSTemporaryDirectory() stringByAppendingPathComponent:@"QingcWeTypeBare.log"]];
        [candidates addObject:[NSHomeDirectory() stringByAppendingPathComponent:@"Documents/QingcWeTypeBare.log"]];
        NSFileManager *fm = [NSFileManager defaultManager];
        for (NSString *path in candidates) {
            if (path.length == 0) {
                continue;
            }
            [fm createDirectoryAtPath:[path stringByDeletingLastPathComponent]
                withIntermediateDirectories:YES attributes:nil error:NULL];
            if (![fm fileExistsAtPath:path]) {
                if (![fm createFileAtPath:path contents:nil attributes:nil]) {
                    continue;
                }
            }
            resolved = [path copy];
            break;
        }
    });
    return resolved ?: qingc_wetypebare_resourcePath(@"/tmp/QingcWeTypeBare.log");
}

static void qingc_wetypebare_writeLog(NSString *message) {
    NSString *path = qingc_wetypebare_logFilePath();
    NSFileManager *fm = [NSFileManager defaultManager];
    // Cap the file so repeated keyboard sessions cannot grow it without bound.
    NSDictionary *attributes = [fm attributesOfItemAtPath:path error:NULL];
    if (attributes && [attributes fileSize] > 512 * 1024) {
        [@"=== log truncated ===\n" writeToFile:path atomically:YES
                                      encoding:NSUTF8StringEncoding error:NULL];
    }
    NSString *line = [NSString stringWithFormat:@"%@ %@\n",
        [NSDateFormatter localizedStringFromDate:[NSDate date]
                                      dateStyle:NSDateFormatterNoStyle
                                      timeStyle:NSDateFormatterMediumStyle], message];
    NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:path];
    if (!handle) {
        [[NSFileManager defaultManager] createFileAtPath:path contents:nil attributes:nil];
        handle = [NSFileHandle fileHandleForWritingAtPath:path];
    }
    if (!handle) {
        return;
    }
    @try {
        [handle seekToEndOfFile];
        [handle writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
    } @finally {
        [handle closeFile];
    }
}

void qingc_wetypebare_logMessage(NSString *message) {
    qingc_wetypebare_writeLog(message);
}

#pragma mark - Hierarchy dump

static NSString *qingc_wetypebare_indent(NSUInteger level) {
    NSMutableString *result = [NSMutableString string];
    for (NSUInteger i = 0; i < level; i++) {
        [result appendString:@"  "];
    }
    return result;
}

// remaining < 0 means unlimited depth.
static void qingc_wetypebare_dumpView(UIView *view, NSUInteger level,
                                      NSInteger remaining, NSMutableString *output) {
    if (!view) {
        return;
    }
    CGRect frame = view.frame;
    [output appendFormat:@"%@%@ frame=(%.1f,%.1f,%.1f,%.1f) hidden=%d alpha=%.2f tag=%ld\n",
        qingc_wetypebare_indent(level),
        NSStringFromClass([view class]),
        frame.origin.x, frame.origin.y, frame.size.width, frame.size.height,
        view.hidden ? 1 : 0,
        view.alpha,
        (long)view.tag];
    if (remaining == 0) {
        [output appendFormat:@"%@  ...\n", qingc_wetypebare_indent(level)];
        return;
    }
    for (UIView *subview in view.subviews) {
        qingc_wetypebare_dumpView(subview, level + 1, remaining < 0 ? -1 : remaining - 1, output);
    }
}

static void qingc_wetypebare_dumpRoot(UIView *rootView, NSInteger maxDepth, NSString *title) {
    if (!rootView) {
        return;
    }
    NSMutableString *output = [NSMutableString string];
    [output appendFormat:@"===== %@ =====\n", title];
    [output appendFormat:@"root=%@ bounds=(%.1f,%.1f)\n",
        NSStringFromClass([rootView class]),
        rootView.bounds.size.width, rootView.bounds.size.height];
    qingc_wetypebare_dumpView(rootView, 0, maxDepth, output);
    [output appendString:@"===== end =====\n"];
    qingc_wetypebare_writeLog(output);
}

void qingc_wetypebare_dumpHierarchyForView(UIView *rootView) {
    qingc_wetypebare_dumpRoot(rootView, -1, @"QingcWeTypeBare view dump");
}

void qingc_wetypebare_dumpWithWindow(UIView *view, NSString *reason) {
    if (!view) {
        return;
    }
    qingc_wetypebare_writeLog([NSString stringWithFormat:@"--- dump: %@ ---", reason ?: @"?"]);
    qingc_wetypebare_dumpRoot(view, -1, @"input view");
    UIWindow *window = view.window;
    if (window && (UIView *)window != view) {
        qingc_wetypebare_dumpRoot(window, 8,
            [NSString stringWithFormat:@"window (%@)", NSStringFromClass([window class])]);
    }
}

#pragma mark - Window enumeration

// Every window reachable from the keyboard process. UIWindowScene is public and
// available in app extensions, which is what a keyboard extension is; a bar that
// lives in its own window still belongs to the same scene.
static NSArray<UIWindow *> *qingc_wetypebare_allWindows(UIWindow *keyboardWindow) {
    NSMutableArray<UIWindow *> *result = [NSMutableArray array];
    if (keyboardWindow) {
        [result addObject:keyboardWindow];
    }
    UIWindowScene *scene = keyboardWindow.windowScene;
    if (scene) {
        for (UIWindow *window in scene.windows) {
            if (window && ![result containsObject:window]) {
                [result addObject:window];
            }
        }
    }
    return result;
}

#pragma mark - Class name helpers

// Class names come from the live view tree (WBTopBar / WBKeyboardView /
// WBCandidateView on WeType 5.x), so lookup is by C string and never allocates.
static const char *qingc_wetypebare_className(UIView *view) {
    if (!view) {
        return "";
    }
    const char *name = class_getName(object_getClass(view));
    return name ? name : "";
}

static BOOL qingc_wetypebare_classHas(UIView *view, const char *token) {
    const char *name = qingc_wetypebare_className(view);
    return name[0] != '\0' && strstr(name, token) != NULL;
}

static UIView *qingc_wetypebare_findView(UIView *root, const char *token, NSInteger depth) {
    if (!root || depth < 0) {
        return nil;
    }
    if (qingc_wetypebare_classHas(root, token)) {
        return root;
    }
    for (UIView *subview in root.subviews) {
        UIView *hit = qingc_wetypebare_findView(subview, token, depth - 1);
        if (hit) {
            return hit;
        }
    }
    return nil;
}

// WeType keeps two candidate views under the bar: an empty placeholder at
// (0,0,0,0) that stays hidden, and the real row. Picking the first match meant
// always picking the placeholder, so the tweak concluded "no candidates", kept the
// bar at zero height and clipped the real row away (device log: the placeholder
// comes first in the subview order). Score by what is actually on screen instead
// of by position in the tree.
static CGFloat qingc_wetypebare_candidateScore(UIView *view) {
    if (!view) {
        return -10000.0;
    }
    CGRect frame = view.frame;
    CGFloat score = frame.size.height * 4.0 + frame.size.width * 0.1;
    if (view.hidden) {
        score -= 500.0;
    }
    if (view.alpha <= 0.05) {
        score -= 500.0;
    }
    return score;
}

static UIView *qingc_wetypebare_bestCandidate(UIView *root, NSInteger depth, UIView *best) {
    if (!root || depth < 0) {
        return best;
    }
    static const char *tokens[] = {"Candidate", "Suggestion", "Predict", "Assist", "InputTip"};
    for (unsigned int i = 0; i < sizeof(tokens) / sizeof(tokens[0]); i++) {
        if (qingc_wetypebare_classHas(root, tokens[i])) {
            if (!best ||
                qingc_wetypebare_candidateScore(root) > qingc_wetypebare_candidateScore(best)) {
                best = root;
            }
            break;
        }
    }
    for (UIView *subview in root.subviews) {
        best = qingc_wetypebare_bestCandidate(subview, depth - 1, best);
    }
    return best;
}

#pragma mark - Structural fallback

// Fallback for a future build that renames the classes: the key panel is the
// tallest near-full-width view, and the bar is the shallow full-width view that
// sits directly above it.
static UIView *qingc_wetypebare_findKeyPanel(UIView *root, CGFloat rootWidth) {
    UIView *best = nil;
    CGFloat bestArea = 0.0;
    NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:root];
    while (queue.count > 0) {
        UIView *view = queue.firstObject;
        [queue removeObjectAtIndex:0];
        CGRect frame = view.frame;
        if (!view.hidden && frame.size.height >= 150.0 &&
            frame.size.width >= rootWidth * 0.8 &&
            frame.size.width <= rootWidth * 1.05) {
            CGFloat area = frame.size.width * frame.size.height;
            if (area > bestArea) {
                bestArea = area;
                best = view;
            }
        }
        [queue addObjectsFromArray:view.subviews];
    }
    return best;
}

static UIView *qingc_wetypebare_findBarAbove(UIView *keyPanel) {
    UIView *parent = keyPanel.superview;
    if (!parent) {
        return nil;
    }
    UIView *best = nil;
    for (UIView *sibling in parent.subviews) {
        if (sibling == keyPanel || sibling.hidden) {
            continue;
        }
        CGRect frame = sibling.frame;
        if (frame.size.height < 18.0 || frame.size.height > 100.0) {
            continue;
        }
        if (frame.size.width < parent.bounds.size.width * 0.5) {
            continue;
        }
        if (CGRectGetMaxY(frame) > CGRectGetMinY(keyPanel.frame) + 2.0) {
            continue;
        }
        if (!best || CGRectGetMinY(frame) < CGRectGetMinY(best.frame)) {
            best = sibling;
        }
    }
    return best;
}

#pragma mark - Preferences

static BOOL qingc_wetypebare_flag(QingcWeTypeBareConfig *config, NSString *key, BOOL fallback) {
    id value = [config qingc_wetypebare_valueForKey:key defaultValue:@(fallback)];
    return [value respondsToSelector:@selector(boolValue)] ? [value boolValue] : fallback;
}

#pragma mark - View classification

// True when the subtree carries real text. WeType rebuilds the word container on
// almost every keystroke, so identity is useless here: what has to survive is
// whatever currently holds the words.
static BOOL qingc_wetypebare_subtreeHasText(UIView *view, NSInteger depth) {
    if (!view || depth < 0) {
        return NO;
    }
    if ([view isKindOfClass:[UILabel class]]) {
        NSString *text = ((UILabel *)view).text;
        if (text.length > 0) {
            return YES;
        }
    } else if ([view isKindOfClass:[UITextView class]] ||
               [view isKindOfClass:[UITextField class]]) {
        return YES;
    }
    for (UIView *subview in view.subviews) {
        if (qingc_wetypebare_subtreeHasText(subview, depth - 1)) {
            return YES;
        }
    }
    return NO;
}

// Toolbar chrome: the icon strip, the branding button, the emoji shortcut, the
// expand arrow, the tip bubble. All of them are small, carry no text and are
// either a control, an image view, or a class named *Button / *ToolBar / *Tips.
static BOOL qingc_wetypebare_isChrome(UIView *view) {
    if (!view) {
        return NO;
    }
    if (qingc_wetypebare_classHas(view, "ToolBar") ||
        qingc_wetypebare_classHas(view, "Toolbar") ||
        qingc_wetypebare_classHas(view, "Tips")) {
        return YES;
    }
    if (qingc_wetypebare_subtreeHasText(view, 3)) {
        return NO;
    }
    CGRect frame = view.frame;
    if (frame.size.width < 1.0 || frame.size.height < 1.0) {
        return NO;
    }
    if (frame.size.width > 80.0 || frame.size.height > 80.0) {
        return NO;
    }
    if ([view isKindOfClass:[UIImageView class]]) {
        return YES;
    }
    if ([view isKindOfClass:[UIControl class]]) {
        return YES;
    }
    if (qingc_wetypebare_classHas(view, "Button")) {
        return YES;
    }
    return NO;
}

// Inside the candidate strip keep every branch that holds words and hide the
// chrome around it.
static void qingc_wetypebare_isolateCandidateList(UIView *candidateView) {
    if (!candidateView || candidateView.subviews.count == 0) {
        return;
    }
    BOOL anyText = NO;
    for (UIView *child in candidateView.subviews) {
        if (qingc_wetypebare_subtreeHasText(child, 6)) {
            anyText = YES;
            break;
        }
    }
    if (!anyText) {
        return;
    }
    for (UIView *child in candidateView.subviews) {
        child.hidden = !qingc_wetypebare_subtreeHasText(child, 6);
    }
}

#pragma mark - Toolbar removal

static CGFloat sWidthHint = 0.0;
static CGFloat sBarBand = 0.0;          // pure toolbar height (56 on this device)

static NSString *sLastSummary = nil;
static BOOL sLoggedNoBar = NO;
static BOOL sDumpedTyping = NO;
static BOOL sDumpedInitial = NO;
static BOOL sLoggedOldPackage = NO;

// Settling: WeType animates its height while the keyboard appears (device log:
// input 232 -> 280 -> 325 -> 361 in one session). Acting on those frames is what
// left the symbol column half laid out and made the keyboard look like it
// flickered, so a geometry has to be seen twice, at least 40 ms apart, before it
// is touched.
static NSString *sPendingSignature = nil;
static CFAbsoluteTime sPendingSince = 0.0;

// Windows other than the hosted keyboard window: a third-party keyboard bar
// (SquidExtender) lives in its own window, which is why it never shows up in the
// input view's tree.
static BOOL sProbedWindows = NO;
static UIWindow *sExtenderWindow = nil;
static CGFloat sExtenderHeight = 0.0;
static CGFloat sExtenderOriginalY = 0.0;
static BOOL sExtenderMoved = NO;

// The keyboard animates in during the first second of a session. Frames from
// that window are only acted on once they repeat, which is what keeps the symbol
// column from being frozen half laid out.
static CFAbsoluteTime sSessionStart = 0.0;

void qingc_wetypebare_beginSession(void) {
    sSessionStart = CFAbsoluteTimeGetCurrent();
}

static void qingc_wetypebare_setHeight(UIView *view, CGFloat height) {
    if (!view || !isfinite(height) || height < 0.0) {
        return;
    }
    CGRect frame = view.frame;
    if (fabs(frame.size.height - height) < 0.5) {
        return;
    }
    frame.size.height = height;
    view.frame = frame;
}

// Two copies of this tweak in one process fight over the same views. Detect any
// other already-loaded WeTypeBare dylib by image name, so the check works no
// matter which package it came from.
static const char *qingc_wetypebare_foreignCopy(void) {
    uint32_t count = _dyld_image_count();
    for (uint32_t i = 0; i < count; i++) {
        const char *name = _dyld_get_image_name(i);
        if (!name || strstr(name, "WeTypeBare") == NULL) {
            continue;
        }
        if (strstr(name, "QingcWeTypeBare") != NULL) {
            continue;
        }
        return name;
    }
    return NULL;
}

// A layout is trustworthy only when the container agrees with itself: the input
// view is exactly as tall as its content view, and the container is not shorter
// than bar + panel. The key panel's own y is deliberately NOT part of this test:
// after the bar collapses, WeType moves the bar for a candidate row without
// moving the panel (the panel y is ours to write), and requiring the two to match
// deadlocked the tweak — the device log showed one apply at open and then nothing
// for the whole typing session, i.e. candidates never came back.
static BOOL qingc_wetypebare_geometrySettled(CGFloat barHeight, CGFloat panelY,
                                             CGFloat panelHeight, CGFloat mainHeight,
                                             CGFloat inputHeight) {
    if (fabs(inputHeight - mainHeight) > 2.0) {
        return NO;
    }
    if (mainHeight + 2.0 < barHeight + panelHeight) {
        return NO;
    }
    return YES;
}

static NSString *sLastGateSkip = nil;

// Some third-party keyboards add their shortcut bar in a second window of this
// process (it is absent from the hosted window's tree). Probe once, log every
// window so the answer is on record either way, and remember the candidate.
static void qingc_wetypebare_probeWindows(UIWindow *keyboardWindow) {
    if (sProbedWindows || !keyboardWindow) {
        return;
    }
    sProbedWindows = YES;

    NSArray<UIWindow *> *windows = qingc_wetypebare_allWindows(keyboardWindow);
    NSMutableString *report = [NSMutableString stringWithFormat:
        @"WINDOWS count=%lu keyboard=%@ frame=(%.0f,%.0f,%.0f,%.0f) level=%.0f",
        (unsigned long)windows.count, NSStringFromClass([keyboardWindow class]),
        keyboardWindow.frame.origin.x, keyboardWindow.frame.origin.y,
        keyboardWindow.frame.size.width, keyboardWindow.frame.size.height,
        keyboardWindow.windowLevel];
    CGFloat keyboardWidth = keyboardWindow.bounds.size.width;
    CGFloat keyboardTop = CGRectGetMinY(keyboardWindow.frame);
    UIWindow *looseCandidate = nil;

    for (UIWindow *window in windows) {
        CGRect frame = window.frame;
        [report appendFormat:@"\n  %@ frame=(%.0f,%.0f,%.0f,%.0f) level=%.0f hidden=%d alpha=%.2f views=%lu",
            NSStringFromClass([window class]),
            frame.origin.x, frame.origin.y, frame.size.width, frame.size.height,
            window.windowLevel, window.hidden ? 1 : 0, window.alpha,
            (unsigned long)window.subviews.count];
        if (window == keyboardWindow || window.hidden || window.alpha < 0.05) {
            continue;
        }
        // A shortcut bar is a wide, shallow strip.
        if (frame.size.height < 24.0 || frame.size.height > 88.0) {
            continue;
        }
        if (frame.size.width < keyboardWidth * 0.5) {
            continue;
        }
        if (!looseCandidate) {
            looseCandidate = window;
        }
        // Never touch a system window: only strips that are not named like the
        // keyboard, the text effects layer or the status bar are considered.
        if (qingc_wetypebare_classHas(window, "Keyboard") ||
            qingc_wetypebare_classHas(window, "TextEffects") ||
            qingc_wetypebare_classHas(window, "StatusBar") ||
            qingc_wetypebare_classHas(window, "Remote")) {
            continue;
        }
        // Strict: the strip must sit directly above the keyboard window, which is
        // where a bar that cannot live inside the keyboard ends up.
        if (!sExtenderWindow && CGRectGetMaxY(frame) <= keyboardTop + 2.0) {
            sExtenderWindow = window;
            sExtenderHeight = frame.size.height;
            sExtenderOriginalY = frame.origin.y;
        }
    }
    qingc_wetypebare_writeLog(report);

    if (sExtenderWindow) {
        qingc_wetypebare_writeLog([NSString stringWithFormat:
            @"EXTENDER window above keyboard: %@ frame=(%.0f,%.0f,%.0f,%.0f) level=%.0f h=%.0f",
            NSStringFromClass([sExtenderWindow class]),
            sExtenderWindow.frame.origin.x, sExtenderWindow.frame.origin.y,
            sExtenderWindow.frame.size.width, sExtenderWindow.frame.size.height,
            sExtenderWindow.windowLevel, sExtenderHeight]);
        qingc_wetypebare_dumpRoot(sExtenderWindow, 4, @"extender window tree");
    } else if (looseCandidate) {
        qingc_wetypebare_writeLog([NSString stringWithFormat:
            @"EXTENDER window found but not above the keyboard: %@ frame=(%.0f,%.0f,%.0f,%.0f); "
            @"leaving it alone",
            NSStringFromClass([looseCandidate class]),
            looseCandidate.frame.origin.x, looseCandidate.frame.origin.y,
            looseCandidate.frame.size.width, looseCandidate.frame.size.height]);
        qingc_wetypebare_dumpRoot(looseCandidate, 3, @"extender candidate tree");
    } else {
        qingc_wetypebare_writeLog(@"EXTENDER window: none in this process "
                                  @"(bar is drawn by the host app; it cannot be moved from here)");
    }
}

CGFloat qingc_wetypebare_applyToInputView(UIView *inputView) {
    if (!inputView) {
        return 0.0;
    }
    QingcWeTypeBareConfig *config = [QingcWeTypeBareConfig qingc_wetypebare_shared];
    if (![config qingc_wetypebare_isEnabled]) {
        return 0.0;
    }
    // Escape hatch: leave WeType's own toolbar completely untouched.
    if (qingc_wetypebare_flag(config, @"keepToolbar", NO)) {
        return 0.0;
    }
    BOOL keepCandidates = qingc_wetypebare_flag(config, @"keepCandidates", YES);
    BOOL hideExtras = qingc_wetypebare_flag(config, @"hideExtraButtons", YES);
    BOOL relocateExtender = qingc_wetypebare_flag(config, @"relocateExtender", YES);

    if (!sLoggedOldPackage) {
        const char *foreign = qingc_wetypebare_foreignCopy();
        if (foreign) {
            sLoggedOldPackage = YES;
            qingc_wetypebare_writeLog([NSString stringWithFormat:
                @"DUPLICATE TWEAK: another WeTypeBare dylib is loaded here (%s); "
                @"uninstall the old package and respring", foreign]);
        }
    }

    // 1. Locate the pieces. Class names first (verified on device), structure second.
    UIView *topBar = qingc_wetypebare_findView(inputView, "TopBar", 6);
    UIView *mainView = topBar.superview;
    UIView *keyPanel = mainView ? qingc_wetypebare_findView(mainView, "KeyboardView", 3) : nil;

    if (!topBar || !keyPanel) {
        UIView *panel = qingc_wetypebare_findKeyPanel(inputView, inputView.bounds.size.width);
        UIView *bar = panel ? qingc_wetypebare_findBarAbove(panel) : nil;
        if (panel && bar) {
            topBar = bar;
            keyPanel = panel;
            mainView = bar.superview ?: panel.superview;
        }
    }
    if (!topBar || !keyPanel || !mainView) {
        if (!sLoggedNoBar) {
            sLoggedNoBar = YES;
            qingc_wetypebare_writeLog(@"NO BAR: top bar or key panel not found, tweak idle");
        }
        return 0.0;
    }
    sLoggedNoBar = NO;

    CGFloat viewWidth = inputView.bounds.size.width;
    CGFloat barHeight = topBar.frame.size.height;
    CGFloat panelHeight = keyPanel.frame.size.height;
    CGFloat panelY = keyPanel.frame.origin.y;
    CGFloat mainHeight = mainView.frame.size.height;
    CGFloat inputHeight = inputView.bounds.size.height;

    if (keyPanel.frame.size.width < viewWidth * 0.5 ||
        (barHeight < 8.0 && sBarBand <= 0.0)) {
        return 0.0;
    }

    // Orientation / width change invalidates every captured value.
    if (fabs(viewWidth - sWidthHint) > 1.0) {
        sWidthHint = viewWidth;
        sBarBand = 0.0;
        sPendingSignature = nil;
    }

    qingc_wetypebare_probeWindows(inputView.window);

    // 2. Decide whether this frame may be touched. A settled frame is one whose
    //    pieces agree (key panel right under the bar, input view as tall as its
    //    content, container not shorter than bar + panel). WeType animates all of
    //    that while the keyboard appears, and acting on those frames is what left
    //    the symbol column half laid out; during the animation window a frame also
    //    has to repeat before the frames are written.
    NSString *signature = [NSString stringWithFormat:@"%.0f|%.0f|%.0f|%.0f",
        barHeight, panelY, mainHeight, inputHeight];
    BOOL settled = qingc_wetypebare_geometrySettled(barHeight, panelY, panelHeight,
                                                    mainHeight, inputHeight);
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (sSessionStart <= 0.0) {
        sSessionStart = now;
    }
    BOOL warming = (now - sSessionStart < 1.5);
    BOOL confirmed = !warming;
    if (warming && settled) {
        if ([signature isEqualToString:sPendingSignature]) {
            confirmed = (now - sPendingSince >= 0.04);
        } else {
            sPendingSignature = [signature copy];
            sPendingSince = now;
        }
    }

    // 3. What does the bar still have to show? Candidate words, if any.
    UIView *candidateView = qingc_wetypebare_bestCandidate(topBar, 4, nil);
    if (!candidateView) {
        candidateView = qingc_wetypebare_bestCandidate(mainView, 5, nil);
    }

    CGFloat textBarHeight = 0.0;
    UIView *textChild = nil;
    for (UIView *child in topBar.subviews) {
        if (child.hidden || child == candidateView) {
            continue;
        }
        if (!qingc_wetypebare_subtreeHasText(child, 4)) {
            continue;
        }
        if (child.frame.size.height > textBarHeight) {
            textBarHeight = child.frame.size.height;
            textChild = child;
        }
    }

    BOOL candidateVisible = (candidateView && !candidateView.hidden &&
                             candidateView.alpha > 0.05 &&
                             candidateView.frame.size.height > 4.0);
    CGFloat candidateHeight = candidateVisible ? candidateView.frame.size.height : 0.0;

    if (barHeight >= 8.0 && textBarHeight < 1.0 && !candidateVisible) {
        sBarBand = (sBarBand <= 0.0) ? barHeight : MIN(sBarBand, barHeight);
    }
    BOOL unrecognisedRow = (sBarBand > 0.0 && barHeight > sBarBand + 4.0 &&
                            textBarHeight < 1.0 && !candidateVisible);

    BOOL contentVisible = (candidateVisible || textBarHeight > 0.5 || unrecognisedRow);
    if (contentVisible && !sDumpedTyping) {
        sDumpedTyping = YES;
        qingc_wetypebare_dumpWithWindow(inputView, @"typing layout (candidate row / grown bar)");
    }
    if (!sDumpedInitial) {
        sDumpedInitial = YES;
        qingc_wetypebare_dumpHierarchyForView(inputView);
    }

    // 4. Kill the chrome: icon strip, branding button, emoji shortcut, tip bubble.
    if (hideExtras) {
        for (UIView *child in topBar.subviews) {
            if (child == candidateView || child == textChild) {
                continue;
            }
            if (qingc_wetypebare_isChrome(child)) {
                child.hidden = YES;
            }
        }
        for (UIView *child in mainView.subviews) {
            if (child == topBar || child == keyPanel) {
                continue;
            }
            if (candidateView && [candidateView isDescendantOfView:child]) {
                continue;
            }
            if (qingc_wetypebare_isChrome(child)) {
                child.hidden = YES;
            }
        }
        qingc_wetypebare_isolateCandidateList(candidateView);
    }

    // 5. The bar keeps only what it must show: the candidate row, or nothing.
    CGFloat targetBar = 0.0;
    if (keepCandidates) {
        targetBar = MAX(textBarHeight, candidateHeight);
    }
    if (unrecognisedRow && keepCandidates) {
        targetBar = barHeight;
    }

    // 6. Reflow inside the container. No height is written on the input view or on
    //    WBMainInputView any more: WeType owns them, and every write was answered
    //    with its own value (device log: we asked 280, it restored 325), which is
    //    what made the keyboard jump and pushed the bottom key row out of bounds.
    //    Icon hiding above already ran, so an unsettled frame still shows an empty
    //    strip instead of the icon row.
    if (!settled || !confirmed) {
        // A silent skip here is how the candidate row stayed hidden for a whole
        // session once; every distinct refusal is on record now.
        NSString *skip = [NSString stringWithFormat:@"GATE skip settled=%d confirmed=%d "
            @"bar=%.0f y=%.0f panel=%.0f main=%.0f input=%.0f cand=%d/%.0f",
            settled ? 1 : 0, confirmed ? 1 : 0,
            barHeight, panelY, panelHeight, mainHeight, inputHeight,
            candidateVisible ? 1 : 0, candidateHeight];
        if (![skip isEqualToString:sLastGateSkip]) {
            sLastGateSkip = [skip copy];
            qingc_wetypebare_writeLog(skip);
        }
        return 0.0;
    }
    sLastGateSkip = nil;
    topBar.clipsToBounds = (targetBar <= 0.5);
    if (!unrecognisedRow) {
        qingc_wetypebare_setHeight(topBar, targetBar);

        CGFloat wantedPanelY = targetBar;
        if (relocateExtender && sExtenderWindow) {
            CGFloat slack = mainHeight - targetBar - panelHeight;
            BOOL fits = (targetBar <= 0.5 && slack >= sExtenderHeight - 2.0);
            CGRect windowFrame = sExtenderWindow.frame;
            if (fits) {
                // Park the shortcut bar in the space WeType's toolbar used to take
                // and drop the keys under it; nothing else changes size.
                CGFloat wantedY = inputView.window.frame.origin.y + targetBar;
                if (fabs(windowFrame.origin.y - wantedY) > 1.0) {
                    windowFrame.origin.y = wantedY;
                    sExtenderWindow.frame = windowFrame;
                    sExtenderMoved = YES;
                    qingc_wetypebare_writeLog([NSString stringWithFormat:
                        @"EXTENDER moved into keyboard: y %.0f -> %.0f h=%.0f",
                        sExtenderOriginalY, wantedY, sExtenderHeight]);
                }
                wantedPanelY = targetBar + sExtenderHeight;
            } else if (sExtenderMoved) {
                // A candidate row leaves no room under it, so the bar goes back
                // above the keyboard rather than covering the words.
                if (fabs(windowFrame.origin.y - sExtenderOriginalY) > 1.0) {
                    windowFrame.origin.y = sExtenderOriginalY;
                    sExtenderWindow.frame = windowFrame;
                    qingc_wetypebare_writeLog([NSString stringWithFormat:
                        @"EXTENDER returned above keyboard: y -> %.0f", sExtenderOriginalY]);
                }
                sExtenderMoved = NO;
            }
        }
        if (fabs(panelY - wantedPanelY) > 0.5) {
            CGRect frame = keyPanel.frame;
            frame.origin.y = wantedPanelY;
            keyPanel.frame = frame;
            panelY = wantedPanelY;
        }
        if (textChild && fabs(textChild.frame.origin.y) > 0.5) {
            CGRect frame = textChild.frame;
            frame.origin.y = 0.0;
            textChild.frame = frame;
        }
        if (candidateVisible && fabs(candidateView.frame.origin.y) > 0.5) {
            CGRect frame = candidateView.frame;
            frame.origin.y = 0.0;
            candidateView.frame = frame;
        }
    }

    // 7. Log only on state change; layout fires many times per keystroke.
    NSString *summary = [NSString stringWithFormat:
        @"APPLY bar=%.0f->%.0f text=%.0f cand=%d/%.0f panel=%.0f y=%.0f main=%.0f "
        @"input=%.0f ext=%d/%.0f slack=%.0f",
        barHeight, targetBar, textBarHeight,
        candidateVisible ? 1 : 0, candidateHeight,
        panelHeight, panelY, mainHeight, inputHeight,
        sExtenderWindow ? 1 : 0, sExtenderHeight,
        mainHeight - targetBar - panelHeight];
    if (![summary isEqualToString:sLastSummary]) {
        sLastSummary = [summary copy];
        qingc_wetypebare_writeLog(summary);
    }
    return 0.0;
}
