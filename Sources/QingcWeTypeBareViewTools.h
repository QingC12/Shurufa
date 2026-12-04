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

// Removes the whole top bar (the icon strip row) from the WeChat keyboard and
// reflows the layout so the key panel moves up to the top edge of the keyboard.
// Returns the height in points that was removed, so the caller can shrink the
// input view by the same amount.
CGFloat qingc_wetypebare_applyToInputView(UIView *inputView);

#ifdef __cplusplus
}
#endif
