#import "QingcWeTypeBareConfig.h"
#import "QingcWeTypeBarePreferences.h"

@interface QingcWeTypeBareConfig ()
@property (atomic, copy) NSDictionary *snapshot;
@property (nonatomic, strong) dispatch_queue_t reloadQueue;
@end

static void qingc_wetypebare_preferencesDidChange(CFNotificationCenterRef center, void *observer,
                                          CFStringRef name, const void *object, CFDictionaryRef info) {
    QingcWeTypeBareConfig *config = (__bridge QingcWeTypeBareConfig *)observer;
    dispatch_async(config.reloadQueue, ^{
        [config qingc_wetypebare_reload];
    });
}

@implementation QingcWeTypeBareConfig

+ (instancetype)qingc_wetypebare_shared {
    static QingcWeTypeBareConfig *instance;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[self alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _reloadQueue = dispatch_queue_create("com.qingc.wetypebare.preferences", DISPATCH_QUEUE_SERIAL);
        [self qingc_wetypebare_reload];
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
            (__bridge const void *)self, qingc_wetypebare_preferencesDidChange,
            (__bridge CFStringRef)QingcWeTypeBarePreferencesChanged, NULL,
            CFNotificationSuspensionBehaviorDeliverImmediately);
        // Close the window between the first read and observer registration.
        dispatch_async(_reloadQueue, ^{ [self qingc_wetypebare_reload]; });
    }
    return self;
}

- (void)qingc_wetypebare_reload {
    self.snapshot = qingc_wetypebare_readPreferences();
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:QingcWeTypeBarePreferencesChanged object:self];
    });
}

- (id)qingc_wetypebare_valueForKey:(NSString *)key defaultValue:(id)defaultValue {
    return self.snapshot[key] ?: defaultValue;
}

- (BOOL)qingc_wetypebare_isEnabled {
    id value = [self qingc_wetypebare_valueForKey:@"enabled" defaultValue:@(YES)];
    return [value isKindOfClass:[NSNumber class]] ? [value boolValue] : YES;
}

- (void)dealloc {
    CFNotificationCenterRemoveEveryObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                            (__bridge const void *)self);
}

@end
