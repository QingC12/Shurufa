//
//  QingcShared.m
//
#import "QingcShared.h"
#import <sys/stat.h>

static NSString *const kQingcPrefDomain = @"com.qingc.wetypebare";
static NSString *const kQingcLogTag = @"Qingc";

#pragma mark - Paths

// roothide / rootless 都把真实根挂在 /var/jb 下；rootful 直接用 /tmp。
// 只判断 /var/jb 是否存在，不去猜具体子目录，避免打包路径变化后写不进去。
static NSString *qingc_jbRoot(void) {
    static NSString *root = nil;
    if (root) {
        return root;
    }
    if ([[NSFileManager defaultManager] fileExistsAtPath:@"/var/jb"]) {
        root = @"/var/jb";
    } else {
        root = @"";
    }
    return root;
}

static NSString *qingc_tmpDir(void) {
    static NSString *dir = nil;
    if (dir) {
        return dir;
    }
    NSString *root = qingc_jbRoot();
    NSString *candidate = root.length ? [root stringByAppendingPathComponent:@"tmp"] : @"/tmp";
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:candidate]) {
        [fm createDirectoryAtPath:candidate
      withIntermediateDirectories:YES
                       attributes:@{NSFilePosixPermissions: @(0777)}
                            error:NULL];
    }
    dir = candidate;
    return dir;
}

NSString *qingc_statePath(void) {
    return [qingc_tmpDir() stringByAppendingPathComponent:@"qingc_kb_state.plist"];
}

NSString *qingc_logPath(NSString *tag) {
    NSString *name = tag.length ? tag : kQingcLogTag;
    return [qingc_tmpDir() stringByAppendingPathComponent:
            [NSString stringWithFormat:@"%@.log", name]];
}

#pragma mark - State channel

void qingc_stateWrite(NSDictionary *state) {
    if (!state) {
        return;
    }
    NSString *path = qingc_statePath();
    // 原子写：先写临时文件再 rename，宿主侧不会读到半截 plist。
    if (![state writeToFile:path atomically:YES]) {
        // 落到非原子写再试一次；roothide 下偶尔 rename 被拦。
        [state writeToFile:path atomically:NO];
    }
    chmod(path.fileSystemRepresentation, 0644);
}

NSDictionary *qingc_stateRead(void) {
    NSString *path = qingc_statePath();
    for (NSInteger i = 0; i < 3; i++) {
        NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:path];
        if (dict) {
            return dict;
        }
        // 对方正在 rename：短暂让出 CPU 再读。
        usleep(2000);
    }
    return nil;
}

#pragma mark - Logging

static NSDateFormatter *qingc_logFormatter(void) {
    static NSDateFormatter *fmt = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        fmt = [[NSDateFormatter alloc] init];
        fmt.dateFormat = @"HH:mm:ss.SSS";
    });
    return fmt;
}

static void qingc_append(NSString *path, NSString *text) {
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:path]) {
        [text writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        chmod(path.fileSystemRepresentation, 0644);
        return;
    }
    NSDictionary *attrs = [fm attributesOfItemAtPath:path error:NULL];
    if ([attrs[NSFileSize] unsignedLongLongValue] > 512ULL * 1024ULL) {
        [text writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        chmod(path.fileSystemRepresentation, 0644);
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

void qingc_logLine(NSString *tag, NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    NSString *line = [NSString stringWithFormat:@"%@ %@\n",
                      [qingc_logFormatter() stringFromDate:[NSDate date]], message];
    qingc_append(qingc_logPath(tag), line);
}

void qingc_logReset(NSString *tag) {
    NSString *path = qingc_logPath(tag);
    [@"" writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    chmod(path.fileSystemRepresentation, 0644);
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
