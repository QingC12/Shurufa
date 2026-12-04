#pragma once

#import <Foundation/Foundation.h>

@interface QingcWeTypeBareConfig : NSObject
+ (instancetype)qingc_wetypebare_shared;
- (BOOL)qingc_wetypebare_isEnabled;
- (id)qingc_wetypebare_valueForKey:(NSString *)key defaultValue:(id)defaultValue;
- (void)qingc_wetypebare_reload;
@end
