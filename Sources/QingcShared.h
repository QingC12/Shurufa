//
//  QingcShared.h
//  两个 tweak 共用的状态通道与日志工具。
//
//  键盘扩展进程把「键盘矩形在屏幕上的位置 + 候选栏高度」写到 /var/jb/tmp，
//  宿主 App 进程读同一份文件，据此摆放第三方快捷栏（SquidExtender）。
//  两条进程之间没有别的通信方式，文件是唯一的桥。
//
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

#ifdef __cplusplus
extern "C" {
#endif

/// 跨进程状态文件（键盘侧写，宿主侧读）。
NSString *qingc_statePath(void);
/// 各自的日志文件，tag 决定文件名。
NSString *qingc_logPath(NSString *tag);

void qingc_stateWrite(NSDictionary *state);
NSDictionary *qingc_stateRead(void);

/// 追加一行带时间戳的日志。tag 为 nil 时用 QINGC_LOG。
void qingc_logLine(NSString *tag, NSString *format, ...) NS_FORMAT_FUNCTION(2, 3);
/// 清空日志（每次进程启动时调一次，避免历史日志混淆判断）。
void qingc_logReset(NSString *tag);

BOOL qingc_prefBool(NSString *key, BOOL fallback);
double qingc_prefDouble(NSString *key, double fallback);

/// 写一条「探针」到系统偏好域，落在 /var/mobile/Library/Preferences/com.qingc.hostprobe.plist。
/// 这是唯一不依赖沙盒可写目录的通道：宿主 App 和键盘扩展都能写系统域，
/// 用户在 Filza 里直接就能打开，不用去翻容器 UUID。
void qingc_probeSet(NSString *key, id value);

/// Darwin 通知通道。沙盒不拦、两个进程都能收发，而且不需要共享文件。
/// Darwin 通知本身不携带 payload，所以只用来做「谁活着 / 谁确认了」这种一次性信令。
extern NSString *const kQingcNotifyKbShown;      // 键盘侧：键盘已上屏并上报几何
extern NSString *const kQingcNotifyKbHidden;     // 键盘侧：键盘收走
extern NSString *const kQingcNotifyKbExpanded;   // 键盘侧：确认加高被系统接受
extern NSString *const kQingcNotifyHbLoaded;     // 宿主侧：本报被注入
extern NSString *const kQingcNotifyHbBar;        // 宿主侧：认出了快捷栏
extern NSString *const kQingcNotifyHbNone;       // 宿主侧：注入了但没认出快捷栏

void qingc_notifyPost(NSString *name);
void qingc_notifyObserve(NSString *name, void (^handler)(void));

#ifdef __cplusplus
}
#endif
