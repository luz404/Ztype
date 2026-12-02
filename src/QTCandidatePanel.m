#import "QTCandidatePanel.h"
#import <QuartzCore/QuartzCore.h>

static const NSUInteger QTCompactLimit = 9;
static const NSUInteger QTGridColumns = 8;
static const NSUInteger QTGridRows = 6;
// 横条最宽 = 字号 × 32（#27 G3）：15 号仍 480。
static const CGFloat QTCompactWidthPerPoint = 32;
// 英文释义最多约 12 个英文字母宽（#27 G4）。
static const CGFloat QTGlossMaximumLetters = 12;
// macOS 最小可读字号（HIG），编号和注释都不小于它（#27 G5、G6）。
static const CGFloat QTMinimumReadableFontSize = 10;
static const CGFloat QTItemMaximumWidth = 220;
static const CGFloat QTChevronWidth = 26;
static const CGFloat QTPadding = 4;
static const CGFloat QTCornerRadius = 9;
// #39 选中样式 = 方案 A「柔和实心 + 白字」（用户 11-02 选定）：强调色实心块打一点透明，白字，释义和编号白 85%。
// 浅色透明度 82% → 90%，并把强调色往黑里调到「白字 ≥ 4.5:1」为止（按最坏的底算：浅色后面纯白、深色后面 #404040）；
// 蓝色浅色约调 16%，深色不用调。增强对比度：实心，至少往黑里调 30%。
static const CGFloat QTHighlightAlphaLight = 0.90;
static const CGFloat QTHighlightAlphaDark = 0.72;
static const CGFloat QTHighlightBackdropLight = 1.0;
static const CGFloat QTHighlightBackdropDark = 64.0 / 255;
static const CGFloat QTHighlightContrastDarken = 0.30;
static const CGFloat QTHighlightMinimumTextContrast = 4.5;
static const CGFloat QTHighlightSecondaryTextAlpha = 0.85;
// #44 拼音行：字号 = 候选字号 × 0.87（最小 10），行高 = 候选字号 × 1.4。
static const CGFloat QTPinyinFontScale = 0.87;
static const CGFloat QTPinyinRowScale = 1.4;

// 系统色按视图的普通深 / 浅色（含增强对比度版）外观取成 sRGB 定值。毛玻璃里的外观是 Vibrant 版，
// 系统色在那里解析成靠混合模式才显出来的不透明灰，取定值（加透明度、画进图标）前必须先切过来（#27 G7、#39）。
static NSColor *QTResolvedColor(NSView *view, NSColor *color, BOOL *dark) {
    NSAppearanceName name = [view.effectiveAppearance bestMatchFromAppearancesWithNames:@[NSAppearanceNameAqua, NSAppearanceNameDarkAqua,
        NSAppearanceNameAccessibilityHighContrastAqua, NSAppearanceNameAccessibilityHighContrastDarkAqua]] ?: NSAppearanceNameAqua;
    if (dark) *dark = [name isEqualToString:NSAppearanceNameDarkAqua] || [name isEqualToString:NSAppearanceNameAccessibilityHighContrastDarkAqua];
    __block NSColor *resolved = nil;
    [[NSAppearance appearanceNamed:name] performAsCurrentDrawingAppearance:^{
        resolved = [color colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
    }];
    return resolved ?: color;
}

@interface QTNonactivatingPanel : NSPanel
@end
@implementation QTNonactivatingPanel
- (BOOL)canBecomeKeyWindow { return NO; }
- (BOOL)canBecomeMainWindow { return NO; }
@end

// Menu material like the system's own pop-up menus and candidate windows.
@interface QTPanelBackgroundView : NSVisualEffectView
@property(nonatomic, copy) void (^scrollItem)(NSInteger delta);
@end
@implementation QTPanelBackgroundView {
    CGFloat _scrollAccumulator;
}
- (BOOL)acceptsFirstMouse:(NSEvent *)event { return YES; }
- (BOOL)needsPanelToBecomeKey { return NO; }
- (void)scrollWheel:(NSEvent *)event {
    if (!self.scrollItem) return;
    _scrollAccumulator += event.hasPreciseScrollingDeltas ? event.scrollingDeltaY / 24 : event.scrollingDeltaY;
    if (fabs(_scrollAccumulator) < 1) return;
    NSInteger delta = _scrollAccumulator < 0 ? 1 : -1;
    _scrollAccumulator = 0;
    self.scrollItem(delta);
}
@end

// 「增强对比度」打开时的 1 点系统分隔线色描边（#27 G2）；只画线，不接收鼠标。
@interface QTPanelBorderView : NSView
@end
@implementation QTPanelBorderView
- (NSView *)hitTest:(NSPoint)point { return nil; }
- (BOOL)isAccessibilityElement { return NO; }
- (void)drawRect:(NSRect)dirtyRect {
    [NSColor.separatorColor setStroke];
    NSBezierPath *path = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(self.bounds, 0.5, 0.5)
                                                         xRadius:QTCornerRadius - 0.5 yRadius:QTCornerRadius - 0.5];
    path.lineWidth = 1;
    [path stroke];
}
- (void)viewDidChangeEffectiveAppearance { self.needsDisplay = YES; }
@end

@interface QTPanelContentView : NSView
@end
@implementation QTPanelContentView
- (BOOL)isFlipped { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent *)event { return YES; }
- (BOOL)needsPanelToBecomeKey { return NO; }
@end

