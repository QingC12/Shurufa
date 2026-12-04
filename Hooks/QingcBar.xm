//
//  QingcBar.xm  ·  常驻快捷栏（方案 B）
//
//  目标：在微信键盘「候选栏」与「键区」之间，常驻一条 44pt 的快捷栏，
//        5 个按键：复制 / 粘贴 / 剪贴板 / 翻译 / 切换键盘。
//
//  几何（iPhone 15 Pro Max · 打字态 430×280）：
//      0   .. 56   候选栏 WBTopBar（微信自己的，不动）
//      56  .. 100  本插件自绘快捷栏（44pt）
//      100 .. 280  键区 WBKeyboardView（由 224 压到 180，键高 56 → 45）
//
//  为什么改 frame 而不是改窗口高度：8.3.0 真机实证 input=411 win=361，
//  _UIHostedWindow 的高度系统所有，扩展进程顶高会被裁掉底排。窗口改不动，
//  只能在窗口内部重新分配这 280pt。
//
//  防横跳的做法：只 hook WBMainInputView 的 layoutSubviews，在 %orig 之后
//  （微信已经摆完自己的子视图）同一轮 runloop 内改掉 WBKeyboardView 的 frame。
//  屏幕只渲染最终值，所以不会出现两个值互相争夺的闪烁。
//
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <CoreFoundation/CoreFoundation.h>
#import <stdarg.h>
#import <unistd.h>
#import <math.h>

#define QC_VERSION      @"9.2.0"
#define QC_BAR_HEIGHT   44.0
#define QC_LOG_MAX      32768

// UITextDocumentProxy 只继承 UIKeyInput，编译期看不到 UITextInput 的选区接口。
// 真机上 proxy 常常额外实现了 selectedTextRange / textInRange:，用本地协议声明去探测，
// 不构成硬依赖：respondsToSelector 为假就直接走上下文兜底。
@protocol QCSelectionReader <NSObject>
- (UITextRange *)selectedTextRange;
- (NSString *)textInRange:(UITextRange *)range;
@end

#pragma mark - 日志

static void QingcLog(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);

    static NSString *path = nil;
    if (!path) {
        path = [NSTemporaryDirectory() stringByAppendingPathComponent:@"qingc_bar.log"];
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    NSDictionary *attr = [fm attributesOfItemAtPath:path error:nil];
    if (attr && [attr fileSize] > QC_LOG_MAX) {
        [fm removeItemAtPath:path error:nil];
        attr = nil;
    }
    NSString *line = [msg stringByAppendingString:@"\n"];
    NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
    if (!attr) {
        [data writeToFile:path atomically:YES];
        return;
    }
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
    if (!fh) {
        return;
    }
    @try {
        [fh seekToEndOfFile];
        [fh writeData:data];
    } @catch (__unused NSException *e) {
    }
    [fh closeFile];
}


#pragma mark - 结构采样

// 长按「键盘」键时把整棵视图树打一次到日志，用来定位微信键盘底部那条
// 地球 / 语音栏到底在哪个类、多高、在谁的坐标系里。
static void QingcDumpView(UIView *view, int depth, NSMutableString *out, int *budget) {
    if (!view || depth > 9 || *budget <= 0) {
        return;
    }
    *budget -= 1;
    NSMutableString *pad = [NSMutableString string];
    for (int i = 0; i < depth; i++) {
        [pad appendString:@"  "];
    }
    [out appendFormat:@"%@%@ (%.0f,%.0f,%.0f,%.0f) a=%.2f%@%@\n",
     pad, NSStringFromClass([view class]),
     view.frame.origin.x, view.frame.origin.y,
     view.frame.size.width, view.frame.size.height,
     view.alpha,
     view.hidden ? @" HID" : @"",
     view.clipsToBounds ? @" CLIP" : @""];
    for (UIView *child in view.subviews) {
        QingcDumpView(child, depth + 1, out, budget);
    }
}

#pragma mark - 剪贴板历史

static NSString *const kQCHistoryKey = @"qingc.clip.history";

static NSArray<NSString *> *QingcHistory(void) {
    NSArray *a = [[NSUserDefaults standardUserDefaults] arrayForKey:kQCHistoryKey];
    if (![a isKindOfClass:[NSArray class]]) {
        return @[];
    }
    NSMutableArray *out = [NSMutableArray array];
    for (id o in a) {
        if ([o isKindOfClass:[NSString class]] && [(NSString *)o length] > 0) {
            [out addObject:o];
        }
    }
    return out;
}

