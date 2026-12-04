#pragma once

#import <Foundation/Foundation.h>

@interface AxsWeTypeBareConfig : NSObject
+ (instancetype)axs_wetypebare_shared;
- (BOOL)axs_wetypebare_isEnabled;
- (id)axs_wetypebare_valueForKey:(NSString *)key defaultValue:(id)defaultValue;
- (void)axs_wetypebare_reload;
@end