@interface QTPanelButton : NSButton
// 设了就把这个符号按 symbolColor 画成图标，不走模板着色（#27 G7）。
@property(nonatomic, strong) NSImage *coloredSymbol;
@property(nonatomic, strong) NSColor *symbolColor;
@end
@implementation QTPanelButton
- (BOOL)acceptsFirstMouse:(NSEvent *)event { return YES; }
- (BOOL)needsPanelToBecomeKey { return NO; }
- (BOOL)acceptsFirstResponder { return NO; }
// 系统色要按按钮自己的深浅色取成定值再画进图标；候选框永远不是当前窗口，
// 模板图标会被 AppKit 再调淡，灰上加淡就看不见了。
- (void)updateSymbolImage {
    if (!self.coloredSymbol) return;
    NSColor *resolved = QTResolvedColor(self, self.symbolColor, NULL);
    NSImage *symbol = self.coloredSymbol;
    NSImage *tinted = [NSImage imageWithSize:symbol.size flipped:NO drawingHandler:^BOOL(NSRect rect) {
        // 先用不透明的颜色盖住符号形状，再整体按颜色的透明度画；直接用半透明色盖会混进模板的黑色。
        CGContextRef context = NSGraphicsContext.currentContext.CGContext;
        CGContextSetAlpha(context, resolved.alphaComponent);
        CGContextBeginTransparencyLayer(context, NULL);
        [symbol drawInRect:rect];
        [[resolved colorWithAlphaComponent:1] set];
        NSRectFillUsingOperation(rect, NSCompositingOperationSourceAtop);
        CGContextEndTransparencyLayer(context);
        return YES;
    }];
    tinted.accessibilityDescription = symbol.accessibilityDescription;
    self.image = tinted;
}
- (void)viewDidChangeEffectiveAppearance { [super viewDidChangeEffectiveAppearance]; [self updateSymbolImage]; }
- (void)viewDidMoveToWindow { [super viewDidMoveToWindow]; [self updateSymbolImage]; }
@end

@interface QTCandidateItemView : NSView
@property(nonatomic, copy) NSAttributedString *label;
// 候选原文（不截断），用于全文提示和旁白。
@property(nonatomic, copy) NSString *fullText;
@property(nonatomic) NSUInteger index;
// 0 hides the number; its slot stays reserved so text never shifts (#19).
@property(nonatomic) NSUInteger number;
@property(nonatomic) BOOL highlighted;
// 面板传进来（不在这里读 NSWorkspace），截图测试替换面板的 increaseContrast 就能出增强对比度图（#39）。
@property(nonatomic) BOOL increaseContrast;
@property(nonatomic, strong) NSFont *numberFont;
@property(nonatomic) CGFloat numberSlot;
@property(nonatomic, copy) void (^ruleItem)(NSUInteger index, NSString *action);
@property(nonatomic, copy) void (^selectItem)(NSUInteger index);
@end

// 鼠标经过候选不改高亮，只有单击才选（#24）。
@implementation QTCandidateItemView
- (BOOL)isFlipped { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent *)event { return YES; }
- (BOOL)needsPanelToBecomeKey { return NO; }
- (BOOL)acceptsFirstResponder { return NO; }
- (BOOL)isAccessibilityElement { return YES; }
- (NSString *)accessibilityRole { return NSAccessibilityButtonRole; }
// 旁白读屏幕上显示的编号；没显示编号的格子只读词（#27 G9）。
- (NSString *)accessibilityLabel {
    NSString *text = self.fullText ?: self.label.string;
    return self.number ? [NSString stringWithFormat:@"%lu %@", (unsigned long)self.number, text] : text;
}
- (BOOL)isAccessibilitySelected { return self.highlighted; }
- (NSString *)accessibilityHelp { return @"单击输入此候选；数字键选择同一候选。"; }
- (BOOL)accessibilityPerformPress {
    if (!self.selectItem) return NO;
    self.selectItem(self.index);
    return YES;
}
- (void)setHighlighted:(BOOL)highlighted { _highlighted = highlighted; self.needsDisplay = YES; }
- (void)setNumber:(NSUInteger)number { _number = number; self.needsDisplay = YES; }
- (void)mouseDown:(NSEvent *)event {
    // Commit on the initial click without activating the IME's application.
    if (self.selectItem) self.selectItem(self.index);
}
- (void)rightMouseDown:(NSEvent *)event {
    if (!self.ruleItem) return;
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"候选管理"];
    for (NSArray *entry in @[@[@"固定为首选", @"pin"], @[@"取消固定 / 恢复", @"restore"], @[@"不再显示这个候选", @"hide"], @[@"移除这个词的学习记录", @"forget"]]) {
        NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:entry[0] action:@selector(applyRule:) keyEquivalent:@""];
        item.target = self; item.representedObject = entry[1]; [menu addItem:item];
    }
    [NSMenu popUpContextMenu:menu withEvent:event forView:self];
}
- (void)applyRule:(NSMenuItem *)sender { if (self.ruleItem) self.ruleItem(self.index, sender.representedObject); }
// Horizontal inset of the text inside an item; constant for every item.
- (CGFloat)textOrigin { return 6 + self.numberSlot; }
- (void)setIncreaseContrast:(BOOL)increaseContrast { _increaseContrast = increaseContrast; self.needsDisplay = YES; }
- (void)viewDidChangeEffectiveAppearance { [super viewDidChangeEffectiveAppearance]; self.needsDisplay = YES; }
// WCAG 相对亮度。
static CGFloat QTLinear(CGFloat c) { return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4); }
static CGFloat QTLuminance(CGFloat r, CGFloat g, CGFloat b) { return 0.2126 * QTLinear(r) + 0.7152 * QTLinear(g) + 0.0722 * QTLinear(b); }
// #39 方案 A 的高亮底：强调色往黑里调 darken 再加透明度 alpha。至少调 minimumDarken；不够的话再调深，
// 直到叠在灰度 backdrop 上时白字对比度 ≥ 4.5:1（二分找最小的调整量，任何强调色都成立）。
static NSColor *QTHighlightFill(NSColor *accent, CGFloat alpha, CGFloat backdrop, CGFloat minimumDarken) {
    CGFloat r = accent.redComponent, g = accent.greenComponent, b = accent.blueComponent;
    BOOL (^readable)(CGFloat) = ^BOOL(CGFloat darken) {
        CGFloat keep = alpha * (1 - darken), behind = (1 - alpha) * backdrop;
        return 1.05 / (QTLuminance(r * keep + behind, g * keep + behind, b * keep + behind) + 0.05) >= QTHighlightMinimumTextContrast;
    };
    CGFloat darken = minimumDarken;
    if (!readable(darken)) {
        CGFloat low = darken, high = 1;
        for (int i = 0; i < 20; ++i) { CGFloat mid = (low + high) / 2; if (readable(mid)) high = mid; else low = mid; }
        darken = high;
    }
    return [NSColor colorWithSRGBRed:r * (1 - darken) green:g * (1 - darken) blue:b * (1 - darken) alpha:alpha];
}
// #39：每次重画都重新取色，换深浅色、换强调色都跟着变。块的大小、圆角、缩进不变，字号字重不变（#19 字不跳）。
- (void)drawHighlight {
    BOOL dark = NO;
    NSColor *accent = QTResolvedColor(self, NSColor.controlAccentColor, &dark);
    NSColor *fill = self.increaseContrast ? QTHighlightFill(accent, 1, 0, QTHighlightContrastDarken)
        : QTHighlightFill(accent, dark ? QTHighlightAlphaDark : QTHighlightAlphaLight, dark ? QTHighlightBackdropDark : QTHighlightBackdropLight, 0);
    [fill setFill];
    [[NSBezierPath bezierPathWithRoundedRect:NSInsetRect(self.bounds, 1, 3) xRadius:5 yRadius:5] fill];
}
- (void)drawRect:(NSRect)dirtyRect {
    if (self.highlighted) [self drawHighlight];
    // #39 方案 A：高亮项候选白字，释义 / 注释和编号白 85%；没高亮的候选 labelColor、释义 secondaryLabelColor（styledLabel 里定好）、编号 secondaryLabelColor。
    NSColor *white = [NSColor colorWithSRGBRed:1 green:1 blue:1 alpha:1];
    NSColor *secondaryWhite = [white colorWithAlphaComponent:QTHighlightSecondaryTextAlpha];
    if (self.number) {
        NSDictionary *attributes = @{NSFontAttributeName: self.numberFont,
                                     NSForegroundColorAttributeName: self.highlighted ? secondaryWhite : NSColor.secondaryLabelColor};
        NSString *number = [NSString stringWithFormat:@"%lu", (unsigned long)self.number];
        CGFloat height = ceil([number sizeWithAttributes:attributes].height);
        [number drawAtPoint:NSMakePoint(6, floor((NSHeight(self.bounds) - height) / 2)) withAttributes:attributes];
    }
    NSAttributedString *label = self.label;
    if (self.highlighted) {
        NSMutableAttributedString *recolored = [label mutableCopy];
        [label enumerateAttribute:QTCandidateAnnotationAttribute inRange:NSMakeRange(0, label.length) options:0
                       usingBlock:^(id kind, NSRange range, BOOL *stop) {
            [recolored addAttribute:NSForegroundColorAttributeName value:kind ? secondaryWhite : white range:range];
        }];
        label = recolored;
    }
    CGFloat x = [self textOrigin];
    CGFloat textHeight = MIN(NSHeight(self.bounds) - 2, ceil(label.size.height));
    [label drawInRect:NSMakeRect(x, floor((NSHeight(self.bounds) - textHeight) / 2), MAX(0, NSWidth(self.bounds) - x - 4), textHeight)];
}
@end

