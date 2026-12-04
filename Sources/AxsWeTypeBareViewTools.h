#pragma once

#import <UIKit/UIKit.h>

// Public helpers shared by the tweak hook. Every symbol carries the plugin prefix.
NSString *axs_wetypebare_logFilePath(void);
void axs_wetypebare_logMessage(NSString *message);
void axs_wetypebare_applyToKeyboardView(UIView *keyboardView);
void axs_wetypebare_dumpHierarchyForView(UIView *rootView);
NSUInteger axs_wetypebare_hideTopToolbarInView(UIView *rootView);
