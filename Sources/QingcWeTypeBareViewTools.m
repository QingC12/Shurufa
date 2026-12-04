#import "QingcWeTypeBareViewTools.h"
#import "QingcWeTypeBarePaths.h"
#import "QingcWeTypeBareConfig.h"
#import <objc/runtime.h>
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

static void qingc_wetypebare_dumpView(UIView *view, NSUInteger level, NSMutableString *output) {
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
    for (UIView *subview in view.subviews) {
        qingc_wetypebare_dumpView(subview, level + 1, output);
    }
}

void qingc_wetypebare_dumpHierarchyForView(UIView *rootView) {
    if (!rootView) {
        return;
    }
    NSMutableString *output = [NSMutableString string];
    [output appendString:@"===== QingcWeTypeBare view dump =====\n"];
    [output appendFormat:@"root=%@ bounds=(%.1f,%.1f)\n",
        NSStringFromClass([rootView class]),
        rootView.bounds.size.width, rootView.bounds.size.height];
    qingc_wetypebare_dumpView(rootView, 0, output);
    [output appendString:@"===== end =====\n"];
    qingc_wetypebare_writeLog(output);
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

#pragma mark - Toolbar removal

// Baseline heights of the untouched layout. Grow-only: the tweak itself only
// ever shrinks these views, so a larger value can only come from WeType's own
// layout (a different keyboard mode), which is the new baseline.
static CGFloat sBarBand = 0.0;
static CGFloat sMainBase = 0.0;
static CGFloat sInputBase = 0.0;
static NSString *sLastSummary = nil;
static BOOL sLoggedNoBar = NO;

// Height negotiation guard: if the host keeps snapping the input view back to its
// original height, stop after a few attempts instead of fighting every layout pass.
static CGFloat sPendingInputTarget = -1.0;
static NSInteger sRejectCount = 0;
static BOOL sHeightRejected = NO;
static BOOL sLoggedHeightReject = NO;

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

CGFloat qingc_wetypebare_applyToInputView(UIView *inputView) {
    if (!inputView) {
        return 0.0;
    }
    QingcWeTypeBareConfig *config = [QingcWeTypeBareConfig qingc_wetypebare_shared];
    if (![config qingc_wetypebare_isEnabled]) {
        return 0.0;
    }
    BOOL keepCandidates = qingc_wetypebare_flag(config, @"keepCandidates", YES);
    BOOL collapseHeight = qingc_wetypebare_flag(config, @"collapseHeight", YES);
    BOOL hideExtras = qingc_wetypebare_flag(config, @"hideExtraButtons", YES);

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

    if (barHeight < 8.0 || keyPanel.frame.size.width < viewWidth * 0.5) {
        // Not the real keyboard layout yet (transient state during load).
        return 0.0;
    }

    // 2. Decide how tall the bar still has to be. Candidates stay, icons go.
    UIView *candidateView = qingc_wetypebare_findView(topBar, "Candidate", 3);
    BOOL candidateVisible = NO;
    CGFloat candidateHeight = 0.0;
    if (candidateView && !candidateView.hidden &&
        candidateView.alpha > 0.05 && candidateView.frame.size.height > 4.0) {
        candidateHeight = candidateView.frame.size.height;
        candidateVisible = keepCandidates;
    }
    CGFloat targetBar = candidateVisible ? candidateHeight : 0.0;
    if (targetBar < 1.0) {
        targetBar = 0.0;
    }

    // The baseline is the bar in its pure toolbar state (icons only). A bar that
    // already carries a candidate row is a different layout, not the baseline.
    if (!candidateVisible) {
        sBarBand = MAX(sBarBand, barHeight);
    }
    sMainBase = MAX(sMainBase, mainHeight);
    sInputBase = MAX(sInputBase, inputHeight);

    // 3. Kill the icon strip inside the bar, plus the logo button and tip bubble
    //    that WeType places next to it as siblings.
    if (hideExtras) {
        for (UIView *child in topBar.subviews) {
            if (child == candidateView) {
                continue;
            }
            if (qingc_wetypebare_classHas(child, "ToolBar") ||
                qingc_wetypebare_classHas(child, "Toolbar") ||
                qingc_wetypebare_classHas(child, "Tips") ||
                qingc_wetypebare_classHas(child, "ScrollView")) {
                child.hidden = YES;
            }
        }
        CGFloat band = MAX(sBarBand, barHeight);
        for (UIView *child in mainView.subviews) {
            if (child == topBar || child == keyPanel) {
                continue;
            }
            CGRect frame = child.frame;
            if (frame.size.height < 1.0 || frame.size.width > viewWidth * 0.8) {
                continue;
            }
            if (CGRectGetMaxY(frame) <= band + 2.0) {
                child.hidden = YES;
            }
        }
    }

    // 4. Collapse the bar and pull the key panel up to y = 0. The bar is only
    //    clipped to zero height instead of hidden so WeType keeps laying out its
    //    candidate row; that row is what reappears when the user starts typing.
    topBar.clipsToBounds = YES;
    qingc_wetypebare_setHeight(topBar, targetBar);

    if (fabs(panelY - targetBar) > 0.5) {
        CGRect frame = keyPanel.frame;
        frame.origin.y = targetBar;
        keyPanel.frame = frame;
        panelY = targetBar;
    }
    if (candidateVisible && fabs(candidateView.frame.origin.y) > 0.5) {
        CGRect frame = candidateView.frame;
        frame.origin.y = 0.0;
        candidateView.frame = frame;
    }

    // 5. Reflow the containers so no blank strip is left where the bar used to be.
    //    removedBar is how much of the bar is gone relative to its full height, so
    //    the key panel keeps its own size and only the empty row disappears.
    CGFloat removedBar = MAX(0.0, sBarBand - targetBar);

    // Did the host accept the height we asked for last time?
    if (sPendingInputTarget > 0.0) {
        if (fabs(inputHeight - sPendingInputTarget) <= 1.5) {
            sRejectCount = 0;
        } else if (inputHeight >= sInputBase - 1.0) {
            sRejectCount++;
            if (sRejectCount >= 4 && !sHeightRejected) {
                sHeightRejected = YES;
                if (!sLoggedHeightReject) {
                    sLoggedHeightReject = YES;
                    qingc_wetypebare_writeLog([NSString stringWithFormat:
                        @"HEIGHT REJECTED: host restored %.0f four times, keeping the bar collapsed "
                        @"without shrinking the keyboard", inputHeight]);
                }
            }
        }
    }

    CGFloat reclaimed = 0.0;
    if (collapseHeight && removedBar > 0.5) {
        // Only reflow while the view still sits at its untouched height. If WeType
        // already switched to a shorter layout, that height is intentional.
        if (mainHeight >= sMainBase - 1.0) {
            CGFloat newMainHeight = MAX(panelHeight, sMainBase - removedBar);
            qingc_wetypebare_setHeight(mainView, newMainHeight);
        }
        if (inputHeight >= sInputBase - 1.0 && !sHeightRejected) {
            CGFloat newInputHeight = MAX(panelHeight + 8.0, sInputBase - removedBar);
            if (newInputHeight < inputHeight - 0.5) {
                qingc_wetypebare_setHeight(inputView, newInputHeight);
                sPendingInputTarget = newInputHeight;
                reclaimed = inputHeight - newInputHeight;
            }
        }
    }
    CGFloat removed = reclaimed;

    // 6. Log only on state change; layout fires many times per keystroke.
    NSString *summary = [NSString stringWithFormat:
        @"APPLY bar=%@ %.0f->%.0f cand=%d/%.0f panel=%.0f y=%.0f->%.0f main=%.0f->%.0f input=%.0f->%.0f",
        NSStringFromClass([topBar class]), barHeight, targetBar,
        candidateVisible ? 1 : 0, candidateHeight,
        panelHeight, panelY, targetBar,
        mainHeight, mainView.frame.size.height,
        sInputBase, inputView.bounds.size.height];
    if (![summary isEqualToString:sLastSummary]) {
        sLastSummary = [summary copy];
        qingc_wetypebare_writeLog(summary);
    }
    return removed;
}