// #44 候选框最上面一行拼音：平时是 preedit，高亮到纠错候选时是对齐后的拼音（错的红色划掉、漏的红色补上）。
// 只显示，不接收鼠标；太长截掉前面（光标在末尾，后面更有用）。
@interface QTPinyinRowView : NSView
@property(nonatomic, copy) NSAttributedString *text;
@property(nonatomic) BOOL corrected;
@end
@implementation QTPinyinRowView
- (BOOL)isFlipped { return YES; }
- (NSView *)hitTest:(NSPoint)point { return nil; }
- (BOOL)isAccessibilityElement { return YES; }
- (NSString *)accessibilityRole { return NSAccessibilityStaticTextRole; }
- (NSString *)accessibilityLabel {
    NSString *pinyin = self.text.string.length ? [@"拼音 " stringByAppendingString:self.text.string] : @"拼音";
    return self.corrected ? [pinyin stringByAppendingString:@"，已纠正"] : pinyin;
}
- (void)setText:(NSAttributedString *)text { _text = [text copy]; self.needsDisplay = YES; }
- (void)drawRect:(NSRect)dirtyRect {
    if (!self.text.length) return;
    CGFloat height = MIN(NSHeight(self.bounds), ceil(self.text.size.height));
    CGFloat y = floor((NSHeight(self.bounds) - height) / 2);
    if (ceil(self.text.size.width) > NSWidth(self.bounds)) {
        // 放不下：系统截掉前面，下划线用系统的。
        [self.text drawWithRect:NSMakeRect(0, y, NSWidth(self.bounds), height)
                        options:NSStringDrawingUsesLineFragmentOrigin | NSStringDrawingTruncatesLastVisibleLine];
        return;
    }
    // 补出来的字母常是 g、j、y 这类有下伸的字母，系统下划线和红色字母叠在一起看不出来；
    // 自己在下伸部分下面再画一条红线（不靠颜色也能看出「这是补的」）。
    NSMutableAttributedString *plain = [self.text mutableCopy];
    [plain removeAttribute:NSUnderlineStyleAttributeName range:NSMakeRange(0, plain.length)];
    NSTextStorage *storage = [[NSTextStorage alloc] initWithAttributedString:plain];
    NSLayoutManager *layout = [[NSLayoutManager alloc] init];
    NSTextContainer *container = [[NSTextContainer alloc] initWithSize:NSMakeSize(CGFLOAT_MAX, CGFLOAT_MAX)];
    container.lineFragmentPadding = 0;
    [layout addTextContainer:container];
    [storage addLayoutManager:layout];
    NSRange glyphs = [layout glyphRangeForTextContainer:container];
    NSPoint origin = NSMakePoint(0, y);
    [layout drawGlyphsForGlyphRange:glyphs atPoint:origin];
    [self.text enumerateAttribute:NSUnderlineStyleAttributeName inRange:NSMakeRange(0, self.text.length) options:0
                       usingBlock:^(id style, NSRange range, BOOL *stop) {
        if (![style integerValue]) return;
        NSRange glyphRange = [layout glyphRangeForCharacterRange:range actualCharacterRange:NULL];
        NSRect box = [layout boundingRectForGlyphRange:glyphRange inTextContainer:container];
        NSRect fragment = [layout lineFragmentRectForGlyphAtIndex:glyphRange.location effectiveRange:NULL];
        NSFont *font = [self.text attribute:NSFontAttributeName atIndex:range.location effectiveRange:NULL] ?: [NSFont systemFontOfSize:13];
        CGFloat baseline = origin.y + NSMinY(fragment) + [layout locationForGlyphAtIndex:glyphRange.location].y;
        CGFloat lineY = MIN(NSHeight(self.bounds) - 1, round(baseline - font.descender + 1.5)) + 0.5;
        NSColor *color = [self.text attribute:NSUnderlineColorAttributeName atIndex:range.location effectiveRange:NULL] ?: NSColor.systemRedColor;
        [color setStroke];
        NSBezierPath *line = [NSBezierPath bezierPath];
        line.lineWidth = 1;
        [line moveToPoint:NSMakePoint(origin.x + NSMinX(box), lineY)];
        [line lineToPoint:NSMakePoint(origin.x + NSMaxX(box), lineY)];
        [line stroke];
    }];
}
@end

