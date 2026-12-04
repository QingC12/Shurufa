#import <UIKit/UIKit.h>
#import <unistd.h>
#import "AxsWeTypeBareConfig.h"
#import "AxsWeTypeBareViewTools.h"

// WeType is a third-party keyboard extension. Its root controller is always a
// UIInputViewController subclass, so hooking the public base class reaches the
// keyboard without depending on Tencent's internal class names.

static BOOL axs_wetypebare_enabled(void) {
    return [[AxsWeTypeBareConfig axs_wetypebare_shared] axs_wetypebare_isEnabled];
}

// Layout passes fire very often; keep the hierarchy walk off the hot path.
static void axs_wetypebare_scanThrottled(UIView *view) {
    if (!view) {
        return;
    }
    static CFAbsoluteTime lastScan = 0;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - lastScan < 0.25) {
        return;
    }
    lastScan = now;
    if (axs_wetypebare_enabled() && view.window) {
        axs_wetypebare_hideTopToolbarInView(view);
    }
}

static void axs_wetypebare_scanOnNextRunLoop(UIView *view) {
    if (!view) {
        return;
    }
    static CFAbsoluteTime lastSchedule = 0;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - lastSchedule < 0.15) {
        return;
    }
    lastSchedule = now;
    dispatch_async(dispatch_get_main_queue(), ^{
        axs_wetypebare_scanThrottled(view);
    });
}

// The toolbar can be built slightly after the controller appears, so retry a few
// times instead of relying on one layout pass.
static void axs_wetypebare_scheduleRetries(UIView *view) {
    for (NSNumber *delay in @[@0.05, @0.30, @0.90]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
            (int64_t)(delay.doubleValue * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            axs_wetypebare_scanThrottled(view);
        });
    }
}

%hook UIInputViewController

- (void)viewDidAppear:(BOOL)animated {
    %orig;
    if (!axs_wetypebare_enabled()) {
        return;
    }
    axs_wetypebare_dumpHierarchyForView(self.view);
    axs_wetypebare_scanOnNextRunLoop(self.view);
    axs_wetypebare_scheduleRetries(self.view);
}

- (void)viewWillLayoutSubviews {
    %orig;
    if (axs_wetypebare_enabled()) {
        axs_wetypebare_scanOnNextRunLoop(self.view);
    }
}

- (void)viewDidLayoutSubviews {
    %orig;
    if (axs_wetypebare_enabled()) {
        axs_wetypebare_scanOnNextRunLoop(self.view);
    }
}

%end

// Safety net: if Tencent overrides the lifecycle methods without calling super,
// the hooks above never fire. Catch the moment any keyboard subview is attached
// to its window and scan from there.
%hook UIView

- (void)didMoveToWindow {
    %orig;
    if (!axs_wetypebare_enabled()) {
        return;
    }
    UIView *host = self.window;
    if (!host) {
        return;
    }
    // Only the extension's own keyboard window matters here.
    if (host.bounds.size.height < 120.0 || host.bounds.size.height > 560.0) {
        return;
    }
    axs_wetypebare_scanOnNextRunLoop(host);
}

%end

%ctor {
    @autoreleasepool {
        // Load the preference snapshot once; the tweak never writes defaults.
        [AxsWeTypeBareConfig axs_wetypebare_shared];
        // One-shot process banner: proves which keyboard process received the
        // tweak before any keyboard controller exists.
        NSString *bundleID = [[NSBundle mainBundle] bundleIdentifier] ?: @"<unknown>";
        NSString *processName = [[NSProcessInfo processInfo] processName] ?: @"<unknown>";
        axs_wetypebare_logMessage([NSString stringWithFormat:
            @"=== AxsWeTypeBare loaded pid=%d bundle=%@ process=%@ log=%@ ===",
            getpid(), bundleID, processName, axs_wetypebare_logFilePath()]);
    }
}
