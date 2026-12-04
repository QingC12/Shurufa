#import "AxsWeTypeBareViewTools.h"
#import "AxsWeTypeBarePaths.h"

NSString *axs_wetypebare_logFilePath(void) {
    // Keyboard extensions run in their own sandbox. /var/jb/tmp is the preferred
    // shared spot (easy to open in Filza); if the sandbox denies it, fall back to
    // the extension's own temp/Documents directory. Resolve once per process.
    static NSString *resolved = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSMutableArray<NSString *> *candidates = [NSMutableArray array];
        [candidates addObject:axs_wetypebare_resourcePath(@"/tmp/AxsWeTypeBare.log")];
        [candidates addObject:[NSTemporaryDirectory() stringByAppendingPathComponent:@"AxsWeTypeBare.log"]];
        [candidates addObject:[NSHomeDirectory() stringByAppendingPathComponent:@"Documents/AxsWeTypeBare.log"]];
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
    return resolved ?: axs_wetypebare_resourcePath(@"/tmp/AxsWeTypeBare.log");
}

static void axs_wetypebare_writeLog(NSString *message) {
    NSString *path = axs_wetypebare_logFilePath();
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

void axs_wetypebare_logMessage(NSString *message) {
    axs_wetypebare_writeLog(message);
}

static NSString *axs_wetypebare_indent(NSUInteger level) {
    NSMutableString *result = [NSMutableString string];
    for (NSUInteger i = 0; i < level; i++) {
        [result appendString:@"  "];
    }
    return result;
}

static void axs_wetypebare_dumpView(UIView *view, NSUInteger level, NSMutableString *output) {
    if (!view) {
        return;
    }
    CGRect frame = view.frame;
    [output appendFormat:@"%@%@ frame=(%.1f,%.1f,%.1f,%.1f) hidden=%d alpha=%.2f tag=%ld\n",
        axs_wetypebare_indent(level),
        NSStringFromClass([view class]),
        frame.origin.x, frame.origin.y, frame.size.width, frame.size.height,
        view.hidden ? 1 : 0,
        view.alpha,
        (long)view.tag];
    for (UIView *subview in view.subviews) {
        axs_wetypebare_dumpView(subview, level + 1, output);
    }
}

void axs_wetypebare_dumpHierarchyForView(UIView *rootView) {
    if (!rootView) {
        return;
    }
    NSMutableString *output = [NSMutableString string];
    [output appendString:@"===== AxsWeTypeBare view dump =====\n"];
    [output appendFormat:@"root=%@ bounds=(%.1f,%.1f)\n",
        NSStringFromClass([rootView class]),
        rootView.bounds.size.width, rootView.bounds.size.height];
    axs_wetypebare_dumpView(rootView, 0, output);
    [output appendString:@"===== end =====\n"];
    axs_wetypebare_writeLog(output);
}

// A toolbar row sits at the very top of the keyboard, spans most of its width,
// has a modest height, and contains several sibling icon buttons laid out in one line.
// Scoring by structure avoids coupling to Tencent's obfuscated class names.
static NSInteger axs_wetypebare_toolbarScore(UIView *view, UIView *rootView) {
    if (!view || view == rootView || view.hidden) {
        return 0;
    }
    // Convert into the keyboard root's coordinate system: frame.origin.y is
    // relative to the immediate superview and is meaningless for deep nodes.
    CGRect frame = [view convertRect:view.bounds toView:rootView];
    CGRect rootBounds = rootView.bounds;
    if (frame.size.width < rootBounds.size.width * 0.55 || frame.size.width > rootBounds.size.width * 1.05) {
        return 0;
    }
    if (frame.size.height < 28.0 || frame.size.height > 92.0) {
        return 0;
    }
    CGFloat top = frame.origin.y;
    if (top > 12.0) {
        return 0;
    }

    NSInteger buttonCount = 0;
    CGFloat minMidY = CGFLOAT_MAX;
    CGFloat maxMidY = -CGFLOAT_MAX;
    for (UIView *child in view.subviews) {
        BOOL tappable = [child isKindOfClass:[UIButton class]] ||
                        [child isKindOfClass:[UIControl class]] ||
                        child.userInteractionEnabled;
        if (!tappable) {
            continue;
        }
        CGRect childFrame = child.frame;
        if (childFrame.size.width < 18.0 || childFrame.size.width > 90.0 ||
            childFrame.size.height < 18.0 || childFrame.size.height > 90.0) {
            continue;
        }
        buttonCount++;
        CGFloat midY = CGRectGetMidY(childFrame);
        minMidY = MIN(minMidY, midY);
        maxMidY = MAX(maxMidY, midY);
    }
    if (buttonCount < 3) {
        return 0;
    }
    // All icon buttons should be roughly on one horizontal line.
    if (maxMidY - minMidY > 18.0) {
        return 0;
    }

    NSInteger score = buttonCount * 10;
    NSString *className = NSStringFromClass([view class]);
    NSString *lowerName = [className lowercaseString];
    if ([lowerName containsString:@"toolbar"] || [lowerName containsString:@"toolbarview"]) {
        score += 60;
    }
    // The system candidate bar usually carries a text stack, not a row of square icons.
    if ([lowerName containsString:@"candidate"] || [lowerName containsString:@"suggest"]) {
        score -= 40;
    }
    return score;
}

// Hiding alone leaves an empty strip. Fold the toolbar's height so rows below
// move up and the keyboard resembles the system layout.
static void axs_wetypebare_collapseToolbar(UIView *toolbar) {
    toolbar.hidden = YES;
    toolbar.alpha = 0.0;
    toolbar.userInteractionEnabled = NO;
    toolbar.clipsToBounds = YES;

    BOOL collapsedConstraint = NO;
    NSMutableArray<NSLayoutConstraint *> *scopes = [NSMutableArray array];
    if (toolbar.constraints.count) {
        [scopes addObjectsFromArray:toolbar.constraints];
    }
    if (toolbar.superview.constraints.count) {
        [scopes addObjectsFromArray:toolbar.superview.constraints];
    }
    for (NSLayoutConstraint *constraint in scopes) {
        BOOL ownsHeight = (constraint.firstItem == toolbar &&
                           constraint.firstAttribute == NSLayoutAttributeHeight);
        if (!ownsHeight || constraint.constant <= 0) {
            continue;
        }
        constraint.constant = 0;
        collapsedConstraint = YES;
    }
    if (!collapsedConstraint) {
        CGRect frame = toolbar.frame;
        if (frame.size.height > 0.5) {
            frame.size.height = 0.0;
            toolbar.frame = frame;
        }
    }
} // axs_wetypebare_collapseToolbar

NSUInteger axs_wetypebare_hideTopToolbarInView(UIView *rootView) {
    if (!rootView) {
        return 0;
    }
    NSMutableArray<UIView *> *candidates = [NSMutableArray array];
    NSMutableArray<NSNumber *> *scores = [NSMutableArray array];
    NSUInteger visited = 0;

    NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:rootView];
    while (queue.count > 0) {
        UIView *view = queue.firstObject;
        [queue removeObjectAtIndex:0];
        visited++;
        NSInteger score = axs_wetypebare_toolbarScore(view, rootView);
        if (score > 0) {
            [candidates addObject:view];
            [scores addObject:@(score)];
        }
        [queue addObjectsFromArray:view.subviews];
    }

    // Log only when the outcome changes; layout passes can fire many times.
    static NSString *lastSignature = nil;
    NSUInteger hidden = 0;
    NSString *signature = nil;
    if (candidates.count > 0) {
        NSUInteger bestIndex = 0;
        for (NSUInteger i = 1; i < scores.count; i++) {
            if (scores[i].integerValue > scores[bestIndex].integerValue) {
                bestIndex = i;
            }
        }
        UIView *toolbar = candidates[bestIndex];
        axs_wetypebare_collapseToolbar(toolbar);
        hidden++;
        signature = [NSString stringWithFormat:@"HIDDEN %@", NSStringFromClass([toolbar class])];
        if (![signature isEqualToString:lastSignature]) {
            axs_wetypebare_writeLog([NSString stringWithFormat:
                @"HIDDEN toolbar class=%@ score=%ld candidates=%lu visited=%lu",
                NSStringFromClass([toolbar class]), (long)scores[bestIndex].integerValue,
                (unsigned long)candidates.count, (unsigned long)visited]);
        }
    } else {
        signature = @"NO MATCH";
        if (![signature isEqualToString:lastSignature]) {
            axs_wetypebare_writeLog([NSString stringWithFormat:
                @"NO MATCH visited=%lu", (unsigned long)visited]);
        }
    }
    if (![signature isEqualToString:lastSignature]) {
        lastSignature = [signature copy];
    }
    return hidden;
}

void axs_wetypebare_applyToKeyboardView(UIView *keyboardView) {
    if (!keyboardView) {
        return;
    }
    axs_wetypebare_dumpHierarchyForView(keyboardView);
    axs_wetypebare_hideTopToolbarInView(keyboardView);
}
