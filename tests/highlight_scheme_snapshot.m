// #39 选中色（方案 A「柔和实心 + 白字」，用户 11-02 选定）截图和对比度：出浅色 / 深色 / 增强对比度 / 石墨色 / 网格 / 白网页近似图，
// 量选中底和白字的 WCAG 对比度，写「对比度.md」。改高亮颜色后重新跑，核对白字 ≥ 4.5:1。
// 不上屏、不装输入法、不改系统设置。离屏画不出毛玻璃：候选内容从毛玻璃里挪出来，垫一块近似菜单材质的纯色底，
// 底色是凭经验取的近似值（不是实测），真机以测试包为准。强调色石墨、增强对比度靠运行时替换 controlAccentColor 模拟。
// 用法：xcrun clang -fobjc-arc -fmodules tests/highlight_scheme_snapshot.m src/QTCandidatePanel.m \
//         -framework Cocoa -framework QuartzCore -o /tmp/hl-snapshot && /tmp/hl-snapshot 输出目录
#import <Cocoa/Cocoa.h>
#import <objc/runtime.h>
#import "../src/QTCandidatePanel.h"
@interface QTCandidatePanel (Shot) - (BOOL)increaseContrast; @end

static BOOL contrast = NO;
static NSString *accentName = @"蓝色";
static NSColor *RGB(int r, int g, int b) { return [NSColor colorWithSRGBRed:r / 255.0 green:g / 255.0 blue:b / 255.0 alpha:1]; }
static BOOL IsDark(NSAppearance *appearance) {
    return [[appearance bestMatchFromAppearancesWithNames:@[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]] isEqualToString:NSAppearanceNameDarkAqua];
}
// 本机蓝色强调色量到的是 0 122 255（浅、深一样）。增强对比度的蓝取 HIG systemBlue 的「增强对比度」值；
// 石墨色取 HIG systemGray（近似，离屏没法真改强调色）。
static NSColor *FakeAccent(void) {
    return [NSColor colorWithName:nil dynamicProvider:^NSColor *(NSAppearance *appearance) {
        BOOL dark = IsDark(appearance);
        if ([accentName isEqualToString:@"石墨"]) return contrast ? (dark ? RGB(174, 174, 178) : RGB(108, 108, 112)) : RGB(142, 142, 147);
        return contrast ? (dark ? RGB(64, 156, 255) : RGB(0, 64, 221)) : RGB(0, 122, 255);
    }];
}

typedef struct { const char *name; NSColor *behind, *material; } QTBackdrop;
static QTBackdrop Backdrop(BOOL dark, BOOL whitePage) {
    if (!dark) return whitePage ? (QTBackdrop){"白网页", RGB(255, 255, 255), RGB(246, 246, 246)} : (QTBackdrop){"一般", RGB(205, 205, 210), RGB(236, 236, 236)};
    return whitePage ? (QTBackdrop){"白网页", RGB(255, 255, 255), RGB(64, 64, 64)} : (QTBackdrop){"一般", RGB(30, 30, 30), RGB(42, 42, 42)};
}

@interface QTShotHost : NSView
@property(nonatomic) QTBackdrop backdrop;
@property(nonatomic) NSRect panelRect;
@property(nonatomic) BOOL dark, border;
@end
@implementation QTShotHost
- (BOOL)isFlipped { return YES; }
- (void)drawRect:(NSRect)dirtyRect {
    [self.backdrop.behind setFill]; NSRectFill(self.bounds);
    NSBezierPath *panel = [NSBezierPath bezierPathWithRoundedRect:self.panelRect xRadius:9 yRadius:9];
    [NSGraphicsContext saveGraphicsState];
    NSShadow *shadow = [NSShadow new];
    shadow.shadowColor = [NSColor colorWithWhite:0 alpha:self.dark ? 0.55 : 0.22];
    shadow.shadowBlurRadius = 10; shadow.shadowOffset = NSMakeSize(0, -3);
    [shadow set];
    [self.backdrop.material setFill]; [panel fill];
    [NSGraphicsContext restoreGraphicsState];
    // 菜单窗口边上那圈细线；增强对比度时换成 separatorColor 实线（和产品 QTPanelBorderView 一样）。
    NSBezierPath *edge = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(self.panelRect, 0.5, 0.5) xRadius:8.5 yRadius:8.5];
    [(self.border ? NSColor.separatorColor : [NSColor colorWithWhite:self.dark ? 1 : 0 alpha:self.dark ? 0.16 : 0.10]) setStroke];
    edge.lineWidth = 1; [edge stroke];
}
@end

