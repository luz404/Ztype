// AppKit layout/callback regression test. Production views are used, but window
// presentation is suppressed; this does not simulate a native IMK interaction.
#import <Cocoa/Cocoa.h>
#import <objc/runtime.h>
#import "../src/QTCandidatePanel.h"

@interface QTCandidatePanel (TestNavigation)
- (void)toggleGrid:(id)sender;
- (BOOL)increaseContrast;
- (void)postAnnouncement:(NSString *)text;
- (NSAttributedString *)styledLabel:(NSAttributedString *)candidate;
@end

// #27：替换系统「增强对比度」开关和旁白朗读，不碰真实系统设置。
static BOOL QTTestIncreaseContrast = NO;
static NSMutableArray<NSString *> *QTTestAnnouncements;

static NSAttributedString *annotated(NSString *word, NSString *note, NSString *kind) {
    NSMutableAttributedString *result = [[NSMutableAttributedString alloc] initWithString:word];
    [result appendAttributedString:[[NSAttributedString alloc] initWithString:[@"  " stringByAppendingString:note]
        attributes:@{QTCandidateAnnotationAttribute: kind, NSFontAttributeName: [NSFont systemFontOfSize:12]}]];
    return result;
}

static NSFont *annotationFontOf(NSAttributedString *label) {
    __block NSFont *font = nil;
    [label enumerateAttribute:QTCandidateAnnotationAttribute inRange:NSMakeRange(0, label.length) options:0
                   usingBlock:^(id kind, NSRange range, BOOL *stop) {
        if (kind) { font = [label attribute:NSFontAttributeName atIndex:range.location effectiveRange:NULL]; *stop = YES; }
    }];
    return font;
}

static NSButton *chevron(QTCandidatePanel *panel) {
    for (NSView *view in [[panel valueForKey:@"content"] subviews])
        if ([view isKindOfClass:NSButton.class]) return (NSButton *)view;
    return nil;
}

static NSArray<NSAttributedString *> *fixture(NSArray<NSString *> *words) {
    NSMutableArray *items = [NSMutableArray array];
    for (NSString *word in words) [items addObject:[[NSAttributedString alloc] initWithString:word]];
    return items;
}

static NSArray<NSString *> *shortWords(NSUInteger count) {
    NSArray *base = @[@"韦伯", @"微博", @"微波", @"微薄", @"微", @"为", @"位", @"维", @"威", @"未", @"围", @"伟"];
    NSMutableArray *words = [NSMutableArray array];
    for (NSUInteger i = 0; i < count; ++i) [words addObject:base[i % base.count]];
    return words;
}

static NSArray *frames(QTCandidatePanel *panel) {
    NSMutableArray *result = [NSMutableArray array];
    for (NSView *item in [panel valueForKey:@"items"]) [result addObject:[NSValue valueWithRect:item.frame]];
    return result;
}

// #39：把候选项按 2 倍画进 sRGB 位图（不用屏幕色彩空间，取到的颜色就是代码里的 sRGB 值）。
static NSBitmapImageRep *renderOf(NSView *view) {
    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:(NSInteger)NSWidth(view.bounds) * 2
        pixelsHigh:(NSInteger)NSHeight(view.bounds) * 2 bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO
        colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:32];
    rep = [rep bitmapImageRepByRetaggingWithColorSpace:NSColorSpace.sRGBColorSpace];
    rep.size = view.bounds.size;
    [(view.window.appearance ?: NSAppearance.currentDrawingAppearance) performAsCurrentDrawingAppearance:^{
        [view cacheDisplayInRect:view.bounds toBitmapImageRep:rep];
    }];
    return rep;
}

// 读原始字节（colorAtX: 会把颜色标成 Generic RGB，再转 sRGB 就偏了），去掉预乘。
static NSColor *pixelAt(NSBitmapImageRep *rep, NSInteger x, NSInteger y) {
    const unsigned char *p = rep.bitmapData + y * rep.bytesPerRow + x * (rep.bitsPerPixel / 8);
    CGFloat alpha = p[3] / 255.0, scale = alpha > 0 ? 1 / (255.0 * alpha) : 0;
    return [NSColor colorWithSRGBRed:p[0] * scale green:p[1] * scale blue:p[2] * scale alpha:alpha];
}

// 取某一点（视图坐标，点）的颜色。位图第 0 行在上面；候选项是 flipped 视图，y 也是从上往下。
static NSColor *pixelOf(NSView *view, NSPoint point) {
    return pixelAt(renderOf(view), (NSInteger)floor(point.x * 2), (NSInteger)floor(point.y * 2));
}

// #39：区域里（视图坐标，点）最接近白色的不透明像素：返回 min(r, g, b)，用来判断字画成了白色。
static CGFloat whitestIn(NSView *view, NSRect rect) {
    NSBitmapImageRep *rep = renderOf(view);
    CGFloat scale = 2, best = 0;
    for (NSInteger y = (NSInteger)(NSMinY(rect) * scale); y < (NSInteger)(NSMaxY(rect) * scale); ++y)
        for (NSInteger x = (NSInteger)(NSMinX(rect) * scale); x < (NSInteger)(NSMaxX(rect) * scale); ++x) {
            NSColor *c = pixelAt(rep, x, y);
            if (c.alphaComponent > 0.95) best = MAX(best, MIN(c.redComponent, MIN(c.greenComponent, c.blueComponent)));
        }
    return best;
}

// WCAG 对比度：白字 vs 高亮底（底的透明部分透出灰度 backdrop）。
static CGFloat whiteContrastOn(NSColor *fill, CGFloat backdrop) {
    CGFloat (^lin)(CGFloat) = ^CGFloat(CGFloat c) { return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4); };
    CGFloat a = fill.alphaComponent;
    CGFloat r = fill.redComponent * a + backdrop * (1 - a), g = fill.greenComponent * a + backdrop * (1 - a), b = fill.blueComponent * a + backdrop * (1 - a);
    return 1.05 / (0.2126 * lin(r) + 0.7152 * lin(g) + 0.0722 * lin(b) + 0.05);
}

