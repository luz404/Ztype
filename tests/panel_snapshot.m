// 离屏渲染候选框截图（#27），不上屏、不装输入法、不改系统设置。毛玻璃画不出来，底是灰色。
// 用法：xcrun clang -fobjc-arc -fmodules tests/panel_snapshot.m src/QTCandidatePanel.m -framework Cocoa -framework QuartzCore -o /tmp/panel-snapshot && /tmp/panel-snapshot 输出目录
#import <Cocoa/Cocoa.h>
#import <objc/runtime.h>
#import "../src/QTCandidatePanel.h"
@interface QTCandidatePanel (Shot) - (BOOL)increaseContrast; @end
static BOOL contrast = NO;
// #44：拼音行平时显示的 preedit。
static NSString *shotPreedit = @"fu'pan";
// #44：拼音行富文本，[x] = 多打 / 打错（红色删除线），{x} = 漏打（红色下划线）。
static NSAttributedString *R(NSString *pattern) {
    NSMutableAttributedString *row = [[NSMutableAttributedString alloc] init];
    for (NSUInteger i = 0; i < pattern.length; ++i) {
        unichar c = [pattern characterAtIndex:i];
        NSString *mark = nil;
        if ((c == '[' || c == '{') && i + 2 < pattern.length) { mark = c == '[' ? @"wrong" : @"missing"; ++i; }
        [row appendAttributedString:[[NSAttributedString alloc] initWithString:[pattern substringWithRange:NSMakeRange(i, 1)]
                                                                    attributes:mark ? @{QTPinyinMarkAttribute: mark} : @{}]];
        if (mark) ++i;
    }
    return row;
}
static NSAttributedString *K(NSString *w, NSString *pattern) {
    return [[NSAttributedString alloc] initWithString:w attributes:@{QTCandidatePinyinAttribute: R(pattern)}];
}
static NSAttributedString *C(NSString *w, NSString *g) {
    NSMutableAttributedString *r = [[NSMutableAttributedString alloc] initWithString:w];
    if (g.length) [r appendAttributedString:[[NSAttributedString alloc] initWithString:[@"  " stringByAppendingString:g]
        attributes:@{QTCandidateAnnotationAttribute: @"gloss", NSForegroundColorAttributeName: NSColor.secondaryLabelColor}]];
    return r;
}
static NSArray *list(NSArray *pairs) { NSMutableArray *a = [NSMutableArray array]; for (NSArray *p in pairs) [a addObject:C(p[0], p.count > 1 ? p[1] : @"")]; return a; }
static void shot(QTCandidatePanel *panel, NSArray *cands, NSString *theme, CGFloat size, BOOL more, BOOL grid, NSInteger hl, NSString *out) {
    panel.theme = theme; panel.candidateFontSize = size; panel.gridMode = grid;
    [panel showCandidates:cands highlightedIndex:hl preedit:shotPreedit anchorRect:NSMakeRect(200, 600, 1, 20) page:0 hasNextPage:more];
    NSView *bg = [panel valueForKey:@"background"];
    NSWindow *w = [panel valueForKey:@"window"];
    __block NSBitmapImageRep *rep;
    [(w.appearance ?: NSAppearance.currentDrawingAppearance) performAsCurrentDrawingAppearance:^{
        rep = [bg bitmapImageRepForCachingDisplayInRect:bg.bounds];
        [bg cacheDisplayInRect:bg.bounds toBitmapImageRep:rep];
    }];
    [[rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:out atomically:YES];
    printf("%s: 宽 %.0f 高 %.0f 显示 %lu 个\n", out.lastPathComponent.UTF8String, NSWidth(w.frame), NSHeight(w.frame), (unsigned long)panel.visibleCount);
    [panel hide];
}
int main(int argc, const char **argv) { @autoreleasepool {
    [NSApplication sharedApplication]; NSApp.activationPolicy = NSApplicationActivationPolicyProhibited;
    method_setImplementation(class_getInstanceMethod(NSWindow.class, @selector(orderFrontRegardless)), imp_implementationWithBlock(^(id x) {}));
    method_setImplementation(class_getInstanceMethod(QTCandidatePanel.class, @selector(increaseContrast)), imp_implementationWithBlock(^BOOL(id x) { return contrast; }));
    NSString *dir = @(argv[1]);
    QTCandidatePanel *p = [QTCandidatePanel new];
    NSArray *plain = list(@[@[@"复盘"], @[@"付款"], @[@"付盘"], @[@"复判"], @[@"富潘"], @[@"复"], @[@"付"], @[@"父"], @[@"福"]]);
    NSArray *mixed = list(@[@[@"复盘", @"retrospective (work); game review (chess/Go)"], @[@"付款", @"to pay a sum of money; payment"], @[@"付盘"], @[@"复判"], @[@"富潘"],
        @[@"复", @"to go and return; to return; to resume; …"], @[@"付", @"to pay; surname Fu; to hand over to; …"], @[@"父", @"(bound form) father; (bound form) male relative"], @[@"福", @"good fortune; surname Fu; happiness; …"]]);
    NSArray *longs = list(@[@[@"是", @"to be (followed by substantives only); correct; right; true; …"], @[@"时", @"o'clock; surname Shi; time; …"], @[@"事", @"matter; thing; item; …"], @[@"十", @"ten"],
        @[@"使", @"to make; to cause; to enable; …"], @[@"市", @"market; city; municipality (administrative unit); …"], @[@"式", @"type; form; pattern; …"], @[@"石", @"dry measure for grain; rock; surname Shi; …"], @[@"师", @"teacher; surname Shi; master; …"]]);
    NSArray *shorts = list(@[@[@"天气", @"weather"], @[@"电脑", @"computer"], @[@"朋友", @"friend"], @[@"面包", @"bread"], @[@"老师", @"teacher"], @[@"火车", @"train"], @[@"飞机", @"airplane"], @[@"银行", @"bank"], @[@"学校", @"school"]]);
    NSMutableArray *gridWords = [NSMutableArray array];
    for (NSString *w in @[@"复盘", @"付款", @"付盘", @"复判", @"富潘", @"复", @"付", @"父", @"福", @"服", @"府", @"负", @"副", @"夫", @"浮", @"扶", @"腹", @"幅", @"符", @"富", @"附", @"妇", @"赴", @"辐", @"缚", @"傅", @"覆", @"芙", @"弗", @"伏"]) [gridWords addObject:C(w, @"")];
    #define P(name) [dir stringByAppendingPathComponent:name]
    shot(p, plain, @"light", 15, YES, NO, 0, P(@"横条-浅色.png"));
    shot(p, plain, @"dark", 15, YES, NO, 0, P(@"横条-深色.png"));
    shot(p, plain, @"light", 11, YES, NO, 0, P(@"横条-字号11.png"));
    shot(p, plain, @"light", 22, YES, NO, 0, P(@"横条-字号22.png"));
    shot(p, shorts, @"light", 15, YES, NO, 0, P(@"横条-释义-短.png"));
    shot(p, longs, @"light", 15, YES, NO, 0, P(@"横条-释义-长.png"));
    shot(p, mixed, @"light", 15, YES, NO, 0, P(@"横条-释义-混合.png"));
    shot(p, mixed, @"dark", 15, YES, NO, 0, P(@"横条-释义-混合-深色.png"));
    shot(p, list(@[@[@"复盘"], @[@"付款"], @[@"付盘"]]), @"light", 15, NO, NO, 0, P(@"横条-没有更多-浅色.png"));
    shot(p, list(@[@[@"复盘"], @[@"付款"], @[@"付盘"]]), @"dark", 15, NO, NO, 0, P(@"横条-没有更多-深色.png"));
    shot(p, gridWords, @"light", 15, YES, YES, 10, P(@"网格-浅色.png"));
    shot(p, gridWords, @"dark", 15, YES, YES, 10, P(@"网格-深色.png"));
    // #44：打 zhenji，高亮「政绩」（前后鼻音读音纠错）：zhen + 红色下划线 g + ji。
    NSArray *zhenji = @[C(@"真迹", @""), C(@"征集", @""), C(@"整机", @""), K(@"政绩", @"zhen{g}'ji"), C(@"整季", @""), C(@"针剂", @""), C(@"甄姬", @""), C(@"真机", @""), C(@"赈济", @"")];
    shotPreedit = @"zhen'ji";
    shot(p, zhenji, @"light", 15, YES, NO, 0, P(@"拼音行-平时-浅色.png"));
    shot(p, zhenji, @"light", 15, YES, NO, 3, P(@"拼音行-漏打-浅色.png"));
    shot(p, zhenji, @"dark", 15, YES, NO, 3, P(@"拼音行-漏打-深色.png"));
    NSMutableArray *zhenjiGrid = [zhenji mutableCopy];
    for (NSString *w in @[@"震级", @"真急", @"侦缉", @"榛鸡", @"真", @"镇", @"阵", @"针", @"珍", @"震", @"振", @"诊", @"枕", @"疹", @"斟", @"贞"]) [zhenjiGrid addObject:C(w, @"")];
    shot(p, zhenjiGrid, @"light", 15, YES, YES, 3, P(@"拼音行-网格-浅色.png"));
    // 打 zhenggji，高亮「政绩」：多出的 g 红色删除线。打 wiexin：对调 = 划掉 + 补上。
    shotPreedit = @"zheng'g'ji";
    shot(p, @[K(@"政绩", @"zheng[g]'ji"), K(@"征集", @"zheng[g]'ji"), C(@"正高级", @"")], @"light", 15, NO, NO, 0, P(@"拼音行-多打-浅色.png"));
    shotPreedit = @"wie'xin";
    shot(p, @[K(@"微信", @"w[i]e{i}'xin"), K(@"威信", @"w[i]e{i}'xin"), K(@"唯心", @"w[i]e{i}'xin")], @"light", 15, NO, NO, 0, P(@"拼音行-对调-浅色.png"));
    shotPreedit = @"wo'xiang'qu'kan'kan'hai'bian'ran'hou'zai'qu'chi'fan'ran'hou'hui'jia'shui'jiao'ming'tian'zai'shuo";
    shot(p, @[C(@"我想去看看海边然后再去吃饭", @""), C(@"我", @""), C(@"窝", @"")], @"light", 15, YES, NO, 0, P(@"拼音行-太长-浅色.png"));
    // #42（11-05）：微信里打 weixiao，第 2 位 [微笑] 画成 😊 + 小号灰色「微信」；没有预览的代码（[旺柴]）照旧是文字。
    shotPreedit = @"wei'xiao";
    NSArray *wechat = @[C(@"微笑", @"smile; to smile"), QTWeChatEmojiLabel(@"😊", @"[微笑]", @{}), C(@"微小", @"tiny"), C(@"未消", @""), C(@"卫校", @""),
                        C(@"唯下", @""), C(@"未下", @""), C(@"维系", @"to hold together"), C(@"微细", @"")];
    shot(p, wechat, @"light", 15, YES, NO, 0, P(@"微信表情-浅色.png"));
    shot(p, wechat, @"light", 15, YES, NO, 1, P(@"微信表情-高亮-浅色.png"));
    shot(p, wechat, @"dark", 15, YES, NO, 1, P(@"微信表情-高亮-深色.png"));
    shotPreedit = @"wang'chai";
    shot(p, @[C(@"旺柴", @""), C(@"[旺柴]", @""), C(@"王柴", @""), C(@"旺", @""), C(@"王", @"")], @"light", 15, YES, NO, 0, P(@"微信表情-无预览-浅色.png"));
    shotPreedit = @"fu'pan";
    contrast = YES;
    shot(p, plain, @"light", 15, YES, NO, 0, P(@"横条-增强对比度-浅色.png"));
    shot(p, plain, @"dark", 15, YES, NO, 0, P(@"横条-增强对比度-深色.png"));
    shotPreedit = @"zhen'ji";
    shot(p, zhenji, @"light", 15, YES, NO, 3, P(@"拼音行-漏打-增强对比度-浅色.png"));
    shot(p, zhenji, @"dark", 15, YES, NO, 3, P(@"拼音行-漏打-增强对比度-深色.png"));
    contrast = NO;
    // #65 联想态（用户 11-30 定）：上屏「谢谢」后，拼音行提示「联想 · Tab 选择」，没有高亮、没有编号
    // （数字、空格、回车照常交给 App）；按 Tab 进入选择：高亮第一个、显示编号。
    NSArray *association = list(@[@[@"你"], @[@"大家"], @[@"合作"], @[@"您"], @[@"老师"]]);
    shotPreedit = @"联想 · Tab 选择";
    p.hidesHighlight = YES; p.hidesNumbers = YES;
    shot(p, association, @"light", 15, NO, NO, 0, P(@"联想-浅色.png"));
    shot(p, association, @"dark", 15, NO, NO, 0, P(@"联想-深色.png"));
    shotPreedit = @"联想 · 数字键或空格选择，Esc 退出";
    p.hidesHighlight = NO; p.hidesNumbers = NO;
    shot(p, association, @"light", 15, NO, NO, 0, P(@"联想-Tab选择-浅色.png"));
    shot(p, association, @"dark", 15, NO, NO, 0, P(@"联想-Tab选择-深色.png"));
    p.hidesHighlight = NO;
}}