static void QingcRemember(NSString *text) {
    if (text.length == 0) {
        return;
    }
    NSString *trimmed = [text length] > 2000 ? [text substringToIndex:2000] : text;
    NSMutableArray *a = [QingcHistory() mutableCopy];
    [a removeObject:trimmed];
    [a insertObject:trimmed atIndex:0];
    while (a.count > 20) {
        [a removeLastObject];
    }
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    [d setObject:a forKey:kQCHistoryKey];
    [d synchronize];
}

#pragma mark - 单个按键

@interface QingcKey : UIControl
@property (nonatomic, strong) UIImageView *iconView;
@property (nonatomic, strong) UILabel *textLabel;
@property (nonatomic, assign) NSInteger action;
@end

@implementation QingcKey

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.backgroundColor = [UIColor clearColor];
        _iconView = [[UIImageView alloc] initWithFrame:CGRectZero];
        _iconView.contentMode = UIViewContentModeScaleAspectFit;
        _iconView.userInteractionEnabled = NO;
        _iconView.tintColor = [UIColor labelColor];
        [self addSubview:_iconView];

        _textLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        _textLabel.font = [UIFont systemFontOfSize:9.0 weight:UIFontWeightRegular];
        _textLabel.textAlignment = NSTextAlignmentCenter;
        _textLabel.textColor = [UIColor secondaryLabelColor];
        _textLabel.userInteractionEnabled = NO;
        [self addSubview:_textLabel];
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.bounds.size.width;
    _iconView.frame = CGRectMake(floorf((w - 20.0) / 2.0), 4.0, 20.0, 20.0);
    _textLabel.frame = CGRectMake(0.0, 25.0, w, 14.0);
}

- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    self.backgroundColor = highlighted
        ? [UIColor colorWithWhite:0.5 alpha:0.20]
        : [UIColor clearColor];
}

@end

#pragma mark - 剪贴板面板

@class QingcClipPanel;

@interface QingcClipPanel : UIView <UITableViewDataSource, UITableViewDelegate>
@property (nonatomic, strong) UITableView *table;
@property (nonatomic, strong) NSArray<NSString *> *items;
@property (nonatomic, copy) void (^onPick)(NSString *text);
@property (nonatomic, copy) void (^onClose)(void);
@end

@implementation QingcClipPanel

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.backgroundColor = [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *tc) {
            if (tc.userInterfaceStyle == UIUserInterfaceStyleDark) {
                return [UIColor colorWithRed:0.10 green:0.10 blue:0.11 alpha:1.0];
            }
            return [UIColor colorWithRed:0.93 green:0.93 blue:0.94 alpha:1.0];
        }];

        UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(14.0, 0.0, frame.size.width - 80.0, 30.0)];
        title.text = @"剪贴板历史";
        title.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightMedium];
        title.textColor = [UIColor secondaryLabelColor];
        [self addSubview:title];

        UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
        close.frame = CGRectMake(frame.size.width - 66.0, 4.0, 56.0, 22.0);
        [close setTitle:@"收起" forState:UIControlStateNormal];
        close.titleLabel.font = [UIFont systemFontOfSize:12.0];
        [close addTarget:self action:@selector(handleClose) forControlEvents:UIControlEventTouchUpInside];
        [self addSubview:close];

        _table = [[UITableView alloc] initWithFrame:CGRectMake(0.0, 30.0,
                                                              frame.size.width,
                                                              MAX(frame.size.height - 30.0, 0.0))
                                              style:UITableViewStylePlain];
        _table.backgroundColor = [UIColor clearColor];
        _table.separatorInset = UIEdgeInsetsMake(0.0, 14.0, 0.0, 14.0);
        _table.rowHeight = 40.0;
        _table.dataSource = self;
        _table.delegate = self;
        [self addSubview:_table];
    }
    return self;
}

- (void)handleClose {
    if (self.onClose) {
        self.onClose();
    }
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return MAX((NSInteger)self.items.count, 1);
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *const cid = @"qc";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:cid];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:cid];
        cell.backgroundColor = [UIColor clearColor];
        cell.textLabel.font = [UIFont systemFontOfSize:13.0];
        cell.textLabel.textColor = [UIColor labelColor];
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    }
    if (self.items.count == 0) {
        cell.textLabel.text = @"暂无记录 · 复制或粘贴后会自动记录";
        cell.textLabel.textColor = [UIColor tertiaryLabelColor];
    } else {
        NSString *s = self.items[(NSUInteger)indexPath.row];
        cell.textLabel.text = [s stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
        cell.textLabel.textColor = [UIColor labelColor];
    }
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:NO];
    if (self.items.count == 0) {
        if (self.onClose) {
            self.onClose();
        }
        return;
    }
    if (self.onPick) {
        self.onPick(self.items[(NSUInteger)indexPath.row]);
    }
}