static NSColor *accentFor(NSAppearanceName name) {
    __block NSColor *color = nil;
    [[NSAppearance appearanceNamed:name] performAsCurrentDrawingAppearance:^{
        color = [NSColor.controlAccentColor colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
    }];
    return color;
}

// #44：拼音行富文本，[x] = 多打 / 打错，{x} = 漏打。
static NSAttributedString *pinyinRow(NSString *pattern) {
    NSMutableAttributedString *row = [[NSMutableAttributedString alloc] init];
    for (NSUInteger i = 0; i < pattern.length; ++i) {
        unichar c = [pattern characterAtIndex:i];
        NSString *mark = nil;
        if ((c == '[' || c == '{') && i + 2 < pattern.length) { mark = c == '[' ? @"wrong" : @"missing"; ++i; }
        NSString *letter = [pattern substringWithRange:NSMakeRange(i, 1)];
        [row appendAttributedString:[[NSAttributedString alloc] initWithString:letter attributes:mark ? @{QTPinyinMarkAttribute: mark} : @{}]];
        if (mark) ++i;
    }
    return row;
}

static NSAttributedString *corrected(NSString *word, NSString *pattern) {
    return [[NSAttributedString alloc] initWithString:word attributes:@{QTCandidatePinyinAttribute: pinyinRow(pattern)}];
}

static NSView *pinyinView(QTCandidatePanel *panel) { return [panel valueForKey:@"pinyinRow"]; }
static NSAttributedString *pinyinText(QTCandidatePanel *panel) { return [pinyinView(panel) valueForKey:@"text"]; }

int main(void) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        NSApp.activationPolicy = NSApplicationActivationPolicyProhibited;
        // Keep layout real without putting test windows on screen.
        method_setImplementation(class_getInstanceMethod(NSWindow.class, @selector(orderFrontRegardless)),
                                 imp_implementationWithBlock(^(id window) {}));
        method_setImplementation(class_getInstanceMethod(QTCandidatePanel.class, @selector(increaseContrast)),
                                 imp_implementationWithBlock(^BOOL(id owner) { return QTTestIncreaseContrast; }));
        QTTestAnnouncements = [NSMutableArray array];
        method_setImplementation(class_getInstanceMethod(QTCandidatePanel.class, @selector(postAnnouncement:)),
                                 imp_implementationWithBlock(^(id owner, NSString *text) { [QTTestAnnouncements addObject:text]; }));
        QTCandidatePanel *panel = [QTCandidatePanel new];
        __block NSUInteger selected = NSNotFound;
        __block NSInteger gridRequest = -1;
        panel.selectionHandler = ^(NSUInteger index) { selected = index; };
        panel.gridHandler = ^(BOOL grid) { gridRequest = grid; };

        // Compact bar: one row, at most seven short candidates, numbered.
        [panel showCandidates:fixture(shortWords(9)) highlightedIndex:0 preedit:@"wei'bo" anchorRect:NSMakeRect(200, 400, 1, 20) page:0 hasNextPage:YES];
        NSWindow *window = [panel valueForKey:@"window"];
        NSCAssert(panel.visibleCount == 9, @"Nine short words fit one bar (%lu)", (unsigned long)panel.visibleCount);
        // #44：上面一行拼音（15 号 21）+ 一行候选（32）。
        NSCAssert(NSHeight(window.frame) == 53, @"The bar is a pinyin row plus a single compact row (%.0f)", NSHeight(window.frame));
        NSCAssert([panel numberedIndices].count == panel.visibleCount, @"Every bar item can be chosen with a number key");
        for (NSValue *frame in frames(panel)) NSCAssert(NSMinY(frame.rectValue) == 21, @"Compact items share one row under the pinyin row");
        // #43 v 模式：不画编号，但编号位置照留（字的起点、条宽都不变）。
        NSArray *numberedFrames = frames(panel);
        CGFloat numberedOrigin = [[[[panel valueForKey:@"items"] firstObject] valueForKey:@"textOrigin"] doubleValue];
        panel.hidesNumbers = YES;
        [panel showCandidates:fixture(shortWords(9)) highlightedIndex:0 preedit:@"v2" anchorRect:NSMakeRect(200, 400, 1, 20) page:0 hasNextPage:YES];
        for (NSView *item in [panel valueForKey:@"items"]) NSCAssert([[item valueForKey:@"number"] unsignedIntegerValue] == 0, @"v mode hides numbers");
        NSCAssert([frames(panel) isEqual:numberedFrames] &&
                  [[[[panel valueForKey:@"items"] firstObject] valueForKey:@"textOrigin"] doubleValue] == numberedOrigin, @"Hidden numbers keep their slot");
        panel.gridMode = YES;
        [panel showCandidates:fixture(shortWords(40)) highlightedIndex:0 preedit:@"v2" anchorRect:NSMakeRect(200, 400, 1, 20) page:0 hasNextPage:YES];
        for (NSView *item in [panel valueForKey:@"items"]) NSCAssert([[item valueForKey:@"number"] unsignedIntegerValue] == 0, @"v mode grid hides numbers");
        [panel moveHighlight:QTPanelDirectionDown];
        for (NSView *item in [panel valueForKey:@"items"]) NSCAssert([[item valueForKey:@"number"] unsignedIntegerValue] == 0, @"Still hidden after moving rows");
        panel.gridMode = NO;
        panel.hidesNumbers = NO;
        [panel showCandidates:fixture(shortWords(9)) highlightedIndex:0 preedit:@"wei'bo" anchorRect:NSMakeRect(200, 400, 1, 20) page:0 hasNextPage:YES];
        NSCAssert([[[[panel valueForKey:@"items"] firstObject] valueForKey:@"number"] unsignedIntegerValue] == 1, @"Numbers return outside v mode");

        // Long sentences: fewer, never wider than the bar limit.
        NSArray *sentences = @[@"请示明月汉史馆", @"清时明月汉时关", @"秦时明月汉时关", @"清时明月", @"请示"];
        [panel showCandidates:fixture(sentences) highlightedIndex:0 preedit:@"" anchorRect:NSMakeRect(200, 400, 1, 20) page:0 hasNextPage:NO];
        NSCAssert(panel.visibleCount < sentences.count && NSWidth(window.frame) <= 480, @"Long sentences shorten the bar (%lu, %.0f)",
                  (unsigned long)panel.visibleCount, NSWidth(window.frame));

        // Arrows move within the bar and report the edges.
        [panel showCandidates:fixture(shortWords(9)) highlightedIndex:0 preedit:@"" anchorRect:NSMakeRect(200, 400, 1, 20) page:0 hasNextPage:YES];
        NSCAssert([panel moveHighlight:QTPanelDirectionLeft] == QTPanelMoveBeforeStart, @"Left at the start is reported");
        NSCAssert([panel moveHighlight:QTPanelDirectionRight] == QTPanelMoveDone && panel.highlightedIndex == 1, @"Right moves");
        [panel setHighlightedIndex:panel.visibleCount - 1];
        NSCAssert([panel moveHighlight:QTPanelDirectionRight] == QTPanelMovePastEnd, @"Right at the end is reported");

        // Grid: several rows of fixed cells, first row keeps the leading items.
        panel.gridMode = YES;
        [panel showCandidates:fixture([sentences arrayByAddingObjectsFromArray:shortWords(40)]) highlightedIndex:0 preedit:@""
                   anchorRect:NSMakeRect(200, 400, 1, 20) page:0 hasNextPage:YES];
        NSArray *rows = [panel valueForKey:@"rows"];
        NSCAssert(rows.count == 6, @"The grid shows six rows (%lu)", (unsigned long)rows.count);
        NSCAssert(panel.firstRowCount >= 2 && panel.firstRowCount <= 3, @"Long sentences share the first row like the bar (%lu)", (unsigned long)panel.firstRowCount);
        NSCAssert(panel.visibleCount < 45, @"Rows beyond the grid are left for scrolling");
        NSArray *gridFrames = frames(panel);
        CGFloat cell = CGFLOAT_MAX;
        for (NSUInteger i = panel.firstRowCount; i < gridFrames.count; ++i) cell = MIN(cell, NSWidth([gridFrames[i] rectValue]));
        for (NSUInteger i = panel.firstRowCount; i < gridFrames.count; ++i) {
            CGFloat width = NSWidth([gridFrames[i] rectValue]);
            NSCAssert(fabs(width / cell - round(width / cell)) < 0.01, @"Grid items snap to whole cells (%lu: %.1f / %.1f, first row %lu)", (unsigned long)i, width, cell, (unsigned long)panel.firstRowCount);
        }
        NSCAssert([[panel numberedIndices] isEqual:rows[0]], @"Numbers follow the highlighted row");
        // #19: every item, first row included, starts on a column line, and the
        // text offset is the same whether or not the number is shown.
        NSArray *items = [panel valueForKey:@"items"];
        CGFloat left = NSMinX([items[0] frame]);
        for (NSView *item in items) {
            CGFloat offset = (NSMinX(item.frame) - left) / cell;
            NSCAssert(fabs(offset - round(offset)) < 0.01, @"Item starts on a column line (%.1f)", NSMinX(item.frame));
        }
        CGFloat origin = [[items[0] valueForKey:@"textOrigin"] doubleValue];
        for (NSView *item in items)
            NSCAssert([[item valueForKey:@"textOrigin"] doubleValue] == origin, @"Text never shifts with the number");
        NSCAssert([panel moveHighlight:QTPanelDirectionUp] == QTPanelMoveBeforeStart, @"Up from the first row is reported");
        NSCAssert([panel moveHighlight:QTPanelDirectionDown] == QTPanelMoveDone && [rows[1] containsObject:@(panel.highlightedIndex)],
                  @"Down moves to the next row");
        NSCAssert([[panel numberedIndices] isEqual:rows[1]], @"Numbers move with the highlighted row");
        for (NSUInteger i = 0; i < 4; ++i) [panel moveHighlight:QTPanelDirectionDown];
        NSCAssert([panel moveHighlight:QTPanelDirectionDown] == QTPanelMovePastEnd, @"Down from the last row is reported");

        // #24：鼠标进入、移动候选都不改高亮，也不触发选择。
        NSInteger keyboardHighlight = panel.highlightedIndex;
        id item = [[panel valueForKey:@"items"] objectAtIndex:3];
        NSCAssert(![item respondsToSelector:@selector(highlightItem)] && ![panel respondsToSelector:@selector(highlightHandler)],
                  @"悬停高亮回调已删除");
        // 系统为 toolTip 装的跟踪区归 AppKit 所有；候选项自己不再装。
        for (NSTrackingArea *area in [item trackingAreas]) NSCAssert(area.owner != item, @"候选项不装鼠标跟踪区");
        NSCAssert(!window.acceptsMouseMovedEvents, @"候选框不接收鼠标移动事件");
        [item mouseEntered:[NSEvent new]];
        [item mouseMoved:[NSEvent new]];
        [item mouseExited:[NSEvent new]];
        NSCAssert(panel.highlightedIndex == keyboardHighlight && selected == NSNotFound,
                  @"鼠标经过候选不改高亮、不上屏 (%ld)", (long)panel.highlightedIndex);
        [panel showCandidates:fixture(shortWords(9)) highlightedIndex:0 preedit:@"" anchorRect:NSMakeRect(200, 400, 1, 20) page:0 hasNextPage:YES];
        for (id view in [panel valueForKey:@"items"]) { [view updateTrackingAreas]; [view mouseEntered:[NSEvent new]]; }
        NSCAssert(panel.highlightedIndex == 0, @"刷新后停在候选上的鼠标不抢高亮");
        panel.gridMode = YES;
        [panel showCandidates:fixture([sentences arrayByAddingObjectsFromArray:shortWords(40)]) highlightedIndex:0 preedit:@""
                   anchorRect:NSMakeRect(200, 400, 1, 20) page:0 hasNextPage:YES];

        // Clicking selects; the chevron asks the controller to toggle the grid.
        item = [[panel valueForKey:@"items"] objectAtIndex:3];
        [item mouseDown:[NSEvent new]];
        NSCAssert(selected == 3, @"Click selects the candidate under the pointer");
        [panel toggleGrid:nil];
        NSCAssert(gridRequest == NO, @"Chevron in the grid requests collapse");
        [panel hide];
        NSCAssert(panel.visibleCount == 0, @"Hide clears the layout");

        NSRect anchor = NSMakeRect(200, 400, 1, 20);
        panel.gridMode = NO;

        // G2：增强对比度时有 1 点描边，设置变化时实时更新。
        NSView *border = [panel valueForKey:@"border"];
        [panel showCandidates:fixture(shortWords(9)) highlightedIndex:0 preedit:@"wei" anchorRect:anchor page:0 hasNextPage:YES];
        NSCAssert(border.hidden, @"平时没有描边");
        QTTestIncreaseContrast = YES;
        [NSWorkspace.sharedWorkspace.notificationCenter postNotificationName:NSWorkspaceAccessibilityDisplayOptionsDidChangeNotification object:NSWorkspace.sharedWorkspace];
        NSCAssert(!border.hidden, @"打开增强对比度，描边马上出现");
        NSCAssert(NSEqualRects(border.frame, [[panel valueForKey:@"background"] bounds]), @"描边贴着整个候选框");
        NSCAssert([border hitTest:NSMakePoint(5, 5)] == nil, @"描边不接收鼠标");
        QTTestIncreaseContrast = NO;
        [NSWorkspace.sharedWorkspace.notificationCenter postNotificationName:NSWorkspaceAccessibilityDisplayOptionsDidChangeNotification object:NSWorkspace.sharedWorkspace];
        NSCAssert(border.hidden, @"关掉增强对比度，描边马上消失");

        // G3：横条最宽 = 字号 × 32；G5：编号字号最小 10。
        NSArray *phrases = @[@"微博热搜", @"韦伯定律", @"微波炉子", @"微薄之力", @"为人民服", @"位置信息", @"维持现状", @"威风凛凛", @"未来可期"];
        for (NSArray *expected in @[@[@11, @352, @10], @[@15, @480, @11], @[@22, @704, @16]]) {
            panel.candidateFontSize = [expected[0] doubleValue];
            [panel showCandidates:fixture(phrases) highlightedIndex:0 preedit:@"" anchorRect:anchor page:0 hasNextPage:YES];
            NSCAssert(NSWidth(window.frame) <= [expected[1] doubleValue] && NSWidth(window.frame) > [expected[1] doubleValue] - 120,
                      @"字号 %@ 横条最宽 %@（%.0f）", expected[0], expected[1], NSWidth(window.frame));
            NSFont *numberFont = [[[panel valueForKey:@"items"] firstObject] valueForKey:@"numberFont"];
            NSCAssert(numberFont.pointSize == [expected[2] doubleValue], @"字号 %@ 编号字号 %@（%.0f）", expected[0], expected[2], numberFont.pointSize);
        }
        panel.candidateFontSize = 22;
        [panel showCandidates:fixture(@[@"韦伯", @"微博", @"微波", @"微薄", @"威风", @"未来", @"围巾", @"伟大", @"维护"]) highlightedIndex:0 preedit:@""
                   anchorRect:anchor page:0 hasNextPage:YES];
        NSCAssert(panel.visibleCount == 9, @"字号 22 时 9 个两字词都放得下，数字键 7–9 有效（%lu）", (unsigned long)panel.visibleCount);

        // G4：英文释义最多约 12 个字母宽，超出「…」，全文提示不变；G6：工具注释字号跟候选字号。
        panel.candidateFontSize = 15;
        NSString *longGloss = @"retrospective (work); game review (chess/Go)";
        [panel showCandidates:@[annotated(@"复盘", longGloss, @"gloss"), annotated(@"付", @"pay", @"gloss"), annotated(@"现在", @"2026-10-18", @"tool")]
             highlightedIndex:0 preedit:@"fupan" anchorRect:anchor page:0 hasNextPage:YES];
        NSArray *glossItems = [panel valueForKey:@"items"];
        NSAttributedString *shown = [glossItems[0] valueForKey:@"label"];
        CGFloat glossLimit = [[panel valueForKey:@"glossMaximumWidth"] doubleValue];
        NSCAssert(glossLimit >= 60 && glossLimit <= 80, @"字号 15 释义上限约 70 点（%.0f）", glossLimit);
        NSCAssert([shown.string hasSuffix:@"…"] && [shown.string hasPrefix:@"复盘  "], @"长释义截成「…」：%@", shown.string);
        NSString *shownGloss = [shown.string substringFromIndex:4];
        NSCAssert([shownGloss sizeWithAttributes:@{NSFontAttributeName: annotationFontOf(shown)}].width <= glossLimit, @"截断后不超过上限");
        NSCAssert([[glossItems[0] toolTip] isEqualToString:[@"复盘  " stringByAppendingString:longGloss]], @"鼠标停住仍显示全文");
        NSCAssert([[[glossItems[1] valueForKey:@"label"] string] isEqualToString:@"付  pay"], @"短释义不截断");
        NSCAssert(annotationFontOf(shown).pointSize == 11 && annotationFontOf([glossItems[2] valueForKey:@"label"]).pointSize == 11,
                  @"字号 15：释义和工具注释都是 11");
        NSCAssert([[[glossItems[2] valueForKey:@"label"] string] isEqualToString:@"现在  2026-10-18"], @"工具注释不按释义规则截断");
        for (NSArray *expected in @[@[@11, @10], @[@22, @18]]) {
            panel.candidateFontSize = [expected[0] doubleValue];
            [panel showCandidates:@[annotated(@"复盘", longGloss, @"gloss"), annotated(@"现在", @"2026-10-18", @"tool")]
                 highlightedIndex:0 preedit:@"fupan" anchorRect:anchor page:0 hasNextPage:YES];
            NSArray *sized = [panel valueForKey:@"items"];
            NSCAssert(annotationFontOf([sized[0] valueForKey:@"label"]).pointSize == [expected[1] doubleValue] &&
                      annotationFontOf([sized[1] valueForKey:@"label"]).pointSize == [expected[1] doubleValue],
                      @"字号 %@：注释字号 %@", expected[0], expected[1]);
        }
        panel.candidateFontSize = 15;

        // G7：没有更多候选时 ⌄ 变灰、点了没反应，横条宽度不变。
        gridRequest = -1;
        [panel showCandidates:fixture(@[@"韦伯", @"微博", @"微波"]) highlightedIndex:0 preedit:@"" anchorRect:anchor page:0 hasNextPage:YES];
        CGFloat widthWithMore = NSWidth(window.frame);
        NSCAssert(chevron(panel).accessibilityEnabled && [[chevron(panel) valueForKey:@"symbolColor"] isEqual:NSColor.secondaryLabelColor], @"还有更多时 ⌄ 可点、是次要文字灰");
        [panel toggleGrid:nil];
        NSCAssert(gridRequest == YES, @"还有更多时点 ⌄ 展开");
        gridRequest = -1;
        [panel showCandidates:fixture(@[@"韦伯", @"微博", @"微波"]) highlightedIndex:0 preedit:@"" anchorRect:anchor page:0 hasNextPage:NO];
        NSCAssert(chevron(panel) && !chevron(panel).accessibilityEnabled, @"没有更多时 ⌄ 还在但变灰，旁白读作不可用");
        NSCAssert([[chevron(panel) valueForKey:@"symbolColor"] isEqual:NSColor.tertiaryLabelColor] && !chevron(panel).image.isTemplate, @"变灰用 tertiaryLabelColor，画进图标");
        NSCAssert(NSWidth(window.frame) == widthWithMore, @"⌄ 变灰不改横条宽度");
        [chevron(panel) performClick:nil];
        [panel toggleGrid:nil];
        NSCAssert(gridRequest == -1, @"没有更多时点 ⌄ 没反应");
        [panel showCandidates:fixture(@[@"请示明月汉史馆请示明月", @"清时明月汉时关清时明月", @"秦时明月汉时关秦时明月"]) highlightedIndex:0 preedit:@""
                   anchorRect:anchor page:0 hasNextPage:NO];
        NSCAssert(panel.visibleCount < 3 && chevron(panel).accessibilityEnabled, @"长句放不下时 ⌄ 仍可展开");
        [panel showCandidates:fixture(@[@"韦伯"]) highlightedIndex:0 preedit:@"" anchorRect:anchor page:0 hasNextPage:NO];
        panel.gridMode = YES;
        [panel showCandidates:fixture(@[@"韦伯"]) highlightedIndex:0 preedit:@"" anchorRect:anchor page:0 hasNextPage:NO];
        NSCAssert(chevron(panel).accessibilityEnabled, @"网格里 ⌃ 一直能收起");
        [panel toggleGrid:nil];
        NSCAssert(gridRequest == NO, @"网格里点 ⌃ 收起");

        // G9：旁白读屏幕上显示的编号；键盘移动高亮时朗读新词，打字时不插话。
        [panel hide];
        [QTTestAnnouncements removeAllObjects];
        [panel showCandidates:fixture(shortWords(40)) highlightedIndex:0 preedit:@"wei" anchorRect:anchor page:0 hasNextPage:YES];
        NSCAssert(QTTestAnnouncements.count == 0, @"刚弹出候选框不朗读");
        NSArray *gridRows = [panel valueForKey:@"rows"];
        NSArray *gridItems = [panel valueForKey:@"items"];
        [panel moveHighlight:QTPanelDirectionDown];
        NSUInteger third = [gridRows[1][2] unsignedIntegerValue];
        NSString *thirdWord = [fixture(shortWords(40))[third] string];
        NSCAssert([[gridItems[third] accessibilityLabel] isEqualToString:[@"3 " stringByAppendingString:thirdWord]],
                  @"第二行第三格读「3 词」：%@", [gridItems[third] accessibilityLabel]);
        NSUInteger otherRow = [gridRows[0][2] unsignedIntegerValue];
        NSCAssert([[gridItems[otherRow] accessibilityLabel] isEqualToString:[fixture(shortWords(40))[otherRow] string]],
                  @"没显示编号的格子只读词：%@", [gridItems[otherRow] accessibilityLabel]);
        NSCAssert(QTTestAnnouncements.count == 1 &&
                  [QTTestAnnouncements.lastObject isEqualToString:[gridItems[panel.highlightedIndex] accessibilityLabel]],
                  @"↓ 后朗读新的高亮词：%@", QTTestAnnouncements);
        NSUInteger selectedCount = 0;
        for (id view in gridItems) if ([view isAccessibilitySelected]) ++selectedCount;
        NSCAssert(selectedCount == 1 && [gridItems[panel.highlightedIndex] isAccessibilitySelected], @"只有高亮的候选是「已选中」");
        [panel moveHighlight:QTPanelDirectionRight];
        NSCAssert(QTTestAnnouncements.count == 2, @"→ 后朗读");
        [panel setHighlightedIndex:panel.highlightedIndex];
        NSCAssert(QTTestAnnouncements.count == 2, @"高亮没变不重复朗读");
        [panel showCandidates:fixture(shortWords(40)) highlightedIndex:20 preedit:@"wei" anchorRect:anchor page:1 hasNextPage:YES];
        NSCAssert(QTTestAnnouncements.count == 3, @"拼音没变、控制器重画换了高亮（滚动 / 翻页）也朗读");
        [panel showCandidates:fixture(shortWords(40)) highlightedIndex:0 preedit:@"weib" anchorRect:anchor page:0 hasNextPage:YES];
        NSCAssert(QTTestAnnouncements.count == 3, @"打字（拼音变了）不朗读");
        // #39 方案 A（用户 11-02 选定）：高亮底 = 强调色往黑里调、加透明度（浅 0.90、深 0.72；增强对比度实心、至少调 30%），
        // 白字对后面最坏的底（浅色纯白、深色 #404040）≥ 4.5:1；没有描边；候选白字，编号 / 释义白 85%。
        [panel hide];
        panel.gridMode = NO;
        panel.candidateFontSize = 15;
        NSArray *themes = @[@[@"light", NSAppearanceNameAqua, @0.90, @1.0], @[@"dark", NSAppearanceNameDarkAqua, @0.72, @(64.0 / 255)]];
        for (NSArray *theme in themes) {
            for (NSNumber *contrast in @[@NO, @YES]) {
                QTTestIncreaseContrast = contrast.boolValue;
                panel.theme = theme[0];
                [panel showCandidates:@[annotated(@"复盘", @"review", @"gloss"), annotated(@"付款", @"pay", @"gloss")] highlightedIndex:0 preedit:@"fupan"
                           anchorRect:anchor page:0 hasNextPage:YES];
                NSArray *shownItems = [panel valueForKey:@"items"];
                NSView *highlightedItem = shownItems[0], *plainItem = shownItems[1];
                NSCAssert([[highlightedItem valueForKey:@"increaseContrast"] boolValue] == contrast.boolValue, @"候选项拿到面板的增强对比度");
                CGFloat mid = floor(NSHeight(highlightedItem.bounds) / 2);
                NSColor *fill = pixelOf(highlightedItem, NSMakePoint(3.5, mid));
                NSColor *accent = accentFor(theme[1]);
                CGFloat alpha = contrast.boolValue ? 1 : [theme[2] doubleValue];
                NSCAssert(fabs(fill.alphaComponent - alpha) < 0.03, @"%@ 对比度 %@：高亮底透明度 %.2f（%.2f）", theme[0], contrast, alpha, fill.alphaComponent);
                // 只往黑里调：每个通道 = 强调色 × 同一个系数（色相不变）。
                CGFloat keep = accent.greenComponent > accent.blueComponent ? fill.greenComponent / accent.greenComponent
                                                                            : fill.blueComponent / MAX(accent.blueComponent, 0.01);
                NSCAssert(keep <= 1.02 && fabs(fill.redComponent - accent.redComponent * keep) < 0.04 &&
                          fabs(fill.greenComponent - accent.greenComponent * keep) < 0.04 && fabs(fill.blueComponent - accent.blueComponent * keep) < 0.04,
                          @"%@：高亮底是强调色往黑里调（%@ / %@）", theme[0], fill, accent);
                if (contrast.boolValue) NSCAssert(keep <= 0.72, @"%@：增强对比度至少往黑里调 30%%（%.2f）", theme[0], keep);
                CGFloat ratio = whiteContrastOn(fill, [theme[3] doubleValue]);
                NSCAssert(ratio >= 4.4, @"%@ 对比度 %@：白字对高亮底 %.2f:1，不到 4.5", theme[0], contrast, ratio);
                NSColor *edge = pixelOf(highlightedItem, NSMakePoint(1.5, mid));
                NSCAssert(fabs(edge.alphaComponent - alpha) < 0.03, @"%@：没有描边（%.2f）", theme[0], edge.alphaComponent);
                NSCAssert(pixelOf(plainItem, NSMakePoint(3.5, mid)).alphaComponent < 0.01, @"没高亮的候选没有底");
                CGFloat textOrigin = [[highlightedItem valueForKey:@"textOrigin"] doubleValue];
                NSRect textRect = NSMakeRect(textOrigin, 3, NSWidth(highlightedItem.bounds) - textOrigin - 4, NSHeight(highlightedItem.bounds) - 6);
                NSCAssert(whitestIn(highlightedItem, textRect) > 0.97, @"%@：高亮候选字是白色", theme[0]);
                NSCAssert(whitestIn(highlightedItem, NSMakeRect(6, 3, textOrigin - 6, NSHeight(highlightedItem.bounds) - 6)) > 0.8,
                          @"%@：高亮编号是白色", theme[0]);
                if ([theme[0] isEqualToString:@"light"])
                    NSCAssert(whitestIn(plainItem, plainItem.bounds) < 0.8, @"没高亮的候选字不是白色");
                NSAttributedString *label = [highlightedItem valueForKey:@"label"];
                NSCAssert([[label attribute:NSForegroundColorAttributeName atIndex:0 effectiveRange:NULL] isEqual:NSColor.labelColor] &&
                          [[label attribute:NSForegroundColorAttributeName atIndex:label.length - 1 effectiveRange:NULL] isEqual:NSColor.secondaryLabelColor],
                          @"白字只在画的时候换，候选文字本身的颜色不改");
            }
        }
        QTTestIncreaseContrast = YES;
        [NSWorkspace.sharedWorkspace.notificationCenter postNotificationName:NSWorkspaceAccessibilityDisplayOptionsDidChangeNotification object:NSWorkspace.sharedWorkspace];
        QTTestIncreaseContrast = NO;
        [NSWorkspace.sharedWorkspace.notificationCenter postNotificationName:NSWorkspaceAccessibilityDisplayOptionsDidChangeNotification object:NSWorkspace.sharedWorkspace];
        NSCAssert(![[[[panel valueForKey:@"items"] firstObject] valueForKey:@"increaseContrast"] boolValue], @"切换增强对比度时候选项跟着变");
        panel.theme = @"system";

        // #44：最上面一行拼音，一直显示；字号 × 0.87、行高 × 1.4；候选和 ⌄ 下移一行。
        for (NSArray *expected in @[@[@11, @10, @15, @23], @[@15, @13, @21, @32], @[@22, @19, @31, @46]]) {
            panel.candidateFontSize = [expected[0] doubleValue];
            [panel showCandidates:fixture(shortWords(9)) highlightedIndex:0 preedit:@"wei'bo" anchorRect:anchor page:0 hasNextPage:YES];
            NSFont *pinyinFont = [pinyinText(panel) attribute:NSFontAttributeName atIndex:0 effectiveRange:NULL];
            CGFloat top = [expected[2] doubleValue];
            NSCAssert(pinyinFont.pointSize == [expected[1] doubleValue], @"字号 %@：拼音字号 %@（%.0f）", expected[0], expected[1], pinyinFont.pointSize);
            NSCAssert(NSHeight(pinyinView(panel).frame) == top && NSMinY(pinyinView(panel).frame) == 0, @"字号 %@：拼音行高 %@", expected[0], expected[2]);
            NSCAssert(NSHeight(window.frame) == top + [expected[3] doubleValue], @"字号 %@：横条高 = 拼音行 + 候选行（%.0f）", expected[0], NSHeight(window.frame));
            NSCAssert(NSMinY(chevron(panel).frame) == top, @"⌄ 跟着候选下移一行");
            for (NSValue *frame in frames(panel)) NSCAssert(NSMinY(frame.rectValue) == top, @"候选在拼音行下面");
        }
        panel.candidateFontSize = 15;
        [panel showCandidates:fixture(shortWords(9)) highlightedIndex:0 preedit:@"wei'bo" anchorRect:anchor page:0 hasNextPage:YES];
        NSCAssert([pinyinText(panel).string isEqualToString:@"wei'bo"], @"平时显示 preedit：%@", pinyinText(panel).string);
        NSCAssert([[pinyinText(panel) attribute:NSForegroundColorAttributeName atIndex:0 effectiveRange:NULL] isEqual:NSColor.secondaryLabelColor], @"拼音是次要文字灰");
        NSCAssert(NSMinX(pinyinView(panel).frame) == 10, @"拼音行左边和第一个候选的编号对齐");
        NSCAssert([pinyinView(panel) hitTest:NSMakePoint(15, 5)] == nil, @"拼音行不接收鼠标");
        NSCAssert([[pinyinView(panel) accessibilityLabel] isEqualToString:@"拼音 wei'bo"], @"旁白读拼音");
        [panel showCandidates:@[] highlightedIndex:0 preedit:@"" anchorRect:anchor page:0 hasNextPage:NO];

        // 纠错候选被高亮时换成它的拼音：漏打红色下划线、多打红色删除线；移回普通候选恢复 preedit。
        NSArray *zhenji = @[[[NSAttributedString alloc] initWithString:@"真迹"], [[NSAttributedString alloc] initWithString:@"征集"],
                            corrected(@"政绩", @"zhen{g}'ji"), corrected(@"整机", @"zheng[g]'ji")];
        [panel showCandidates:zhenji highlightedIndex:0 preedit:@"zhen'ji" anchorRect:anchor page:0 hasNextPage:YES];
        CGFloat barWidth = NSWidth(window.frame);
        NSCAssert([pinyinText(panel).string isEqualToString:@"zhen'ji"], @"高亮普通候选时是 preedit");
        [panel moveHighlight:QTPanelDirectionRight];
        [panel moveHighlight:QTPanelDirectionRight];
        NSAttributedString *row = pinyinText(panel);
        NSCAssert([row.string isEqualToString:@"zheng'ji"], @"→ 到「政绩」拼音行跟着变：%@", row.string);
        NSCAssert([[row attribute:NSForegroundColorAttributeName atIndex:4 effectiveRange:NULL] isEqual:NSColor.systemRedColor] &&
                  [[row attribute:NSUnderlineStyleAttributeName atIndex:4 effectiveRange:NULL] integerValue] == NSUnderlineStyleSingle &&
                  ![row attribute:NSStrikethroughStyleAttributeName atIndex:4 effectiveRange:NULL], @"补出来的 g 红色 + 下划线");
        NSCAssert([[row attribute:NSForegroundColorAttributeName atIndex:3 effectiveRange:NULL] isEqual:NSColor.secondaryLabelColor] &&
                  ![row attribute:NSUnderlineStyleAttributeName atIndex:3 effectiveRange:NULL], @"其他字母照常是灰色");
        NSCAssert([[pinyinView(panel) accessibilityLabel] hasSuffix:@"已纠正"], @"旁白说明已纠正");
        [panel moveHighlight:QTPanelDirectionRight];
        row = pinyinText(panel);
        NSCAssert([row.string isEqualToString:@"zhengg'ji"] && [[row attribute:NSStrikethroughStyleAttributeName atIndex:5 effectiveRange:NULL] integerValue] == NSUnderlineStyleSingle &&
                  [[row attribute:NSStrikethroughColorAttributeName atIndex:5 effectiveRange:NULL] isEqual:NSColor.systemRedColor] &&
                  [[row attribute:NSForegroundColorAttributeName atIndex:5 effectiveRange:NULL] isEqual:NSColor.systemRedColor], @"多打的 g 红色 + 删除线");
        NSCAssert(NSWidth(window.frame) == barWidth, @"换高亮时横条宽度不变");
        [panel setHighlightedIndex:0];
        NSCAssert([pinyinText(panel).string isEqualToString:@"zhen'ji"] && ![[pinyinView(panel) accessibilityLabel] hasSuffix:@"已纠正"], @"移回普通候选恢复 preedit");
        // 控制器重画时高亮就在纠错候选上（例如 = 翻到它）也直接显示。
        [panel showCandidates:zhenji highlightedIndex:2 preedit:@"zhen'ji" anchorRect:anchor page:0 hasNextPage:YES];
        NSCAssert([pinyinText(panel).string isEqualToString:@"zheng'ji"], @"重画时高亮在纠错候选上");

        // 网格：拼音行也在最上面，⌃ 和第一行候选、分隔线都下移一行。
        panel.gridMode = YES;
        [panel showCandidates:[zhenji arrayByAddingObjectsFromArray:fixture(shortWords(30))] highlightedIndex:2 preedit:@"zhen'ji"
                   anchorRect:anchor page:0 hasNextPage:YES];
        NSCAssert([pinyinText(panel).string isEqualToString:@"zheng'ji"], @"网格里也显示纠错拼音");
        NSCAssert(NSMinY(chevron(panel).frame) == 21 && NSMinY([[[panel valueForKey:@"items"] firstObject] frame]) == 21, @"网格整体下移一行");
        NSUInteger gridRowCount = [[panel valueForKey:@"rows"] count];
        NSCAssert(NSHeight(window.frame) == 21 + gridRowCount * 32, @"网格高 = 拼音行 + 行数 × 行高（%.0f）", NSHeight(window.frame));
        for (NSView *view in [[panel valueForKey:@"content"] subviews])
            if ([view isKindOfClass:NSBox.class]) NSCAssert(NSMinY(view.frame) > 21, @"分隔线在拼音行下面");
        [panel moveHighlight:QTPanelDirectionLeft];
        NSCAssert([pinyinText(panel).string isEqualToString:@"zhen'ji"], @"网格里移开纠错候选恢复 preedit");
        panel.gridMode = NO;

        // 太长：横条不超过最宽，截掉前面。
        NSString *longPinyin = @"wo'xiang'qu'kan'kan'hai'bian'ran'hou'zai'qu'chi'fan'ran'hou'hui'jia'shui'jiao'ming'tian'zai'shuo'ba";
        [panel showCandidates:fixture(@[@"我", @"窝"]) highlightedIndex:0 preedit:longPinyin anchorRect:anchor page:0 hasNextPage:NO];
        NSCAssert(NSWidth(window.frame) <= 480, @"长拼音不把横条撑过最宽（%.0f）", NSWidth(window.frame));
        NSParagraphStyle *style = [pinyinText(panel) attribute:NSParagraphStyleAttributeName atIndex:0 effectiveRange:NULL];
        NSCAssert(style.lineBreakMode == NSLineBreakByTruncatingHead, @"长拼音截掉前面");
        [panel showCandidates:fixture(@[@"我", @"窝"]) highlightedIndex:0 preedit:@"wo'xiang'qu'kan'kan" anchorRect:anchor page:0 hasNextPage:NO];
        NSCAssert(NSWidth(window.frame) >= ceil(pinyinText(panel).size.width) + 20, @"拼音比候选长时横条加宽到放得下（%.0f）", NSWidth(window.frame));

        // #42（11-05）：微信表情代码画成系统 Emoji 预览 + 小号灰色「微信」标记；旁白读「微笑，微信表情」；不截断。
        panel.gridMode = NO; panel.theme = @"light";
        for (NSNumber *size in @[@15, @11, @22]) {
            panel.candidateFontSize = size.doubleValue;
            NSArray *wechat = @[[[NSAttributedString alloc] initWithString:@"微笑"], QTWeChatEmojiLabel(@"😊", @"[微笑]", @{}),
                                [[NSAttributedString alloc] initWithString:@"微小"], [[NSAttributedString alloc] initWithString:@"[旺柴]"]];
            [panel showCandidates:wechat highlightedIndex:1 preedit:@"wei'xiao" anchorRect:anchor page:0 hasNextPage:YES];
            NSArray *items = [panel valueForKey:@"items"];
            NSCAssert(items.count == 4, @"字号 %@：四个都放得下", size);
            NSView *emojiItem = items[1];
            NSAttributedString *label = [emojiItem valueForKey:@"label"];
            NSCAssert([label.string isEqualToString:@"😊  微信"], @"预览 + 微信标记：%@", label.string);
            NSFont *emojiFont = [label attribute:NSFontAttributeName atIndex:0 effectiveRange:NULL];
            NSCAssert(emojiFont.pointSize == size.doubleValue, @"预览 Emoji 和普通候选同字号（%.0f）", emojiFont.pointSize);
            NSFont *glossSize = annotationFontOf([panel styledLabel:annotated(@"复盘", @"review", @"gloss")]);
            NSCAssert(annotationFontOf(label).pointSize == glossSize.pointSize, @"微信标记和英文释义同字号（%.0f / %.0f）", annotationFontOf(label).pointSize, glossSize.pointSize);
            NSCAssert([[label attribute:NSForegroundColorAttributeName atIndex:label.length - 1 effectiveRange:NULL] isEqual:NSColor.secondaryLabelColor] &&
                      [[label attribute:NSForegroundColorAttributeName atIndex:0 effectiveRange:NULL] isEqual:NSColor.labelColor], @"标记灰色、预览正常色");
            CGFloat textOrigin = [[emojiItem valueForKey:@"textOrigin"] doubleValue];
            NSCAssert(ceil(label.size.width) <= NSWidth(emojiItem.frame) - textOrigin - 4, @"字号 %@：「😊  微信」不截断（%.0f / %.0f）", size, label.size.width, NSWidth(emojiItem.frame));
            NSCAssert([[emojiItem accessibilityLabel] isEqualToString:@"2 微笑，微信表情"] && [emojiItem.toolTip isEqualToString:@"微笑，微信表情"],
                      @"旁白：%@", [emojiItem accessibilityLabel]);
            NSCAssert([[items[3] accessibilityLabel] isEqualToString:@"4 [旺柴]"] && [[[items[3] valueForKey:@"label"] string] isEqualToString:@"[旺柴]"], @"没预览的照旧显示文字");
            NSCAssert([pinyinText(panel).string isEqualToString:@"wei'xiao"], @"高亮表情时拼音行是 preedit");
            if (size.integerValue == 15) {
                // 高亮：标记白 85%（方案 A），不是纯白。
                CGFloat markX = textOrigin + ceil([[label attributedSubstringFromRange:NSMakeRange(0, label.length - 2)] size].width);
                CGFloat markWhite = whitestIn(emojiItem, NSMakeRect(markX, 3, NSWidth(emojiItem.bounds) - markX - 2, NSHeight(emojiItem.bounds) - 6));
                NSCAssert(markWhite > 0.8 && markWhite < 0.95, @"高亮时「微信」是白 85%%（%.2f）", markWhite);
                [panel setHighlightedIndex:0];
                NSCAssert(whitestIn(emojiItem, NSMakeRect(markX, 3, NSWidth(emojiItem.bounds) - markX - 2, NSHeight(emojiItem.bounds) - 6)) < 0.8, @"没高亮时标记是灰色");
            }
        }
        panel.candidateFontSize = 15;
        // 网格：标记也在，整格占位、不截断，读法一样。
        panel.gridMode = YES;
        NSMutableArray *wechatGrid = [@[[[NSAttributedString alloc] initWithString:@"微笑"], QTWeChatEmojiLabel(@"🤦", @"[捂脸]", @{})] mutableCopy];
        [wechatGrid addObjectsFromArray:fixture(shortWords(20))];
        [panel showCandidates:wechatGrid highlightedIndex:1 preedit:@"wu'lian" anchorRect:anchor page:0 hasNextPage:YES];
        NSView *gridEmoji = [panel valueForKey:@"items"][1];
        NSAttributedString *gridLabel = [gridEmoji valueForKey:@"label"];
        CGFloat gridCell = [[panel valueForKey:@"cellWidth"] doubleValue];
        NSCAssert(fmod(NSWidth(gridEmoji.frame), gridCell) < 0.5 && ceil(gridLabel.size.width) <= NSWidth(gridEmoji.frame) - [[gridEmoji valueForKey:@"textOrigin"] doubleValue] - 4,
                  @"网格里「🤦  微信」按整格占位、不截断（%.0f / 格 %.0f）", NSWidth(gridEmoji.frame), gridCell);
        NSCAssert([[gridEmoji accessibilityLabel] isEqualToString:@"2 捂脸，微信表情"], @"网格旁白：%@", [gridEmoji accessibilityLabel]);
        NSUInteger first = [[[panel valueForKey:@"rows"] firstObject] count];
        NSCAssert(first >= 3, @"网格第一行仍放得下几个（%lu）", (unsigned long)first);

        panel.gridMode = NO;
        [panel hide];
    }
    printf("PASS: compact bar, long-sentence limit, grid rows/cells, arrow edges, numbered row, hover ignored, click and chevron, #27 G2–G7 G9, #39 scheme A highlight, #44 pinyin row, #42 WeChat emoji preview\n");
    return 0;
}