static NSAttributedString *C(NSString *w, NSString *g) {
    NSMutableAttributedString *r = [[NSMutableAttributedString alloc] initWithString:w];
    if (g.length) [r appendAttributedString:[[NSAttributedString alloc] initWithString:[@"  " stringByAppendingString:g]
        attributes:@{QTCandidateAnnotationAttribute: @"gloss", NSForegroundColorAttributeName: NSColor.secondaryLabelColor}]];
    return r;
}

// WCAG 相对亮度和对比度。
static double Lin(double c) { return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4); }
static double Lum(const unsigned char *p) { return 0.2126 * Lin(p[0] / 255.0) + 0.7152 * Lin(p[1] / 255.0) + 0.0722 * Lin(p[2] / 255.0); }
static double Ratio(double a, double b) { return (MAX(a, b) + 0.05) / (MIN(a, b) + 0.05); }
static const unsigned char *Px(NSBitmapImageRep *rep, NSInteger x, NSInteger y) {
    return rep.bitmapData + y * rep.bytesPerRow + x * (rep.bitsPerPixel / 8);
}
// 区域里和底色对比最大的像素（字的笔画中心，2 倍图里能取到真实字色）。
static double MaxTextRatio(NSBitmapImageRep *rep, NSRect r, double base) {
    double best = 1;
    for (NSInteger y = NSMinY(r); y < NSMaxY(r); ++y)
        for (NSInteger x = NSMinX(r); x < NSMaxX(r); ++x) best = MAX(best, Ratio(Lum(Px(rep, x, y)), base));
    return best;
}

static NSMutableString *report;
static QTShotHost *host;
static const CGFloat M = 18;

static void shot(QTCandidatePanel *panel, BOOL dark, BOOL whitePage, BOOL grid,
                 NSArray *cands, NSInteger hl, NSString *variant, NSString *dir) {
    panel.gridMode = grid; panel.theme = dark ? @"dark" : @"light";
    [panel showCandidates:cands highlightedIndex:hl preedit:@"fu'pan" anchorRect:NSMakeRect(200, 600, 1, 20) page:0 hasNextPage:YES];
    NSWindow *w = [panel valueForKey:@"window"];
    NSView *content = [panel valueForKey:@"content"];
    NSSize size = w.contentView.frame.size;
    if (content.superview != host) { [content removeFromSuperview]; [host addSubview:content]; }
    content.autoresizingMask = NSViewNotSizable;
    content.frame = NSMakeRect(M, M, size.width, size.height);
    host.frame = NSMakeRect(0, 0, size.width + 2 * M, size.height + 2 * M);
    host.panelRect = content.frame; host.dark = dark; host.border = contrast;
    host.backdrop = Backdrop(dark, whitePage);
    host.appearance = [NSAppearance appearanceNamed:dark ? NSAppearanceNameDarkAqua : NSAppearanceNameAqua];
    [host setNeedsDisplay:YES];
    for (NSView *v in content.subviews) [v setNeedsDisplay:YES];
    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:(NSInteger)NSWidth(host.frame) * 2
        pixelsHigh:(NSInteger)NSHeight(host.frame) * 2 bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO
        colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:32];
    rep = [rep bitmapImageRepByRetaggingWithColorSpace:NSColorSpace.sRGBColorSpace];
    rep.size = host.frame.size;
    [host.appearance performAsCurrentDrawingAppearance:^{ [host cacheDisplayInRect:host.bounds toBitmapImageRep:rep]; }];

    NSString *appearance = [NSString stringWithFormat:@"%@%@", contrast ? @"增强对比度" : @"", dark ? @"深色" : @"浅色"];
    NSMutableArray *parts = [NSMutableArray arrayWithObject:appearance];
    if (![accentName isEqualToString:@"蓝色"]) [parts addObject:accentName];
    if (whitePage) [parts addObject:@"白网页"];
    [parts addObject:grid ? @"网格" : @"横条"];
    if (variant.length) [parts addObject:variant];
    NSString *file = [[parts componentsJoinedByString:@"-"] stringByAppendingString:@".png"];
    [[rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:[dir stringByAppendingPathComponent:file] atomically:YES];

    // 量：选中底 vs 面板底（块内左边缘、编号左边的点）；选中字 / 编号 vs 选中底（笔画里对比最大的像素）。
    NSArray *items = [panel valueForKey:@"items"];
    NSView *on = items[hl], *off = items[hl == 0 ? 1 : 0];
    NSRect onFrame = NSOffsetRect(on.frame, M, M), offFrame = NSOffsetRect(off.frame, M, M);
    double block = Lum(Px(rep, (NSInteger)(NSMinX(onFrame) + 3) * 2, (NSInteger)NSMidY(onFrame) * 2));
    double panelBase = Lum(Px(rep, (NSInteger)(NSMinX(offFrame) + 3) * 2, (NSInteger)NSMidY(offFrame) * 2));
    CGFloat slot = [[on valueForKey:@"numberSlot"] doubleValue];
    NSRect textRect = NSMakeRect((NSMinX(onFrame) + 6 + slot) * 2, (NSMidY(onFrame) - 7) * 2, 30 * 2, 14 * 2);
    NSRect numberRect = NSMakeRect((NSMinX(onFrame) + 6) * 2, (NSMidY(onFrame) - 5) * 2, (slot - 3) * 2, 10 * 2);
    double offText = MaxTextRatio(rep, NSMakeRect((NSMinX(offFrame) + 6 + slot) * 2, (NSMidY(offFrame) - 7) * 2, 60, 28), panelBase);
    if (!variant.length)
        [report appendFormat:@"| %@ | %@ | %@ | %@ | %.2f | %.2f | %.2f | %.1f |\n", appearance, accentName, grid ? @"网格" : @"横条",
            whitePage ? @"白网页" : @"一般", Ratio(block, panelBase), MaxTextRatio(rep, textRect, block), MaxTextRatio(rep, numberRect, block), offText];
    [panel hide];
}

