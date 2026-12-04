#pragma once

#import <UIKit/UIKit.h>

#ifdef __cplusplus
extern "C" {
#endif

// Public helpers shared by the tweak hook. Every symbol carries the plugin prefix.
// Declared extern "C" because Hooks/*.xm compiles as Objective-C++ while
// Sources/*.m compiles as plain Objective-C; without this the link fails on
// mangled names.
NSString *qingc_wetypebare_logFilePath(void);
void qingc_wetypebare_logMessage(NSString *message);
void qingc_wetypebare_dumpHierarchyForView(UIView *rootView);

// Dumps the view plus the window it lives in (capped depth) with a reason banner.
// Used to capture the typing layout and any third-party bar injected next to the
// keyboard, which is not reachable from the input view alone.
void qingc_wetypebare_dumpWithWindow(UIView *view, NSString *reason);

// Marks the start of a keyboard session. Layout frames of the appearance
// animation are only acted on once they repeat, so the tweak needs to know when
// a session began.
void qingc_wetypebare_beginSession(void);

// Removes the whole top bar (the icon strip row) from the WeChat keyboard and
// reflows the layout so the key panel moves up to the top edge of the keyboard.
// Returns the height in points removed from the keyboard (negative when the
// keyboard had to grow back for a candidate row).
CGFloat qingc_wetypebare_applyToInputView(UIView *inputView);

#ifdef __cplusplus
}
#endif