@end

#pragma mark - 快捷栏

@interface QingcBarView : UIView
@property (nonatomic, strong) NSMutableArray<QingcKey *> *keys;
@property (nonatomic, strong) QingcClipPanel *panel;
@property (nonatomic, strong) UILabel *hud;
- (void)insertText:(NSString *)text;
- (void)togglePanel;
@end

@interface QingcBarView ()
- (UIInputViewController *)inputVC;
- (NSString *)currentText;
- (void)insertText:(NSString *)text;
- (void)togglePanel;
- (void)toast:(NSString *)text;
- (void)handleKey:(QingcKey *)sender;
- (void)actionCopy;
- (void)actionPaste;
- (void)actionTranslate;
- (void)actionNextKeyboard;
- (void)handleLongPress:(UILongPressGestureRecognizer *)g;
@end

@implementation QingcBarView

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.backgroundColor = [UIColor clearColor];
        self.clipsToBounds = NO;
        _keys = [NSMutableArray array];

        NSArray<NSArray *> *defs = @[
            @[@"复制", @"doc.on.doc", @(1)],
            @[@"粘贴", @"doc.on.clipboard", @(2)],
            @[@"剪贴板", @"clock.arrow.circlepath", @(3)],
            @[@"翻译", @"character.bubble", @(4)],
            @[@"键盘", @"globe", @(5)],
        ];
        for (NSArray *def in defs) {
            QingcKey *key = [[QingcKey alloc] initWithFrame:CGRectZero];
            key.action = [def[2] integerValue];
            key.textLabel.text = def[0];
            UIImage *img = [UIImage systemImageNamed:def[1]];
            key.iconView.image = img;
            if (!img) {
                QingcLog(@"SF Symbol 缺失: %@", def[1]);
            }
            [key addTarget:self
                    action:@selector(handleKey:)
          forControlEvents:UIControlEventTouchUpInside];
            if (key.action == 5) {
                // 长按「键盘」键：采一次结构，用来定位微信自己的地球 / 语音栏。
                // cancelsTouchesInView=YES 保证长按触发后不会同时当成"切下一个"。
                UILongPressGestureRecognizer *lp =
                    [[UILongPressGestureRecognizer alloc] initWithTarget:self
                                                                  action:@selector(handleLongPress:)];
                lp.minimumPressDuration = 0.6;
                lp.cancelsTouchesInView = YES;
                [key addGestureRecognizer:lp];
            }
            [self addSubview:key];
            [_keys addObject:key];
        }

        UIView *sep = [[UIView alloc] initWithFrame:CGRectZero];
        sep.backgroundColor = [UIColor separatorColor];
        sep.tag = 9001;
        [self addSubview:sep];
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.bounds.size.width;
    CGFloat h = self.bounds.size.height;
    NSUInteger n = self.keys.count ? self.keys.count : 1;

    UIView *sep = [self viewWithTag:9001];
    sep.frame = CGRectMake(0.0, 0.0, w, 0.5);

    CGFloat kw = floorf(w / (CGFloat)n);
    for (NSUInteger i = 0; i < self.keys.count; i++) {
        QingcKey *key = self.keys[i];
        CGFloat x = kw * (CGFloat)i;
        CGFloat width = (i == self.keys.count - 1) ? (w - x) : kw;
        key.frame = CGRectMake(x, 0.5, width, h - 0.5);
    }
}

#pragma mark 上下文

- (UIInputViewController *)inputVC {
    UIResponder *r = self.nextResponder;
    while (r && ![r isKindOfClass:[UIInputViewController class]]) {
        r = r.nextResponder;
    }
    return (UIInputViewController *)r;
}

- (id<UITextDocumentProxy>)proxy {
    return [self inputVC].textDocumentProxy;
}

