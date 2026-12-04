//
//  QingcShared.m
//
//  路径策略：不再假设某一个目录一定可写。启动时把四个候选目录逐个试写，
//  能写的全部保留，之后日志与状态文件对每个可写目录各写一份。
//  读取状态时遍历所有候选路径，取时间戳最新的一份。
//
//  原因：roothide 下 /var/jb/tmp 不保证存在；键盘扩展的沙盒又只允许自己的
//  容器。上一版只写 /var/jb/tmp，写不进去就什么都没留下。
//
#import "QingcShared.h"
#import <sys/stat.h>

static NSString *const kQingcPrefDomain = @"com.qingc.wetypebare";
static NSString *const kQingcLogTag = @"Qingc";
static NSString *const kQingcStateName = @"qingc_kb_state.plist";

#pragma mark - Directories

// 顺序即优先级：第一个是给用户看的（Filza 里最好找），最后一个是必然可写的兜底。
static NSArray<NSString *> *qingc_candidateDirs(void) {
    NSMutableArray<NSString *> *dirs = [NSMutableArray array];

    // 1. /var/mobile/Library/Preferences/qingc —— Filza 默认就能进，不藏在容器 UUID 里。
    [dirs addObject:@"/var/mobile/Library/Preferences/qingc"];

    // 2. roothide 的 jbroot 内部。安装脚本会预先建好并 chmod 777，
    //    沙盒对 /var/jb 有例外，所以这条是实际上的主力。
    if ([[NSFileManager defaultManager] fileExistsAtPath:@"/var/jb"]) {
        [dirs addObject:@"/var/jb/Library/qingc"];
        [dirs addObject:@"/var/jb/tmp"];
        [dirs addObject:@"/var/jb/var/tmp"];
    }

    // 3. 真机 /tmp。
    [dirs addObject:@"/tmp"];

    // 4. 进程沙盒 tmp。任何情况下都可写，只是路径带 UUID。
    NSString *sandboxTmp = NSTemporaryDirectory();
    if (sandboxTmp.length > 0 && ![sandboxTmp isEqualToString:@"/tmp/"]) {
        [dirs addObject:[sandboxTmp stringByStandardizingPath]];
    }
    return dirs;
}

static BOOL qingc_prepareDir(NSString *dir) {
    if (dir.length == 0) {
        return NO;
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL isDirectory = NO;
    if ([fm fileExistsAtPath:dir isDirectory:&isDirectory]) {
        if (!isDirectory) {
            return NO;
        }
    } else if (![fm createDirectoryAtPath:dir
              withIntermediateDirectories:YES
                               attributes:@{NSFilePosixPermissions: @(0777)}
                                    error:NULL]) {
        return NO;
    }
    chmod(dir.fileSystemRepresentation, 0777);

    // 真写一次才算可写：沙盒会在 create 成功之后才拒绝实际写入。
    NSString *probe = [dir stringByAppendingPathComponent:@".qingc_probe"];
    NSData *payload = [@"ok" dataUsingEncoding:NSUTF8StringEncoding];
    if (![payload writeToFile:probe atomically:YES]) {
        return NO;
    }
    [fm removeItemAtPath:probe error:NULL];
    return YES;
}

// 缓存 5 秒：太短会反复试写，太长会错过沙盒状态变化。
static NSArray<NSString *> *sWritableDirs = nil;
static CFAbsoluteTime sWritableDirsAt = 0.0;

static NSArray<NSString *> *qingc_writableDirs(void) {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (sWritableDirs.count > 0 && now - sWritableDirsAt < 5.0) {
        return sWritableDirs;
    }
    NSMutableArray<NSString *> *writable = [NSMutableArray array];
    for (NSString *dir in qingc_candidateDirs()) {
        if (qingc_prepareDir(dir)) {
            [writable addObject:dir];
        }
    }
    sWritableDirs = writable;
    sWritableDirsAt = now;
    return writable;
}

NSString *qingc_statePath(void) {
    NSString *dir = qingc_writableDirs().firstObject;
    if (dir.length == 0) {
        dir = NSTemporaryDirectory();
    }
    return [dir stringByAppendingPathComponent:kQingcStateName];
}

/// 日志留在一个可写目录里；找不到可写目录时也给个确定路径，便于排查。
static NSString *qingc_primaryLogDir(void) {
    NSString *dir = qingc_writableDirs().firstObject;
    return dir.length ? dir : NSTemporaryDirectory();
}

NSString *qingc_logPath(NSString *tag) {
    NSString *name = tag.length ? tag : kQingcLogTag;
    return [qingc_primaryLogDir() stringByAppendingPathComponent:
            [NSString stringWithFormat:@"%@.log", name]];
}

#pragma mark - File helpers

static void qingc_touchPermissions(NSString *path) {
    chmod(path.fileSystemRepresentation, 0644);
}

static void qingc_overwrite(NSString *path, NSString *text) {
    NSData *data = [text dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
    if ([data writeToFile:path atomically:YES]) {
        qingc_touchPermissions(path);
        return;
    }
    [data writeToFile:path atomically:NO];
    qingc_touchPermissions(path);
}

static void qingc_appendFile(NSString *path, NSString *text) {
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:path]) {
        qingc_overwrite(path, text);
        return;
    }
    NSDictionary *attrs = [fm attributesOfItemAtPath:path error:NULL];
    if ([attrs[NSFileSize] unsignedLongLongValue] > 512ULL * 1024ULL) {
        qingc_overwrite(path, text);
        return;
    }
    NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:path];
    if (!handle) {
        return;
    }
    @try {
        [handle seekToEndOfFile];
        [handle writeData:[text dataUsingEncoding:NSUTF8StringEncoding]];
        [handle closeFile];
    } @catch (__unused NSException *exception) {
    }
}

