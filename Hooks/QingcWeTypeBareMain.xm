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

// These two classes live in the keyboard extension binary. Declaring them here is
// only for the compiler: the runtime classes already exist by the time the hooks
// are installed, and a bare %hook of an unknown name would be treated as a
// forward class object (no properties, no message sends).
@interface WBMainInputView : UIView
@end

@interface WBTopBar : UIView
@end

@interface WBCandidateView : UIView
@end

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
// keyboard mode switch, so retry instead of trusting a single layout pass. The
// early passes are dense because the tweak only writes a frame once the layout has
// settled, so it needs more than one look inside the appearance animation.
static void qingc_wetypebare_scheduleRetries(UIInputViewController *controller) {
    __weak UIInputViewController *weakController = controller;
    for (NSNumber *delay in @[@0.05, @0.10, @0.16, @0.24, @0.36, @0.55,
                              @0.90, @1.40, @2.20, @3.50]) {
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
    qingc_wetypebare_beginSession();
    qingc_wetypebare_applyToController(self);
    qingc_wetypebare_scheduleRetries(self);
}

- (void)viewDidLayoutSubviews {
    %orig;
    // Run after WeType's own layout so the collapse is the last word on frames.
    qingc_wetypebare_applyToController(self);
}

%end

// The controller's viewDidLayoutSubviews is not enough: the device log shows the
// bar back at 56 pt and the WeType logo back on screen while no apply ran, i.e.
// WeType lays its own container out again (mode switch, candidate update) without
// touching the controller's lifecycle. These two hooks run after WeType finished
// its layout and put the collapse and the hidden chrome back.
%hook WBMainInputView

- (void)layoutSubviews {
    %orig;
    if (!qingc_wetypebare_enabled() || sInApply) {
        return;
    }
    if (self.bounds.size.height < 120.0) {
        return;
    }
    sInApply = YES;
    qingc_wetypebare_applyToInputView(self);
    sInApply = NO;
}

%end

// The bar draws itself in its own layout pass; collapsing its frame from the
// container's pass alone leaves the blank strip on screen whenever WeType
// re-lays-out the bar afterwards.
%hook WBTopBar

- (void)layoutSubviews {
    %orig;
    if (!qingc_wetypebare_enabled() || sInApply) {
        return;
    }
    UIView *inputView = qingc_wetypebare_inputViewAncestor(self);
    if (!inputView || inputView.bounds.size.height < 120.0) {
        return;
    }
    sInApply = YES;
    qingc_wetypebare_applyToInputView(inputView);
    sInApply = NO;
}

%end

// The candidate row is refreshed on its own: typing updates WBCandidateView
// frames without laying out the container or the bar. Without this hook the
// tweak never sees the moment a candidate row appears (device log: zero applies
// during a whole typing session, so the row stayed collapsed and clipped).
%hook WBCandidateView

- (void)layoutSubviews {
    %orig;
    if (!qingc_wetypebare_enabled() || sInApply) {
        return;
    }
    UIView *inputView = qingc_wetypebare_inputViewAncestor(self);
    if (!inputView || inputView.bounds.size.height < 120.0) {
        return;
    }
    sInApply = YES;
    qingc_wetypebare_applyToInputView(inputView);
    sInApply = NO;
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
        // tweak before any keyboard controller exists, and whether the private
        // view classes the hooks need are present in this build.
        NSString *bundleID = [[NSBundle mainBundle] bundleIdentifier] ?: @"<unknown>";
        NSString *processName = [[NSProcessInfo processInfo] processName] ?: @"<unknown>";
        qingc_wetypebare_logMessage([NSString stringWithFormat:
            @"=== QingcWeTypeBare loaded pid=%d bundle=%@ process=%@ main=%d bar=%d log=%@ ===",
            getpid(), bundleID, processName,
            objc_getClass("WBMainInputView") != Nil,
            objc_getClass("WBTopBar") != Nil,
            qingc_wetypebare_logFilePath()]);
    }
}