- (void)toast:(NSString *)text {
    if (!self.hud) {
        UILabel *l = [[UILabel alloc] initWithFrame:CGRectZero];
        l.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightMedium];
        l.textAlignment = NSTextAlignmentCenter;
        l.textColor = [UIColor whiteColor];
        l.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.78];
        l.layer.cornerRadius = 11.0;
        l.layer.masksToBounds = YES;
        l.alpha = 0.0;
        [self addSubview:l];
        self.hud = l;
    }
    self.hud.text = text;
    CGSize size = [text sizeWithAttributes:@{NSFontAttributeName: self.hud.font}];
    CGFloat w = MIN(size.width + 22.0, self.bounds.size.width - 20.0);
    self.hud.frame = CGRectMake((self.bounds.size.width - w) / 2.0, 11.0, w, 22.0);
    self.hud.alpha = 1.0;
    [self.hud.layer removeAllAnimations];
    [UIView animateWithDuration:0.28
                          delay:1.1
                        options:UIViewAnimationOptionCurveEaseIn
                     animations:^{
        self.hud.alpha = 0.0;
    } completion:nil];
}

#pragma mark 取文本

- (NSString *)currentText {
    id<UITextDocumentProxy> proxy = [self proxy];
    if (!proxy) {
        return nil;
    }
    @try {
        id<QCSelectionReader> reader = (id<QCSelectionReader>)(id)proxy;
        if ([reader respondsToSelector:@selector(selectedTextRange)] &&
            [reader respondsToSelector:@selector(textInRange:)]) {
            UITextRange *range = [reader selectedTextRange];
            if (range && ![range isEmpty]) {
                NSString *s = [reader textInRange:range];
                if (s.length > 0) {
                    return s;
                }
            }
        }
    } @catch (__unused NSException *e) {
    }
    NSString *before = [proxy documentContextBeforeInput];
    return before.length > 0 ? before : nil;
}

- (void)insertText:(NSString *)text {
    if (text.length == 0) {
        return;
    }
    id<UITextDocumentProxy> proxy = [self proxy];
    if (!proxy) {
        [self toast:@"键盘未就绪"];
        return;
    }
    [proxy insertText:text];
    QingcRemember(text);
}

#pragma mark 动作

- (void)handleKey:(QingcKey *)sender {
    switch (sender.action) {
        case 1: [self actionCopy]; break;
        case 2: [self actionPaste]; break;
        case 3: [self togglePanel]; break;
        case 4: [self actionTranslate]; break;
        case 5: [self actionNextKeyboard]; break;
        default: break;
    }
}

- (void)actionCopy {
    NSString *s = [self currentText];
    if (s.length == 0) {
        [self toast:@"没有可复制的内容"];
        return;
    }
    [UIPasteboard generalPasteboard].string = s;
    QingcRemember(s);
    QingcLog(@"copy len=%lu", (unsigned long)s.length);
    [self toast:@"已复制"];
}

- (void)actionPaste {
    NSString *s = [UIPasteboard generalPasteboard].string;
    if (s.length == 0) {
        [self toast:@"剪贴板为空"];
        return;
    }
    [self insertText:s];
    QingcLog(@"paste len=%lu", (unsigned long)s.length);
}

- (void)actionTranslate {
    NSString *s = [self currentText];
    if (s.length == 0) {
        [self toast:@"没有可翻译的内容"];
        return;
    }
    [UIPasteboard generalPasteboard].string = s;
    QingcRemember(s);
    [self toast:@"已复制，去翻译 App 粘贴"];
    QingcLog(@"translate copy len=%lu", (unsigned long)s.length);
}

- (void)handleLongPress:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan) {
        return;
    }
    UIViewController *vc = [self inputVC];
    UIView *root = vc.view ?: self.window;
    if (!root) {
        [self toast:@"拿不到根视图"];
        return;
    }
    NSMutableString *out = [NSMutableString string];
    [out appendFormat:@"=== TREE DUMP h=%.0f ===\n", root.bounds.size.height];
    int budget = 260;
    QingcDumpView(root, 0, out, &budget);
    [out appendFormat:@"=== TREE DUMP END nodes=%d ===\n", 260 - budget];
    QingcLog(@"%@", out);
    [self toast:@"结构已采样"];
}

- (void)actionNextKeyboard {
    UIInputViewController *vc = [self inputVC];
    if (!vc) {
        [self toast:@"找不到输入控制器"];
        return;
    }
    [vc advanceToNextInputMode];
    QingcLog(@"next input mode");
}