int main(int argc, const char **argv) { @autoreleasepool {
    [NSApplication sharedApplication]; NSApp.activationPolicy = NSApplicationActivationPolicyProhibited;
    method_setImplementation(class_getInstanceMethod(NSWindow.class, @selector(orderFrontRegardless)), imp_implementationWithBlock(^(id x) {}));
    method_setImplementation(class_getInstanceMethod(QTCandidatePanel.class, @selector(increaseContrast)), imp_implementationWithBlock(^BOOL(id x) { return contrast; }));
    method_setImplementation(class_getClassMethod(NSColor.class, @selector(controlAccentColor)), imp_implementationWithBlock(^NSColor *(id x) { return FakeAccent(); }));
    NSString *dir = @(argv[1]);
    [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    report = [NSMutableString stringWithString:@"| 外观 | 强调色 | 布局 | 后面 | 选中底 vs 面板底 | 选中字对比度 | 选中编号对比度 | 未选中字对比度 |\n|---|---|---|---|---|---|---|---|\n"];
    host = [[QTShotHost alloc] initWithFrame:NSMakeRect(0, 0, 100, 100)];
    QTCandidatePanel *p = [QTCandidatePanel new];
    p.candidateFontSize = 15;
    NSMutableArray *plain = [NSMutableArray array];
    for (NSString *w in @[@"复盘", @"付款", @"付盘", @"复判", @"富潘", @"复", @"付", @"父", @"福"]) [plain addObject:C(w, @"")];
    NSArray *glossed = @[C(@"复盘", @"retrospective; game review"), C(@"付款", @"to pay; payment"), C(@"付盘", @""), C(@"复判", @""), C(@"富潘", @"")];
    NSMutableArray *gridWords = [NSMutableArray array];
    for (NSString *w in @[@"复盘", @"付款", @"付盘", @"复判", @"富潘", @"复", @"付", @"父", @"福", @"服", @"府", @"负", @"副", @"夫", @"浮", @"扶", @"腹", @"幅", @"符", @"富", @"附", @"妇", @"赴", @"辐", @"缚", @"傅", @"覆", @"芙", @"弗", @"伏"]) [gridWords addObject:C(w, @"")];
    // 横条高亮第 2 个（两边都有没选中的，好比较）；网格高亮第二行。
    const NSInteger H = 1, G = 10;
    for (NSString *accent in @[@"蓝色", @"石墨"]) {
        accentName = accent;
        for (NSNumber *on in @[@NO, @YES]) {
            contrast = on.boolValue;
            shot(p, NO, NO, NO, plain, H, @"", dir);
            shot(p, YES, NO, NO, plain, H, @"", dir);
            if (contrast) continue;
            shot(p, NO, YES, NO, plain, H, @"", dir);
            shot(p, YES, YES, NO, plain, H, @"", dir);
            if (![accent isEqualToString:@"蓝色"]) continue;
            shot(p, NO, NO, YES, gridWords, G, @"", dir);
            shot(p, YES, NO, YES, gridWords, G, @"", dir);
            shot(p, NO, NO, NO, glossed, 0, @"释义", dir);
        }
    }
    contrast = NO; accentName = @"蓝色";
    [report writeToFile:[dir stringByAppendingPathComponent:@"对比度.md"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
    printf("%s", report.UTF8String);
}}