@implementation QTCandidatePanel {
    QTNonactivatingPanel *_window;
    QTPanelBackgroundView *_background;
    QTPanelContentView *_content;
    QTPanelBorderView *_border;
    QTPinyinRowView *_pinyinRow;
    NSString *_preedit;
    NSString *_announcedText;
    BOOL _shown;
    NSArray<NSAttributedString *> *_candidates;
    NSMutableArray<QTCandidateItemView *> *_items;
    // Candidate indices per displayed row (one row when compact).
    NSMutableArray<NSArray<NSNumber *> *> *_rows;
    NSRect _anchor;
    NSInteger _page;
    BOOL _hasNextPage;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _candidateFontSize = 15;
        _theme = @"system";
        _candidates = @[];
        _items = [NSMutableArray array];
        _rows = [NSMutableArray array];
        _window = [[QTNonactivatingPanel alloc] initWithContentRect:NSMakeRect(0, 0, 320, 32)
            styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
            backing:NSBackingStoreBuffered defer:NO];
        _window.title = @"Ztype 候选";
        _window.accessibilityLabel = @"Ztype 候选";
        _window.floatingPanel = YES;
        _window.becomesKeyOnlyIfNeeded = YES;
        _window.hidesOnDeactivate = NO;
        _window.worksWhenModal = YES;
        _window.level = NSPopUpMenuWindowLevel;
        _window.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
            NSWindowCollectionBehaviorFullScreenAuxiliary | NSWindowCollectionBehaviorTransient |
            NSWindowCollectionBehaviorIgnoresCycle;
        _window.opaque = NO;
        _window.backgroundColor = NSColor.clearColor;
        _window.hasShadow = YES;
        _window.releasedWhenClosed = NO;
        _background = [[QTPanelBackgroundView alloc] initWithFrame:NSMakeRect(0, 0, 320, 32)];
        _background.material = NSVisualEffectMaterialMenu;
        _background.blendingMode = NSVisualEffectBlendingModeBehindWindow;
        _background.state = NSVisualEffectStateActive;
        _background.maskImage = [self roundedMask];
        __weak QTCandidatePanel *weakSelf = self;
        _background.scrollItem = ^(NSInteger delta) {
            QTCandidatePanel *owner = weakSelf;
            if (owner.gridMode && owner.pageHandler) owner.pageHandler(delta);
        };
        _content = [[QTPanelContentView alloc] initWithFrame:_background.bounds];
        _content.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        [_background addSubview:_content];
        _border = [[QTPanelBorderView alloc] initWithFrame:_background.bounds];
        _border.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        [_background addSubview:_border positioned:NSWindowAbove relativeTo:_content];
        _window.contentView = _background;
        _preedit = @"";
        [self updateContrastBorder];
        // 用户在系统设置里切换「增强对比度」时实时更新描边（#27 G2）。
        [NSWorkspace.sharedWorkspace.notificationCenter addObserver:self selector:@selector(accessibilityDisplayOptionsChanged:)
            name:NSWorkspaceAccessibilityDisplayOptionsDidChangeNotification object:nil];
    }
    return self;
}

- (BOOL)increaseContrast { return NSWorkspace.sharedWorkspace.accessibilityDisplayShouldIncreaseContrast; }
- (void)updateContrastBorder {
    _border.hidden = ![self increaseContrast];
    _border.needsDisplay = YES;
}
- (void)accessibilityDisplayOptionsChanged:(NSNotification *)notification {
    [self updateContrastBorder];
    BOOL contrast = [self increaseContrast];
    for (QTCandidateItemView *item in _items) item.increaseContrast = contrast;
}

// Rounded corners for a vibrancy view: a stretchable mask, as AppKit recommends.
- (NSImage *)roundedMask {
    CGFloat edge = 2 * QTCornerRadius + 1;
    NSImage *mask = [NSImage imageWithSize:NSMakeSize(edge, edge) flipped:NO drawingHandler:^BOOL(NSRect rect) {
        [NSColor.blackColor setFill];
        [[NSBezierPath bezierPathWithRoundedRect:rect xRadius:QTCornerRadius yRadius:QTCornerRadius] fill];
        return YES;
    }];
    mask.capInsets = NSEdgeInsetsMake(QTCornerRadius, QTCornerRadius, QTCornerRadius, QTCornerRadius);
    mask.resizingMode = NSImageResizingModeStretch;
    return mask;
}

