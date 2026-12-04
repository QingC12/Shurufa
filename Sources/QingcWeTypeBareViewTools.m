#import "QingcWeTypeBareViewTools.h"
#import "QingcWeTypeBarePaths.h"
#import "QingcWeTypeBareConfig.h"
#import <objc/runtime.h>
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

// The candidate strip is named differently per keyboard mode (9-key pinyin vs
// 26-key English vs suggestions), so several tokens are accepted.
static UIView *qingc_wetypebare_findCandidateView(UIView *root) {
    static const char *tokens[] = {"Candidate", "Suggestion", "Predict", "Assist", "InputTip"};
    for (unsigned int i = 0; i < sizeof(tokens) / sizeof(tokens[0]); i++) {
        UIView *view = qingc_wetypebare_findView(root, tokens[i], 4);
        if (view) {
            return view;
        }
    }
    return nil;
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

// Geometry of the untouched keyboard, captured once per orientation. WeType
// animates its height while the keyboard appears, so only the tallest values are
// trustworthy; the difference between them is the constant bottom margin.
static CGFloat sWidthHint = 0.0;
static CGFloat sBarBand = 0.0;
static CGFloat sBaseInputH = 0.0;
static CGFloat sBaseMainH = 0.0;
static CGFloat sBottomExtra = -1.0;

static NSString *sLastSummary = nil;
static BOOL sLoggedNoBar = NO;
static BOOL sDumpedTyping = NO;
static BOOL sDumpedInitial = NO;

// Resizing the containers is opt-in. WeType recomputes them on its own when the
// bar height changes (device log: main 280 -> 269 right after the bar collapsed),
// so the corrections are capped per bar state: converge or stop, never ping-pong.
static CGFloat sCorrectionBarState = -1.0;
static NSInteger sCorrections = 0;
static BOOL sLoggedCorrectionCap = NO;
static BOOL sLoggedOldPackage = NO;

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
    // The container resize stays enabled but is capped: WeType already computes the
    // same target on its own, so one correction is normally enough, and giving up
    // after three keeps a hostile layout from turning into a visible loop.
    BOOL collapseHeight = qingc_wetypebare_flag(config, @"collapseHeight", YES);
    BOOL hideExtras = qingc_wetypebare_flag(config, @"hideExtraButtons", YES);

    // Two copies of this tweak in one process fight over the same views; the older
    // one hides the candidate list, which shows up as "candidates vanish".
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

    // A zero-height bar is our own collapsed state and must stay processable, but
    // a zero-height bar before any baseline was seen means the layout is still
    // being built.
    if (keyPanel.frame.size.width < viewWidth * 0.5 ||
        (barHeight < 8.0 && sBarBand <= 0.0)) {
        return 0.0;
    }

    // Orientation / width change invalidates every captured value.
    if (fabs(viewWidth - sWidthHint) > 1.0) {
        sWidthHint = viewWidth;
        sBarBand = 0.0;
        sBaseInputH = 0.0;
        sBaseMainH = 0.0;
        sBottomExtra = -1.0;
    }

    // 2. What does the bar still have to show? Candidate words, if any.
    UIView *candidateView = qingc_wetypebare_findView(topBar, "Candidate", 3);
    if (!candidateView) {
        candidateView = qingc_wetypebare_findCandidateView(mainView);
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

    // The pure toolbar row is the shortest bar ever seen without candidate text.
    if (barHeight >= 8.0 && textBarHeight < 1.0 && !candidateVisible) {
        sBarBand = (sBarBand <= 0.0) ? barHeight : MIN(sBarBand, barHeight);
    }
    // The bar grew but nothing inside carries text: WeType is showing a row this
    // tweak does not recognise. Keep its own height rather than clip the content.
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

    // 3. Kill the chrome: icon strip, branding button, emoji shortcut, tip bubble.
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

    // 4. A clean layout is the only one safe to reflow: the key panel sits right
    //    under the bar and the container has no slack. Anything else is a
    //    transition frame, and reflowing those is what made the keyboard flicker.
    BOOL untouched = (fabs(panelY - barHeight) <= 2.0);
    if (untouched) {
        sBaseInputH = MAX(sBaseInputH, inputHeight);
        sBaseMainH = MAX(sBaseMainH, mainHeight);
        if (sBaseInputH > sBaseMainH + 8.0) {
            sBottomExtra = sBaseInputH - sBaseMainH;
        }
    }

    CGFloat targetBar = 0.0;
    if (keepCandidates) {
        targetBar = MAX(textBarHeight, candidateHeight);
    }
    if (unrecognisedRow && keepCandidates) {
        targetBar = barHeight;
    }

    CGFloat reclaimed = 0.0;
    if (untouched) {
        topBar.clipsToBounds = YES;
        qingc_wetypebare_setHeight(topBar, targetBar);

        if (!unrecognisedRow && fabs(panelY - targetBar) > 0.5) {
            CGRect frame = keyPanel.frame;
            frame.origin.y = targetBar;
            keyPanel.frame = frame;
            panelY = targetBar;
        }
        if (textChild && !unrecognisedRow && fabs(textChild.frame.origin.y) > 0.5) {
            CGRect frame = textChild.frame;
            frame.origin.y = 0.0;
            textChild.frame = frame;
        }
        if (candidateVisible && fabs(candidateView.frame.origin.y) > 0.5) {
            CGRect frame = candidateView.frame;
            frame.origin.y = 0.0;
            candidateView.frame = frame;
        }

        // 5. WeType reacts to the bar height by itself: the device log shows it
        //    recomputing the container (main 280 -> 269) right after the bar
        //    collapsed. Fighting that every pass is what made the keyboard jump and
        //    what pushed the bottom key row outside the input view's bounds, so the
        //    resize is opt-in and capped per bar state instead of running per frame.
        if (collapseHeight && !unrecognisedRow && sBottomExtra >= 0.0) {
            CGFloat floorHeight = panelHeight + targetBar + 8.0;
            CGFloat targetInput = panelHeight + targetBar + sBottomExtra;
            CGFloat ceiling = panelHeight + sBarBand + sBottomExtra;
            if (targetInput < floorHeight) {
                targetInput = floorHeight;
            }
            if (targetInput > ceiling) {
                targetInput = ceiling;
            }

            if (fabs(targetBar - sCorrectionBarState) > 1.0) {
                sCorrectionBarState = targetBar;
                sCorrections = 0;
            }
            BOOL settled = (inputHeight >= sBaseMainH - 2.0);
            if (settled && fabs(targetInput - inputHeight) > 1.0) {
                if (sCorrections < 3) {
                    qingc_wetypebare_setHeight(inputView, targetInput);
                    sCorrections++;
                    reclaimed = targetInput - inputHeight;
                } else if (!sLoggedCorrectionCap) {
                    sLoggedCorrectionCap = YES;
                    qingc_wetypebare_writeLog([NSString stringWithFormat:
                        @"HEIGHT GIVEN UP: WeType keeps setting %.0f (wanted %.0f), "
                        @"leaving its own height", inputHeight, targetInput]);
                }
            }
        }
    }

    // 6. Log only on state change; layout fires many times per keystroke.
    NSString *summary = [NSString stringWithFormat:
        @"APPLY bar=%.0f->%.0f text=%.0f cand=%d/%.0f panel=%.0f y=%.0f->%.0f "
        @"main=%.0f->%.0f input=%.0f->%.0f extra=%.0f base=%.0f/%.0f clean=%d",
        barHeight, targetBar, textBarHeight,
        candidateVisible ? 1 : 0, candidateHeight,
        panelHeight, panelY, targetBar,
        mainHeight, mainView.frame.size.height,
        inputHeight, inputView.bounds.size.height,
        sBottomExtra, sBaseInputH, sBaseMainH, untouched ? 1 : 0];
    if (![summary isEqualToString:sLastSummary]) {
        sLastSummary = [summary copy];
        qingc_wetypebare_writeLog(summary);
    }
    return reclaimed;
}