#pragma mark - State channel

void qingc_stateWrite(NSDictionary *state) {
    if (!state) {
        return;
    }
    // 必须是 plist 格式：对端用 dictionaryWithContentsOfFile: 读，
    // NSKeyedArchiver 归档它读不出来。
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:state
                                                              format:NSPropertyListXMLFormat_v1_0
                                                             options:0
                                                               error:NULL];
    for (NSString *dir in qingc_writableDirs()) {
        NSString *path = [dir stringByAppendingPathComponent:kQingcStateName];
        BOOL ok = NO;
        if (data) {
            ok = [data writeToFile:path atomically:YES];
            if (!ok) {
                ok = [data writeToFile:path atomically:NO];
            }
        }
        if (!ok) {
            [state writeToFile:path atomically:YES];
        }
        qingc_touchPermissions(path);
    }
}

NSDictionary *qingc_stateRead(void) {
    NSDictionary *best = nil;
    NSTimeInterval bestStamp = 0.0;

    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    for (NSString *dir in qingc_candidateDirs()) {
        [paths addObject:[dir stringByAppendingPathComponent:kQingcStateName]];
    }

    // 键盘扩展的沙盒只允许写自己的容器，全局目录在真机上全被拦。
    // 宿主侧只能反过来去那些容器里找——文件名是我们独有，扫一遍即可。
    NSString *pluginKit = @"/var/mobile/Containers/Data/PluginKitPlugin";
    NSArray<NSString *> *containers =
        [[NSFileManager defaultManager] contentsOfDirectoryAtPath:pluginKit error:NULL];
    for (NSString *name in containers) {
        NSString *path = [[[pluginKit stringByAppendingPathComponent:name]
                           stringByAppendingPathComponent:@"tmp"]
                          stringByAppendingPathComponent:kQingcStateName];
        [paths addObject:path];
    }

    for (NSString *path in paths) {
        NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:path];
        if (![dict isKindOfClass:[NSDictionary class]]) {
            continue;
        }
        NSTimeInterval stamp = [dict[@"ts"] doubleValue];
        if (!best || stamp > bestStamp) {
            best = dict;
            bestStamp = stamp;
        }
    }
    return best;
}

#pragma mark - Logging

static NSDateFormatter *qingc_logFormatter(void) {
    static NSDateFormatter *formatter = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        formatter = [[NSDateFormatter alloc] init];
        formatter.dateFormat = @"HH:mm:ss.SSS";
    });
    return formatter;
}

void qingc_logLine(NSString *tag, NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);

    NSString *line = [NSString stringWithFormat:@"%@ %@\n",
                      [qingc_logFormatter() stringFromDate:[NSDate date]], message];
    NSString *name = [NSString stringWithFormat:@"%@.log", tag.length ? tag : kQingcLogTag];

    NSArray<NSString *> *dirs = qingc_writableDirs();
    for (NSString *dir in dirs) {
        qingc_appendFile([dir stringByAppendingPathComponent:name], line);
    }
    // 全部目录都不可写时的最后一条退路：syslog。
    if (dirs.count == 0) {
        NSLog(@"[Qingc] %@", message);
    }
}