- (CGFloat)fontSize { return MAX(11, MIN(22, _candidateFontSize)); }
- (NSFont *)numberFont {
    return [NSFont monospacedDigitSystemFontOfSize:MAX(QTMinimumReadableFontSize, round([self fontSize] * 0.72)) weight:NSFontWeightRegular];
}
- (CGFloat)compactMaximumWidth { return [self fontSize] * QTCompactWidthPerPoint; }
// 英文释义和工具注释：候选字号 − 4，最小 10（#27 G4、G6）。
- (NSFont *)annotationFont { return [NSFont systemFontOfSize:MAX(QTMinimumReadableFontSize, [self fontSize] - 4)]; }
- (CGFloat)glossMaximumWidth {
    return ceil(QTGlossMaximumLetters * [@"x" sizeWithAttributes:@{NSFontAttributeName: [self annotationFont]}].width);
}
- (CGFloat)numberSlot { return ceil([@"9" sizeWithAttributes:@{NSFontAttributeName: [self numberFont]}].width) + 4; }
- (CGFloat)rowHeight { return round([self fontSize] * 2.1); }
- (NSFont *)pinyinFont { return [NSFont systemFontOfSize:MAX(QTMinimumReadableFontSize, round([self fontSize] * QTPinyinFontScale))]; }
- (CGFloat)pinyinRowHeight { return round([self fontSize] * QTPinyinRowScale); }
// 拼音行左右和第一个候选的编号对齐。
- (CGFloat)pinyinInset { return QTPadding + 6; }

// 这个候选被高亮时拼音行显示什么：纠错候选带的拼音，否则 preedit。
- (NSAttributedString *)pinyinSourceAtIndex:(NSInteger)index {
    if (index >= 0 && index < (NSInteger)_candidates.count && _candidates[index].length) {
        id row = [_candidates[index] attribute:QTCandidatePinyinAttribute atIndex:0 effectiveRange:NULL];
        if ([row isKindOfClass:NSAttributedString.class] && [row length]) return row;
    }
    return [[NSAttributedString alloc] initWithString:_preedit ?: @""];
}

// 拼音行样式：secondaryLabelColor；@"wrong" 红色 + 删除线，@"missing" 红色 + 下划线（线也是红色）。
- (NSAttributedString *)styledPinyin:(NSAttributedString *)source {
    NSMutableAttributedString *text = [[NSMutableAttributedString alloc] initWithString:source.string];
    NSRange entire = NSMakeRange(0, text.length);
    NSMutableParagraphStyle *paragraph = [[NSMutableParagraphStyle alloc] init];
    paragraph.lineBreakMode = NSLineBreakByTruncatingHead;
    [text addAttributes:@{NSFontAttributeName: [self pinyinFont], NSForegroundColorAttributeName: NSColor.secondaryLabelColor,
                          NSParagraphStyleAttributeName: paragraph} range:entire];
    [source enumerateAttribute:QTPinyinMarkAttribute inRange:entire options:0 usingBlock:^(id mark, NSRange range, BOOL *stop) {
        if ([mark isEqual:@"wrong"])
            [text addAttributes:@{NSForegroundColorAttributeName: NSColor.systemRedColor,
                                  NSStrikethroughStyleAttributeName: @(NSUnderlineStyleSingle),
                                  NSStrikethroughColorAttributeName: NSColor.systemRedColor} range:range];
        else if ([mark isEqual:@"missing"])
            [text addAttributes:@{NSForegroundColorAttributeName: NSColor.systemRedColor,
                                  NSUnderlineStyleAttributeName: @(NSUnderlineStyleSingle),
                                  NSUnderlineColorAttributeName: NSColor.systemRedColor} range:range];
    }];
    return text;
}

- (BOOL)pinyinIsCorrected:(NSAttributedString *)source {
    __block BOOL marked = NO;
    [source enumerateAttribute:QTPinyinMarkAttribute inRange:NSMakeRange(0, source.length) options:0 usingBlock:^(id mark, NSRange range, BOOL *stop) {
        if (mark) { marked = YES; *stop = YES; }
    }];
    return marked;
}
// One grid column fits a two-character word with its number slot.
- (CGFloat)cellWidth { return ceil(2 * [self fontSize] + [self numberSlot] + 16); }

- (NSAttributedString *)styledLabel:(NSAttributedString *)candidate {
    NSMutableAttributedString *label = [candidate mutableCopy];
    NSRange entire = NSMakeRange(0, label.length);
    [label addAttribute:NSFontAttributeName value:[NSFont systemFontOfSize:[self fontSize]] range:entire];
    [label addAttribute:NSForegroundColorAttributeName value:NSColor.labelColor range:entire];
    [candidate enumerateAttributesInRange:entire options:0 usingBlock:^(NSDictionary *attributes, NSRange range, BOOL *stop) {
        if (attributes[NSFontAttributeName]) [label addAttribute:NSFontAttributeName value:attributes[NSFontAttributeName] range:range];
        if (attributes[NSForegroundColorAttributeName]) [label addAttribute:NSForegroundColorAttributeName value:attributes[NSForegroundColorAttributeName] range:range];
    }];
    [self styleAnnotations:label];
    NSMutableParagraphStyle *paragraph = [[NSMutableParagraphStyle alloc] init];
    paragraph.lineBreakMode = NSLineBreakByTruncatingTail;
    [label addAttribute:NSParagraphStyleAttributeName value:paragraph range:NSMakeRange(0, label.length)];
    return label;
}

