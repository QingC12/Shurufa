#pragma once

#import <UIKit/UIKit.h>

#ifdef __cplusplus
extern "C" {
#endif

// Public helpers shared by the tweak hook. Every symbol carries the plugin prefix.
// Declared extern "C" because Hooks/*.xm compiles as Objective-C++ while
// Sources/*.m compiles as plain Objective-C; without this the link fails on
// mangled names.
NSString *axs_wetypebare_logFilePath(void);
void axs_wetypebare_logMessage(NSString *message);
void axs_wetypebare_applyToKeyboardView(UIView *keyboardView);
void axs_wetypebare_dumpHierarchyForView(UIView *rootView);
NSUInteger axs_wetypebare_hideTopToolbarInView(UIView *rootView);

#ifdef __cplusplus
}
#endif