- (void)togglePanel {
    if (self.panel) {
        [self.panel removeFromSuperview];
        self.panel = nil;
        return;
    }
    UIView *host = self.superview;
    if (!host) {
        return;
    }
    NSMutableArray<NSString *> *items = [NSMutableArray array];
    NSString *pb = [UIPasteboard generalPasteboard].string;
    if (pb.length > 0) {
        [items addObject:pb];
    }
    for (NSString *s in QingcHistory()) {
        if (pb.length > 0 && [s isEqualToString:pb]) {
            continue;
        }
        [items addObject:s];
    }

    CGFloat top = CGRectGetMaxY(self.frame);
    QingcClipPanel *p = [[QingcClipPanel alloc] initWithFrame:CGRectMake(0.0, top,
                                                                       host.bounds.size.width,
                                                                       MAX(host.bounds.size.height - top, 0.0))];
    p.items = items;
    __weak typeof(self) weakSelf = self;
    p.onPick = ^(NSString *text) {
        __strong typeof(weakSelf) s = weakSelf;
        [s insertText:text];
        [s togglePanel];
    };
    p.onClose = ^{
        __strong typeof(weakSelf) s = weakSelf;
        [s togglePanel];
    };
    [host addSubview:p];
    self.panel = p;
    QingcLog(@"clip panel open items=%lu", (unsigned long)items.count);
}

@end


#pragma mark - 高度机制取证

// 微信键盘支持用户自行调节键盘高度（设置里那一条），说明它内部一定有
// self-sizing 通道。这一版只读不写：把 allowsSelfSizing / preferredContentSize /
// 输入视图高度 / 窗口高度 / WBMainInputView 的约束全部打出来，确认它到底走哪条路。
static void QingcDumpHeightMechanism(UIView *v) {
    if (!v) {
        return;
    }
    NSMutableString *out = [NSMutableString string];
    [out appendFormat:@"=== HEIGHT MECHANISM %@ h=%.1f ===\n",
     NSStringFromClass([v class]), v.bounds.size.height];
    UIView *p = v.superview;
    [out appendFormat:@"  super=%@ h=%.1f\n",
     p ? NSStringFromClass([p class]) : @"-", p ? p.bounds.size.height : 0.0];
    int n = 0;
    for (NSLayoutConstraint *c in v.constraints) {
        [out appendFormat:@"  [self] id=%@ first=%@ attr=%ld rel=%ld second=%@ attr=%ld c=%.1f p=%.0f\n",
         c.identifier ?: @"-",
         c.firstItem ? NSStringFromClass([c.firstItem class]) : @"-", (long)c.firstAttribute,
         (long)c.relation,
         c.secondItem ? NSStringFromClass([c.secondItem class]) : @"-", (long)c.secondAttribute,
         c.constant, c.priority];
        if (++n > 32) break;
    }
    if (p) {
        for (NSLayoutConstraint *c in p.constraints) {
            if (c.firstItem == v || c.secondItem == v) {
                [out appendFormat:@"  [super] id=%@ first=%@ attr=%ld rel=%ld second=%@ attr=%ld c=%.1f p=%.0f\n",
                 c.identifier ?: @"-",
                 c.firstItem ? NSStringFromClass([c.firstItem class]) : @"-", (long)c.firstAttribute,
                 (long)c.relation,
                 c.secondItem ? NSStringFromClass([c.secondItem class]) : @"-", (long)c.secondAttribute,
                 c.constant, c.priority];
                if (++n > 64) break;
            }
        }
    }
    [out appendFormat:@"=== END n=%d ===\n", n];
    QingcLog(@"%@", out);
}

#pragma mark - 微信类前向声明

@interface WBMainInputView : UIView
@end

@interface WBKeyboardView : UIView
@end

@interface WBTopBar : UIView
@end

#pragma mark - 布局

static const void *kQCBarKey = &kQCBarKey;

static UIView *QingcFirstOfClass(UIView *host, NSString *className) {
    Class cls = NSClassFromString(className);
    if (!cls) {
        return nil;
    }
    for (UIView *v in host.subviews) {
        if ([v isKindOfClass:cls]) {
            return v;
        }
    }
    return nil;
}