// 注释段统一字号和颜色；英文释义超过约 12 个字母宽时截成「…」。只改显示副本，原文仍在 toolTip 里。
- (void)styleAnnotations:(NSMutableAttributedString *)label {
    NSMutableArray<NSValue *> *glosses = [NSMutableArray array];
    [label enumerateAttribute:QTCandidateAnnotationAttribute inRange:NSMakeRange(0, label.length) options:0
                   usingBlock:^(id kind, NSRange range, BOOL *stop) {
        if (!kind) return;
        [label addAttributes:@{NSFontAttributeName: [self annotationFont], NSForegroundColorAttributeName: NSColor.secondaryLabelColor} range:range];
        if ([kind isEqual:@"gloss"]) [glosses addObject:[NSValue valueWithRange:range]];
    }];
    // 从后往前截，前面段的位置不受影响。
    for (NSValue *value in glosses.reverseObjectEnumerator) {
        NSRange range = value.rangeValue;
        NSString *segment = [label.string substringWithRange:range];
        NSUInteger lead = 0;
        while (lead < segment.length && [segment characterAtIndex:lead] == ' ') ++lead;
        NSString *gloss = [segment substringFromIndex:lead];
        NSString *shortened = [self truncatedGloss:gloss];
        if ([shortened isEqualToString:gloss]) continue;
        [label replaceCharactersInRange:NSMakeRange(range.location + lead, gloss.length) withString:shortened];
    }
}

- (NSString *)truncatedGloss:(NSString *)gloss {
    NSDictionary *attributes = @{NSFontAttributeName: [self annotationFont]};
    CGFloat limit = [self glossMaximumWidth];
    if ([gloss sizeWithAttributes:attributes].width <= limit) return gloss;
    NSCharacterSet *trailing = [NSCharacterSet characterSetWithCharactersInString:@" ;,；，(（"];
    NSString *result = @"…";
    for (NSUInteger length = gloss.length; length > 0; --length) {
        NSRange composed = [gloss rangeOfComposedCharacterSequencesForRange:NSMakeRange(0, length)];
        NSString *prefix = [gloss substringToIndex:MIN(length, NSMaxRange(composed))];
        while (prefix.length && [trailing characterIsMember:[prefix characterAtIndex:prefix.length - 1]])
            prefix = [prefix substringToIndex:prefix.length - 1];
        NSString *candidate = [prefix stringByAppendingString:@"…"];
        if ([candidate sizeWithAttributes:attributes].width <= limit) { result = candidate; break; }
    }
    return result;
}

- (CGFloat)naturalWidth:(NSAttributedString *)label {
    return ceil(label.size.width) + [self numberSlot] + 14;
}

- (NSScreen *)screenForAnchor {
    NSPoint center = NSMakePoint(NSMidX(_anchor), NSMidY(_anchor));
    for (NSScreen *screen in NSScreen.screens)
        if (NSPointInRect(center, screen.frame)) return screen;
    return NSScreen.mainScreen ?: NSScreen.screens.firstObject;
}

// 横条里还有没有更多候选：引擎还有下一个，或者 9 个里有放不下的（#27 G7）。
- (BOOL)canExpand { return _hasNextPage || _visibleCount < _candidates.count; }

- (void)addChevron:(BOOL)expand frame:(NSRect)frame {
    BOOL enabled = !expand || [self canExpand];
    QTPanelButton *button = [[QTPanelButton alloc] initWithFrame:frame];
    NSImageSymbolConfiguration *configuration = [NSImageSymbolConfiguration configurationWithPointSize:round([self fontSize] * 0.8)
                                                                                                weight:NSFontWeightSemibold];
    NSImage *symbol = [[NSImage imageWithSystemSymbolName:expand ? @"chevron.down" : @"chevron.up"
                                   accessibilityDescription:expand ? @"展开更多候选" : @"收起"]
                       imageWithSymbolConfiguration:configuration];
    // 平时 secondaryLabelColor；没有更多时变灰用 tertiaryLabelColor（#27 G7）。
    button.symbolColor = enabled ? NSColor.secondaryLabelColor : NSColor.tertiaryLabelColor;
    button.coloredSymbol = symbol;
    [button updateSymbolImage];
    button.imagePosition = NSImageOnly;
    // 没有更多时点了没反应，但不藏起来，横条宽度不变（#27 G7）。按钮保持 enabled（disabled 会再调淡），
    // 点击由 toggleGrid: 挡掉，旁白通过 accessibilityEnabled 知道它不可用。
    button.accessibilityEnabled = enabled;
    button.bordered = NO;
    button.focusRingType = NSFocusRingTypeNone;
    button.target = self;
    button.action = @selector(toggleGrid:);
    button.toolTip = expand ? (enabled ? @"展开更多候选（↓）" : @"没有更多候选") : @"收起（↑）";
    [_content addSubview:button];
}

- (QTCandidateItemView *)itemAtIndex:(NSUInteger)index label:(NSAttributedString *)label frame:(NSRect)frame {
    __weak QTCandidatePanel *weakSelf = self;
    QTCandidateItemView *item = [[QTCandidateItemView alloc] initWithFrame:frame];
    item.label = label;
    item.index = index;
    item.numberFont = [self numberFont];
    item.numberSlot = [self numberSlot];
    item.increaseContrast = [self increaseContrast];
    // #42：微信表情预览「😊  微信」读成「微笑，微信表情」，鼠标停住也显示这句。
    NSString *spoken = _candidates[index].length ? [_candidates[index] attribute:QTCandidateSpokenAttribute atIndex:0 effectiveRange:NULL] : nil;
    item.fullText = spoken.length ? spoken : _candidates[index].string;
    item.toolTip = item.fullText;
    item.ruleItem = ^(NSUInteger i, NSString *action) {
        QTCandidatePanel *owner = weakSelf;
        if (owner.ruleHandler) owner.ruleHandler(i, action);
    };
    item.selectItem = ^(NSUInteger i) {
        QTCandidatePanel *owner = weakSelf;
        if (owner && i < owner->_candidates.count && owner.selectionHandler) owner.selectionHandler(i);
    };
    [_content addSubview:item];
    [_items addObject:item];
    return item;
}