void qingc_logReset(NSString *tag) {
    NSString *name = [NSString stringWithFormat:@"%@.log", tag.length ? tag : kQingcLogTag];
    for (NSString *dir in qingc_writableDirs()) {
        qingc_overwrite([dir stringByAppendingPathComponent:name], @"");
    }
}

#pragma mark - Preferences

static NSDictionary *qingc_prefs(void) {
    static NSDictionary *cache = nil;
    static CFAbsoluteTime cachedAt = 0;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (cache && now - cachedAt < 2.0) {
        return cache;
    }
    CFPreferencesAppSynchronize((__bridge CFStringRef)kQingcPrefDomain);
    CFArrayRef keys = CFPreferencesCopyKeyList((__bridge CFStringRef)kQingcPrefDomain,
                                               kCFPreferencesCurrentUser,
                                               kCFPreferencesAnyHost);
    NSDictionary *dict = nil;
    if (keys) {
        CFDictionaryRef values = CFPreferencesCopyMultiple(keys,
                                                           (__bridge CFStringRef)kQingcPrefDomain,
                                                           kCFPreferencesCurrentUser,
                                                           kCFPreferencesAnyHost);
        if (values) {
            dict = [(__bridge NSDictionary *)values copy];
            CFRelease(values);
        }
        CFRelease(keys);
    }
    cache = dict ?: @{};
    cachedAt = now;
    return cache;
}

BOOL qingc_prefBool(NSString *key, BOOL fallback) {
    id value = qingc_prefs()[key];
    return value ? [value boolValue] : fallback;
}

double qingc_prefDouble(NSString *key, double fallback) {
    id value = qingc_prefs()[key];
    return value ? [value doubleValue] : fallback;
}

#pragma mark - Probe channel

void qingc_probeSet(NSString *key, id value) {
    if (key.length == 0) {
        return;
    }
    CFStringRef domain = CFSTR("com.qingc.hostprobe");
    CFPreferencesSetValue((__bridge CFStringRef)key,
                          (__bridge CFPropertyListRef)(value ?: @""),
                          domain,
                          kCFPreferencesAnyUser,
                          kCFPreferencesAnyHost);
    CFPreferencesAppSynchronize(domain);
}

#pragma mark - Darwin notifications

NSString *const kQingcNotifyKbShown = @"com.qingc.wetypebare.kb.shown";
NSString *const kQingcNotifyKbHidden = @"com.qingc.wetypebare.kb.hidden";
NSString *const kQingcNotifyKbExpanded = @"com.qingc.wetypebare.kb.expanded";
NSString *const kQingcNotifyHbLoaded = @"com.qingc.wetypebare.hb.loaded";
NSString *const kQingcNotifyHbBar = @"com.qingc.wetypebare.hb.bar";
NSString *const kQingcNotifyHbNone = @"com.qingc.wetypebare.hb.none";

// 观察者必须活到进程结束，所以用一个静态数组持有 block。
static NSMutableArray *sNotifyObservers = nil;

@interface QingcNotifyObserver : NSObject
@property (nonatomic, copy) void (^handler)(void);
@end

@implementation QingcNotifyObserver
@end

static void qingc_notify_callback(__unused CFNotificationCenterRef center,
                                  void *observer,
                                  __unused CFNotificationName name,
                                  __unused const void *object,
                                  __unused CFDictionaryRef userInfo) {
    QingcNotifyObserver *token = (__bridge QingcNotifyObserver *)observer;
    if (token.handler) {
        token.handler();
    }
}

void qingc_notifyPost(NSString *name) {
    if (name.length == 0) {
        return;
    }
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                        (__bridge CFNotificationName)name,
                                        NULL, NULL, true);
}

void qingc_notifyObserve(NSString *name, void (^handler)(void)) {
    if (name.length == 0 || !handler) {
        return;
    }
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        sNotifyObservers = [NSMutableArray array];
    });
    QingcNotifyObserver *token = [[QingcNotifyObserver alloc] init];
    token.handler = handler;
    [sNotifyObservers addObject:token];
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                    (__bridge const void *)token,
                                    qingc_notify_callback,
                                    (__bridge CFStringRef)name,
                                    NULL,
                                    CFNotificationSuspensionBehaviorDeliverImmediately);
}