static void QingcApplyLayout(UIView *host) {
    if (!host) {
        return;
    }
    CGFloat W = host.bounds.size.width;
    CGFloat H = host.bounds.size.height;
    // 加载瞬间整屏尺寸（932 之类）不是键盘本体，直接跳过。
    if (W < 200.0 || H < 200.0 || H > 420.0) {
        return;
    }

    UIView *topBar = QingcFirstOfClass(host, @"WBTopBar");
    UIView *kb = QingcFirstOfClass(host, @"WBKeyboardView");
    if (!kb) {
        static BOOL loggedMissing = NO;
        if (!loggedMissing) {
            loggedMissing = YES;
            NSMutableArray *names = [NSMutableArray array];
            for (UIView *v in host.subviews) {
                [names addObject:NSStringFromClass([v class])];
            }
            QingcLog(@"WBKeyboardView 缺失 host=%@ %.0fx%.0f subviews=%@",
                     NSStringFromClass([host class]), W, H,
                     [names componentsJoinedByString:@","]);
        }
        return;
    }

    CGFloat top = topBar ? CGRectGetMaxY(topBar.frame) : 56.0;
    if (top < 40.0 || top > 80.0) {
        top = 56.0;
    }
    CGFloat kbH = H - top - QC_BAR_HEIGHT;
    if (kbH < 120.0) {
        return;
    }

    QingcBarView *bar = objc_getAssociatedObject(host, kQCBarKey);
    if (!bar) {
        bar = [[QingcBarView alloc] initWithFrame:CGRectZero];
        objc_setAssociatedObject(host, kQCBarKey, bar, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [host addSubview:bar];
        QingcLog(@"bar mounted host=%@ W=%.0f H=%.0f top=%.0f", NSStringFromClass([host class]), W, H, top);
        QingcDumpHeightMechanism(host);
    }

    CGRect barFrame = CGRectMake(0.0, top, W, QC_BAR_HEIGHT);
    if (!CGRectEqualToRect(bar.frame, barFrame)) {
        bar.frame = barFrame;
    }

    CGRect kbFrame = CGRectMake(0.0, top + QC_BAR_HEIGHT, W, kbH);
    BOOL kbChanged = !CGRectEqualToRect(kb.frame, kbFrame);
    if (kbChanged) {
        kb.frame = kbFrame;
        [kb setNeedsLayout];
    }
    // 键区内部的排版容器也要压到新高度。它若按旧的 224 摆键，底排会掉到窗口外
    // （8.3.0 那次底排被切就是这个形状）。
    CGRect innerBounds = CGRectMake(0.0, 0.0, W, kbH);
    for (UIView *inner in kb.subviews) {
        if (!CGRectEqualToRect(inner.frame, innerBounds)) {
            inner.frame = innerBounds;
        }
    }
    if (kbChanged) {
        static CFAbsoluteTime lastLog = 0;
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        if (now - lastLog > 1.0) {
            lastLog = now;
            UIView *inner = kb.subviews.count ? kb.subviews.firstObject : nil;
            QingcLog(@"kb %.0fx%.0f @%.0f inner=%@ %.0fx%.0f@%.0f",
                     kbFrame.size.width, kbFrame.size.height, kbFrame.origin.y,
                     inner ? NSStringFromClass([inner class]) : @"-",
                     inner ? inner.frame.size.width : 0.0,
                     inner ? inner.frame.size.height : 0.0,
                     inner ? inner.frame.origin.y : 0.0);
        }
    }
}

%hook UIInputViewController

- (void)viewDidLoad {
    %orig;
    static BOOL once = NO;
    if (once) {
        return;
    }
    once = YES;
    UIView *iv = self.inputView;
    QingcLog(@"IVC load inputView=%@ allowSelfSizing=%d preferred=%.1f ivH=%.1f",
             iv ? NSStringFromClass([iv class]) : @"-",
             iv ? (int)iv.allowsSelfSizing : -1,
             self.preferredContentSize.height,
             iv ? iv.bounds.size.height : 0.0);
}

- (void)viewDidLayoutSubviews {
    %orig;
    static CFAbsoluteTime last = 0;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - last < 1.5) {
        return;
    }
    last = now;
    UIView *iv = self.inputView;
    UIView *win = self.view.window;
    QingcLog(@"IVC layout self=%.1f iv=%.1f allowSS=%d preferred=%.1f win=%.1f",
             self.view.bounds.size.height,
             iv ? iv.bounds.size.height : 0.0,
             iv ? (int)iv.allowsSelfSizing : -1,
             self.preferredContentSize.height,
             win ? win.bounds.size.height : 0.0);
}

%end

%hook WBMainInputView

- (void)layoutSubviews {
    %orig;
    QingcApplyLayout(self);
}

%end

%ctor {
    QingcLog(@"=== QingcBar %@ loaded pid=%d bundle=%@ ===",
             QC_VERSION, getpid(), [[NSBundle mainBundle] bundleIdentifier]);
    if (objc_getClass("WBMainInputView") && objc_getClass("WBKeyboardView")) {
        %init;
        QingcLog(@"hooks installed");
    } else {
        QingcLog(@"微信类不存在，未挂 hook");
    }
}