- (void)layoutPanel {
    [self updateContrastBorder];
    _window.appearance = [_theme isEqualToString:@"dark"] ? [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua] :
        ([_theme isEqualToString:@"light"] ? [NSAppearance appearanceNamed:NSAppearanceNameAqua] : nil);
    for (NSView *view in [_content.subviews copy]) [view removeFromSuperview];
    [_items removeAllObjects];
    [_rows removeAllObjects];
    NSScreen *screen = [self screenForAnchor];
    NSRect visible = screen ? screen.visibleFrame : NSMakeRect(0, 0, 1024, 768);
    CGFloat screenWidth = MAX(160, NSWidth(visible) - 16);
    CGFloat rowHeight = [self rowHeight];
    // #44：最上面一行一直是拼音，候选、⌄ ⌃、分隔线都往下挪一行；高度固定，换高亮时字不跳。
    CGFloat top = [self pinyinRowHeight];
    CGFloat panelWidth, panelHeight;

    if (!self.gridMode) {
        CGFloat limit = MIN([self compactMaximumWidth], screenWidth) - QTChevronWidth - QTPadding;
        CGFloat x = QTPadding;
        NSMutableArray *row = [NSMutableArray array];
        for (NSUInteger i = 0; i < _candidates.count && i < QTCompactLimit; ++i) {
            NSAttributedString *label = [self styledLabel:_candidates[i]];
            CGFloat width = MIN(QTItemMaximumWidth, [self naturalWidth:label]);
            // Long sentences take more room, so fewer of them are listed.
            if (row.count && x + width > limit) break;
            width = MIN(width, limit - x);
            QTCandidateItemView *item = [self itemAtIndex:i label:label frame:NSMakeRect(x, top, width, rowHeight)];
            item.number = self.hidesNumbers ? 0 : i + 1;
            [row addObject:@(i)];
            x += width;
        }
        [_rows addObject:row];
        panelWidth = x + QTChevronWidth + QTPadding;
        // 拼音比候选行长时横条跟着加宽（不超过横条最宽和屏幕），还放不下就截掉前面。
        // 按 preedit 和这一行所有纠错拼音里最长的算，换高亮时宽度不变。
        CGFloat pinyinWidth = ceil([self styledPinyin:[self pinyinSourceAtIndex:-1]].size.width);
        for (NSNumber *index in row)
            pinyinWidth = MAX(pinyinWidth, ceil([self styledPinyin:[self pinyinSourceAtIndex:index.integerValue]].size.width));
        panelWidth = MAX(panelWidth, MIN(MIN([self compactMaximumWidth], screenWidth), pinyinWidth + 2 * [self pinyinInset]));
        panelHeight = top + rowHeight;
    } else {
        // Every row, the first included, sits on one set of columns; a long
        // candidate spans whole columns. The chevron has its own column.
        CGFloat cell = [self cellWidth];
        NSUInteger columns = MAX(3, MIN(QTGridColumns, (NSUInteger)floor((screenWidth - 2 * QTPadding - QTChevronWidth) / cell)));
        CGFloat limit = QTPadding + columns * cell;
        panelWidth = limit + QTChevronWidth + QTPadding;
        CGFloat x = QTPadding, y = top;
        NSMutableArray *row = [NSMutableArray array];
        for (NSUInteger i = 0; i < _candidates.count; ++i) {
            NSAttributedString *label = [self styledLabel:_candidates[i]];
            NSUInteger span = MAX(1, MIN(columns, (NSUInteger)ceil(([self naturalWidth:label] - 0.5) / cell)));
            CGFloat width = span * cell;
            if (row.count && x + width > limit + 0.5) {
                [_rows addObject:row];
                row = [NSMutableArray array];
                if (_rows.count == QTGridRows) break;
                x = QTPadding; y += rowHeight;
                NSBox *separator = [[NSBox alloc] initWithFrame:NSMakeRect(QTPadding + 2, y, panelWidth - 2 * QTPadding - 4, 1)];
                separator.boxType = NSBoxSeparator;
                [_content addSubview:separator];
            }
            [self itemAtIndex:i label:label frame:NSMakeRect(x, y, width, rowHeight)];
            [row addObject:@(i)];
            x += width;
        }
        if (row.count && _rows.count < QTGridRows) [_rows addObject:row];
        panelHeight = top + _rows.count * rowHeight;
    }
    _visibleCount = 0;
    for (NSArray *row in _rows) _visibleCount += row.count;
    // ⌄ 能不能点要看排版后放下了几个，所以放在算完 visibleCount 之后。
    [self addChevron:!self.gridMode frame:NSMakeRect(panelWidth - QTChevronWidth - QTPadding, top, QTChevronWidth, rowHeight)];
    _pinyinRow = [[QTPinyinRowView alloc] initWithFrame:NSMakeRect([self pinyinInset], 0, MAX(0, panelWidth - 2 * [self pinyinInset]), top)];
    [_content addSubview:_pinyinRow];
    _firstRowCount = [_rows.firstObject count];
    if (_highlightedIndex >= (NSInteger)_visibleCount) _highlightedIndex = _visibleCount ? _visibleCount - 1 : 0;
    [self refreshHighlight];

    [_window setContentSize:NSMakeSize(panelWidth, panelHeight)];
    _background.frame = NSMakeRect(0, 0, panelWidth, panelHeight);
    CGFloat left = MIN(MAX(self.centersOnAnchor ? NSMidX(_anchor) - panelWidth / 2 : NSMinX(_anchor), NSMinX(visible) + 8), NSMaxX(visible) - panelWidth - 8); // #27 G8
    CGFloat bottom = NSMinY(_anchor) - panelHeight - 6;
    if (bottom < NSMinY(visible) + 8) bottom = NSMaxY(_anchor) + 6;
    bottom = MIN(MAX(bottom, NSMinY(visible) + 8), NSMaxY(visible) - panelHeight - 8);
    [_window setFrameOrigin:NSMakePoint(left, bottom)];
}

