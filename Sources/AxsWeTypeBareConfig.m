#import "AxsWeTypeBareConfig.h"
#import "AxsWeTypeBarePreferences.h"

@interface AxsWeTypeBareConfig ()
@property (atomic, copy) NSDictionary *snapshot;
@property (nonatomic, strong) dispatch_queue_t reloadQueue;
@end

static void axs_wetypebare_preferencesDidChange(CFNotificationCenterRef center, void *observer,
                                          CFStringRef name, const void *object, CFDictionaryRef info) {
    AxsWeTypeBareConfig *config = (__bridge AxsWeTypeBareConfig *)observer;
    dispatch_async(config.reloadQueue, ^{
        [config axs_wetypebare_reload];
    });
}

@implementation AxsWeTypeBareConfig

+ (instancetype)axs_wetypebare_shared {
    static AxsWeTypeBareConfig *instance;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[self alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _reloadQueue = dispatch_queue_create("com.axs.wetypebare.preferences", DISPATCH_QUEUE_SERIAL);
        [self axs_wetypebare_reload];
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
            (__bridge const void *)self, axs_wetypebare_preferencesDidChange,
            (__bridge CFStringRef)AxsWeTypeBarePreferencesChanged, NULL,
            CFNotificationSuspensionBehaviorDeliverImmediately);
        // Close the window between the first read and observer registration.
        dispatch_async(_reloadQueue, ^{ [self axs_wetypebare_reload]; });
    }
    return self;
}

- (void)axs_wetypebare_reload {
    self.snapshot = axs_wetypebare_readPreferences();
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:AxsWeTypeBarePreferencesChanged object:self];
    });
}

- (id)axs_wetypebare_valueForKey:(NSString *)key defaultValue:(id)defaultValue {
    return self.snapshot[key] ?: defaultValue;
}

- (BOOL)axs_wetypebare_isEnabled {
    id value = [self axs_wetypebare_valueForKey:@"enabled" defaultValue:@(YES)];
    return [value isKindOfClass:[NSNumber class]] ? [value boolValue] : YES;
}

- (void)dealloc {
    CFNotificationCenterRemoveEveryObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                            (__bridge const void *)self);
}

@end
