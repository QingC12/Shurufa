#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <string.h>
#import <unistd.h>
#import "QingcWeTypeBareConfig.h"
#import "QingcWeTypeBareViewTools.h"

// WeType ships its keyboard as a third-party extension. Its root controller is
// always a UIInputViewController subclass, so hooking the public base class
// reaches the keyboard without depending on Tencent's controller class name.
// The view names inside the keyboard (WBTopBar / WBKeyboardView / WBCandidateView)
// were read off the device hierarchy dump, so the tools look them up by name and
// fall back to structure if a future build renames them.

static BOOL qingc_wetypebare_enabled(void) {
    return [[QingcWeTypeBareConfig qingc_wetypebare_shared] qingc_wetypebare_isEnabled];
}

static BOOL sInApply = NO;

static void qingc_wetypebare_applyToController(UIInputViewController *controller) {
    if (!controller || sInApply || !qingc_wetypebare_enabled()) {
        return;
    }
    UIView *inputView = controller.view;
    if (!inputView || inputView.bounds.size.height < 120.0) {
        return;
    }
    sInApply = YES;
    qingc_wetypebare_applyToInputView(inputView);
    sInApply = NO;
}

// The bar is built a moment after the controller appears and rebuilt on every
// keyboard mode switch, so retry instead of trusting a single layout pass.
static void qingc_wetypebare_scheduleRetries(UIInputViewController *controller) {
    __weak UIInputViewController *weakController = controller;
    for (NSNumber *delay in @[@0.05, @0.30, @0.90]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
            (int64_t)(delay.doubleValue * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            qingc_wetypebare_applyToController(weakController);
        });
    }
}

static UIView *qingc_wetypebare_inputViewAncestor(UIView *view) {
    UIView *current = view;
    while (current) {
        const char *name = class_getName(object_getClass(current));
        if (name && strstr(name, "InputView")) {
            return current;
        }
        current = current.superview;
    }
    return nil;
}

%hook UIInputViewController

- (void)viewDidAppear:(BOOL)animated {
    %orig;
    if (!qingc_wetypebare_enabled()) {
        return;
    }
    // One hierarchy dump per process: enough to re-verify class names after a
    // WeType update without flooding the log on every keyboard session.
    static BOOL dumped = NO;
    if (!dumped && self.view.window) {
        dumped = YES;
        qingc_wetypebare_dumpHierarchyForView(self.view);
    }
    qingc_wetypebare_applyToController(self);
    qingc_wetypebare_scheduleRetries(self);
}

- (void)viewDidLayoutSubviews {
    %orig;
    // Run after WeType's own layout so the collapse is the last word on frames.
    qingc_wetypebare_applyToController(self);
}

%end

// Safety net: if Tencent overrides the lifecycle methods without calling super,
// the hooks above never fire. Catch the moment any keyboard subview is attached
// to its window and reflow from the enclosing input view.
%hook UIView

- (void)didMoveToWindow {
    %orig;
    if (!qingc_wetypebare_enabled() || !self.window) {
        return;
    }
    UIView *inputView = qingc_wetypebare_inputViewAncestor(self);
    if (!inputView || inputView.bounds.size.height < 120.0) {
        return;
    }
    if (sInApply) {
        return;
    }
    sInApply = YES;
    qingc_wetypebare_applyToInputView(inputView);
    sInApply = NO;
}

%end

%ctor {
    @autoreleasepool {
        // Load the preference snapshot once; the tweak never writes defaults.
        [QingcWeTypeBareConfig qingc_wetypebare_shared];
        // One-shot process banner: proves which keyboard process received the
        // tweak before any keyboard controller exists.
        NSString *bundleID = [[NSBundle mainBundle] bundleIdentifier] ?: @"<unknown>";
        NSString *processName = [[NSProcessInfo processInfo] processName] ?: @"<unknown>";
        qingc_wetypebare_logMessage([NSString stringWithFormat:
            @"=== QingcWeTypeBare loaded pid=%d bundle=%@ process=%@ log=%@ ===",
            getpid(), bundleID, processName, qingc_wetypebare_logFilePath()]);
    }
}