- (NSUInteger)rowOfIndex:(NSInteger)index {
    for (NSUInteger r = 0; r < _rows.count; ++r)
        if ([_rows[r] containsObject:@(index)]) return r;
    return 0;
}

- (void)refreshHighlight {
    // #44：拼音行跟着高亮换（方向键、= -），不用再问引擎。
    NSAttributedString *pinyin = [self pinyinSourceAtIndex:_highlightedIndex];
    _pinyinRow.corrected = [self pinyinIsCorrected:pinyin];
    _pinyinRow.text = [self styledPinyin:pinyin];
    NSArray *numbered = self.gridMode ? [self numberedIndices] : nil;
    for (QTCandidateItemView *item in _items) {
        item.highlighted = !self.hidesHighlight && (NSInteger)item.index == _highlightedIndex;
        if (self.gridMode) {
            NSUInteger position = [numbered indexOfObject:@(item.index)];
            item.number = !self.hidesNumbers && position != NSNotFound && position < 9 ? position + 1 : 0;
        }
    }
}

- (NSArray<NSNumber *> *)numberedIndices {
    if (!_rows.count) return @[];
    return _rows[[self rowOfIndex:_highlightedIndex]];
}

- (void)showCandidates:(NSArray<NSAttributedString *> *)candidates
      highlightedIndex:(NSInteger)highlighted preedit:(NSString *)preedit
            anchorRect:(NSRect)anchor page:(NSInteger)page hasNextPage:(BOOL)hasNext {
    if (!candidates.count) { [self hide]; return; }
    BOOL sameInput = _shown && [_preedit isEqualToString:preedit ?: @""];
    _preedit = [preedit ?: @"" copy];
    _candidates = [candidates copy];
    _anchor = anchor;
    _page = MAX(0, page);
    _hasNextPage = hasNext;
    _highlightedIndex = highlighted >= 0 && highlighted < (NSInteger)candidates.count ? highlighted : 0;
    [self layoutPanel];
    [_window orderFrontRegardless];
    _shown = YES;
    // 拼音没变而高亮换了（展开、滚动、翻页）才朗读；打字时不插话（#27 G9）。
    QTCandidateItemView *current = [self highlightedItem];
    if (sameInput && current && ![current.accessibilityLabel isEqualToString:_announcedText]) [self announceHighlight];
    else _announcedText = current.accessibilityLabel;
}

- (nullable QTCandidateItemView *)highlightedItem {
    for (QTCandidateItemView *item in _items)
        if ((NSInteger)item.index == _highlightedIndex) return item;
    return nil;
}

// 键盘移动高亮时让旁白读出新词（#27 G9）。候选框不抢焦点，所以除了「选中变化」再请求朗读。
- (void)announceHighlight {
    QTCandidateItemView *item = [self highlightedItem];
    if (!item) return;
    _announcedText = item.accessibilityLabel;
    NSAccessibilityPostNotification(_content, NSAccessibilitySelectedChildrenChangedNotification);
    [self postAnnouncement:_announcedText];
}
- (void)postAnnouncement:(NSString *)text {
    NSAccessibilityPostNotificationWithUserInfo(_window, NSAccessibilityAnnouncementRequestedNotification,
        @{NSAccessibilityAnnouncementKey: text, NSAccessibilityPriorityKey: @(NSAccessibilityPriorityHigh)});
}

- (void)setHighlightedIndex:(NSInteger)index {
    if (index < 0 || index >= (NSInteger)_visibleCount) return;
    BOOL changed = index != _highlightedIndex;
    _highlightedIndex = index;
    [self refreshHighlight];
    if (changed) [self announceHighlight];
}

- (QTPanelMove)moveHighlight:(QTPanelDirection)direction {
    if (!_visibleCount) return QTPanelMoveDone;
    NSInteger index = _highlightedIndex;
    switch (direction) {
        case QTPanelDirectionLeft:
            if (index == 0) return QTPanelMoveBeforeStart;
            [self setHighlightedIndex:index - 1];
            return QTPanelMoveDone;
        case QTPanelDirectionRight:
            if (index + 1 >= (NSInteger)_visibleCount) return QTPanelMovePastEnd;
            [self setHighlightedIndex:index + 1];
            return QTPanelMoveDone;
        case QTPanelDirectionUp:
        case QTPanelDirectionDown: {
            NSUInteger row = [self rowOfIndex:index];
            BOOL up = direction == QTPanelDirectionUp;
            if (up && row == 0) return QTPanelMoveBeforeStart;
            if (!up && row + 1 >= _rows.count) return QTPanelMovePastEnd;
            // Keep the column: choose the item nearest the current left edge.
            CGFloat column = NSMinX(_items[index].frame);
            NSInteger best = index;
            CGFloat distance = CGFLOAT_MAX;
            for (NSNumber *candidate in _rows[up ? row - 1 : row + 1]) {
                NSRect frame = _items[candidate.integerValue].frame;
                CGFloat d = column >= NSMinX(frame) && column < NSMaxX(frame) ? 0 : fabs(NSMinX(frame) - column);
                if (d < distance) { distance = d; best = candidate.integerValue; }
            }
            [self setHighlightedIndex:best];
            return QTPanelMoveDone;
        }
    }
    return QTPanelMoveDone;
}

- (void)toggleGrid:(id)sender {
    if (!self.gridMode && ![self canExpand]) return;
    if (self.gridHandler) self.gridHandler(!self.gridMode);
}

- (void)hide {
    [_window orderOut:nil];
    _candidates = @[];
    _visibleCount = 0;
    _firstRowCount = 0;
    _highlightedIndex = 0;
    _announcedText = nil;
    _shown = NO;
    _pinyinRow = nil;
    [_items removeAllObjects];
    [_rows removeAllObjects];
    for (NSView *view in [_content.subviews copy]) [view removeFromSuperview];
}
- (void)dealloc {
    [NSWorkspace.sharedWorkspace.notificationCenter removeObserver:self];
    [_window close];
}
@end
