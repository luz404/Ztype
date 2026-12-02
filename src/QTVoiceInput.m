#import "QTVoiceInput.h"
#import "QTPinyinReading.h"
#import "QTVoicePhrases.h"
#import "QTPreferences.h"
#import <Carbon/Carbon.h>
#import <objc/message.h>

NSString *const QTVoiceHotkeyFn = @"fn";
NSString *const QTVoiceHotkeyRightOption = @"rightOption";
NSString *const QTVoiceHotkeyRightCommand = @"rightCommand";
NSString *const QTVoiceHotkeyRightControl = @"rightControl";
NSString *const QTVoiceHotkeyOff = @"off";

NSArray<NSString *> *QTVoiceHotkeys(void) {
    return @[QTVoiceHotkeyFn, QTVoiceHotkeyRightOption, QTVoiceHotkeyRightCommand, QTVoiceHotkeyRightControl, QTVoiceHotkeyOff];
}

static const NSEventModifierFlags QTVoiceModifierMask = NSEventModifierFlagShift | NSEventModifierFlagControl |
    NSEventModifierFlagOption | NSEventModifierFlagCommand | NSEventModifierFlagFunction;

static BOOL QTVoiceHotkeyKey(NSString *hotkey, unsigned short *keyCode, NSEventModifierFlags *flag) {
    if ([hotkey isEqualToString:QTVoiceHotkeyFn]) { *keyCode = kVK_Function; *flag = NSEventModifierFlagFunction; return YES; }
    if ([hotkey isEqualToString:QTVoiceHotkeyRightOption]) { *keyCode = kVK_RightOption; *flag = NSEventModifierFlagOption; return YES; }
    if ([hotkey isEqualToString:QTVoiceHotkeyRightCommand]) { *keyCode = kVK_RightCommand; *flag = NSEventModifierFlagCommand; return YES; }
    if ([hotkey isEqualToString:QTVoiceHotkeyRightControl]) { *keyCode = kVK_RightControl; *flag = NSEventModifierFlagControl; return YES; }
    return NO;
}

#pragma mark - 按键状态机

@implementation QTVoiceKeyTracker {
    BOOL _held;
}
- (instancetype)init { if ((self = [super init])) _hotkey = QTVoiceHotkeyFn; return self; }
- (BOOL)held { return _held; }
- (void)reset { _held = NO; }
- (QTVoiceKeyAction)flagsChangedWithKeyCode:(unsigned short)keyCode flags:(NSEventModifierFlags)flags {
    unsigned short hotkeyCode; NSEventModifierFlags own;
    if (!QTVoiceHotkeyKey(_hotkey, &hotkeyCode, &own)) { BOOL was = _held; _held = NO; return was ? QTVoiceKeyActionCancel : QTVoiceKeyActionNone; }
    NSEventModifierFlags modifiers = flags & QTVoiceModifierMask, others = modifiers & ~own;
    if (!_held) {
        if (keyCode == hotkeyCode && (modifiers & own) && !others) { _held = YES; return QTVoiceKeyActionPress; }
        return QTVoiceKeyActionNone;
    }
    if (keyCode == hotkeyCode && !(modifiers & own)) {
        _held = NO;
        return others ? QTVoiceKeyActionCancel : QTVoiceKeyActionRelease;
    }
    // 按住期间又动了别的修饰键（或另一侧同名键）：当组合键放弃。
    _held = NO;
    return QTVoiceKeyActionCancel;
}
- (QTVoiceKeyAction)keyDown {
    if (!_held) return QTVoiceKeyActionNone;
    _held = NO;
    return QTVoiceKeyActionCancel;
}
@end

#pragma mark - 词库纠错

static BOOL QTIsHan(unichar c) { return (c >= 0x4E00 && c <= 0x9FFF) || (c >= 0x3400 && c <= 0x4DBF); }

static BOOL QTAllHan(NSString *text) {
    if (!text.length) return NO;
    for (NSUInteger i = 0; i < text.length; ++i) if (!QTIsHan([text characterAtIndex:i])) return NO;
    return YES;
}

static NSCharacterSet *QTAmbiguousCharacters(void) {
    static NSCharacterSet *set;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ set = [NSCharacterSet characterSetWithCharactersInString:@"他她它祂的地得"]; });
    return set;
}

// 带数字声调的读音当匹配键（#56 多音字按词注：银行 yin2 hang2）；注不出音返回 nil。
static NSString *QTPinyinKey(NSString *text) {
    return [QTPinyinReadingTonedSyllables(text) componentsJoinedByString:@" "];
}

NSString *QTVoiceCorrectText(NSString *text, NSArray<NSString *> *lexicon) {
    if (!text.length || !lexicon.count) return text ?: @"";
    static const NSUInteger maxLength = 8;
    // 拼音（带声调）→ 词；排在前面的优先。只收 2–8 个汉字的词。
    NSMutableDictionary<NSString *, NSString *> *byKey = [NSMutableDictionary dictionary];
    NSUInteger longest = 0;
    for (NSString *word in lexicon) {
        if (word.length < 2 || word.length > maxLength || !QTAllHan(word)) continue;
        // 他/她/它、的/地/得 这类同音字要看上下文，词库里带它们的短语不拿来替换。
        if ([word rangeOfCharacterFromSet:QTAmbiguousCharacters()].location != NSNotFound) continue;
        NSString *key = QTPinyinKey(word);
        if (!key) continue;
        if (!byKey[key]) { byKey[key] = word; longest = MAX(longest, word.length); }
    }
    if (!byKey.count) return text;
    // 系统分词：只替换「正好落在词边界上、而且本身不是一个完整词」的片段，
    // 避免「格式是」里的「式是」被换成「试试」、「公园」被换成「公元」。
    NSMutableIndexSet *boundaries = [NSMutableIndexSet indexSet];
    NSMutableSet<NSValue *> *tokens = [NSMutableSet set];
    CFStringTokenizerRef tokenizer = CFStringTokenizerCreate(NULL, (__bridge CFStringRef)text, CFRangeMake(0, (CFIndex)text.length),
        kCFStringTokenizerUnitWordBoundary, (__bridge CFLocaleRef)[NSLocale localeWithLocaleIdentifier:@"zh_CN"]);
    [boundaries addIndex:0]; [boundaries addIndex:text.length];
    while (tokenizer && CFStringTokenizerAdvanceToNextToken(tokenizer) != kCFStringTokenizerTokenNone) {
        CFRange range = CFStringTokenizerGetCurrentTokenRange(tokenizer);
        [boundaries addIndex:(NSUInteger)range.location]; [boundaries addIndex:(NSUInteger)(range.location + range.length)];
        [tokens addObject:[NSValue valueWithRange:NSMakeRange((NSUInteger)range.location, (NSUInteger)range.length)]];
    }
    if (tokenizer) CFRelease(tokenizer);
    NSMutableString *result = [NSMutableString stringWithCapacity:text.length];
    NSUInteger i = 0;
    while (i < text.length) {
        BOOL replaced = NO;
        if (QTIsHan([text characterAtIndex:i]) && [boundaries containsIndex:i]) {
            for (NSUInteger length = MIN(longest, text.length - i); length >= 2; --length) {
                if (![boundaries containsIndex:i + length] || [tokens containsObject:[NSValue valueWithRange:NSMakeRange(i, length)]]) continue;
                NSString *piece = [text substringWithRange:NSMakeRange(i, length)];
                if (!QTAllHan(piece)) continue;
                NSString *word = byKey[QTPinyinKey(piece)];
                if (!word) continue;
                [result appendString:word];
                i += length; replaced = YES;
                break;
            }
        }
        if (!replaced) { [result appendFormat:@"%C", [text characterAtIndex:i]]; ++i; }
    }
    return result;
}

// 大模型的整理结果只在「小改」时采用：长度变化不超过三成、逐字差异不超过三成，且不是空的。
// 防止它改写句子、回答问题或加解释。
BOOL QTVoiceAcceptRefinement(NSString *original, NSString *refined) {
    if (!refined.length || !original.length) return NO;
    if ([refined isEqualToString:original]) return YES;
    NSUInteger a = original.length, b = refined.length;
    if (b > a * 1.3 + 2 || b * 1.3 + 2 < a) return NO;
    NSMutableArray<NSNumber *> *row = [NSMutableArray arrayWithCapacity:b + 1];
    for (NSUInteger j = 0; j <= b; ++j) [row addObject:@(j)];
    for (NSUInteger i = 1; i <= a; ++i) {
        NSUInteger previous = row[0].unsignedIntegerValue; row[0] = @(i);
        for (NSUInteger j = 1; j <= b; ++j) {
            NSUInteger current = row[j].unsignedIntegerValue;
            NSUInteger cost = [original characterAtIndex:i - 1] == [refined characterAtIndex:j - 1] ? 0 : 1;
            row[j] = @(MIN(MIN(current + 1, row[j - 1].unsignedIntegerValue + 1), previous + cost));
            previous = current;
        }
    }
    return row[b].unsignedIntegerValue * 10 <= a * 3;
}

NSArray<NSString *> *QTVoiceLexicon(NSString *choicesPath, NSArray<NSDictionary *> *customPhrases, NSUInteger limit) {
    NSMutableOrderedSet<NSString *> *words = [NSMutableOrderedSet orderedSet];
    for (NSDictionary *phrase in customPhrases) {
        NSString *text = [phrase[@"text"] isKindOfClass:NSString.class] ? phrase[@"text"] : nil;
        if (text.length >= 2 && text.length <= 16) [words addObject:text];
    }
    NSData *data = choicesPath.length ? [NSData dataWithContentsOfFile:choicesPath] : nil;
    NSDictionary *root = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
    NSDictionary *entries = [root isKindOfClass:NSDictionary.class] && [root[@"entries"] isKindOfClass:NSDictionary.class] ? root[@"entries"] : nil;
    NSMutableArray<NSDictionary *> *learned = [NSMutableArray array];
    for (id entry in entries.allValues) {
        if (![entry isKindOfClass:NSDictionary.class]) continue;
        NSString *text = [entry[@"text"] isKindOfClass:NSString.class] ? entry[@"text"] : nil;
        if (text.length < 2 || text.length > 8 || !QTAllHan(text)) continue;
        double count = [entry[@"count"] isKindOfClass:NSNumber.class] ? [entry[@"count"] doubleValue] : 1;
        double time = [entry[@"time"] isKindOfClass:NSNumber.class] ? [entry[@"time"] doubleValue] : 0;
        [learned addObject:@{@"text": text, @"count": @(count), @"time": @(time)}];
    }
    [learned sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        NSComparisonResult c = [b[@"count"] compare:a[@"count"]];
        return c != NSOrderedSame ? c : [b[@"time"] compare:a[@"time"]];
    }];
    for (NSDictionary *entry in learned) [words addObject:entry[@"text"]];
    NSArray *all = words.array;
    return all.count > limit ? [all subarrayWithRange:NSMakeRange(0, limit)] : all;
}

#pragma mark - 口头禅整理

static NSString *const QTVoicePunct = @"，。！？、；：,.!?;:…";

static NSString *QTReplaceAll(NSString *text, NSString *pattern, NSString *template) {
    NSRegularExpression *expression = [NSRegularExpression regularExpressionWithPattern:pattern options:0 error:NULL];
    return [expression stringByReplacingMatchesInString:text options:0 range:NSMakeRange(0, text.length) withTemplate:template];
}

NSString *QTVoiceCleanFillers(NSString *text) {
    if (!text.length) return text ?: @"";
    NSString *p = [NSString stringWithFormat:@"[%@\\s]", [NSRegularExpression escapedPatternForString:QTVoicePunct]];
    NSString *result = text;
    // 1. 嗯、呃、唔几乎只是停顿，哪里出现都去掉。
    result = QTReplaceAll(result, @"[嗯呃唔]+", @"");
    // 2. 句子或分句开头、单独成句的 啊/啦/额/哈/哈啦/那个（后面是标点或结尾）：是停顿，去掉。
    //    「哈哈」是笑，不动；「额度」「那个人」后面接着字，不动。
    NSString *standalone = [NSString stringWithFormat:@"(^|%@)\\s*(?:哈啦|啊+|啦+|额+|哈(?!哈)|那个)\\s*(?=%@|$)", p, p];
    result = QTReplaceAll(result, standalone, @"$1");
    // 3. 分句开头、后面直接接内容的 啊/哈啦/哈：去掉（「啊我想说」→「我想说」）。
    //    呀、哎、哇、哦 表示惊讶等，有意思，保留（「呀，下雨了」）。
    //    句末和句中的 啊 吧 呢 吗 呀 啦 嘛 哦 是正常语气词，保留（「好啊」「走吧」「对啦」）。
    NSString *leading = [NSString stringWithFormat:@"(^|%@)\\s*(?:哈啦|啊|哈(?!哈))(?=[\\x{4e00}-\\x{9fff}A-Za-z0-9])", p];
    result = QTReplaceAll(result, leading, @"$1");
    // 4. 收拾标点：开头的逗号、连着的标点、句号前的逗号。
    result = QTReplaceAll(result, @"^[\\s，、,；;：:]+", @"");
    result = QTReplaceAll(result, @"[，、,]+\\s*([，、,。！？!?；;])", @"$1");
    result = QTReplaceAll(result, @"([。！？!?])[，、,]+", @"$1");
    result = QTReplaceAll(result, @"\\s{2,}", @" ");
    result = [result stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    // 整句都是口头禅（比如只回了一个「嗯」）：照原样，可能就是想打这个字。
    NSString *bare = QTReplaceAll(result, p, @"");
    return bare.length ? result : text;
}

#pragma mark - 光标旁的提示条（声波 + 逐字出现的文字）

// 圆形玻璃球（仿 macOS 27 的 Siri）：球里几团彩光缓缓转动、互相融合，说话时球微微变大、彩光更亮、外圈发光；
// 上半部一道高光、边缘一圈细亮边，做出玻璃质感。
@interface QTVoiceWaveView : NSView
@property(nonatomic) CGFloat level;      // 目标音量 0…1
@property(nonatomic) BOOL thinking;      // 松开后等结果：转得慢、轻轻呼吸
- (void)start;
- (void)stop;
@end

@implementation QTVoiceWaveView {
    NSTimer *_timer;
    CGFloat _shown, _phase, _breath;
}
- (void)start {
    if (_timer) return;
    __weak QTVoiceWaveView *weakSelf = self;
    _timer = [NSTimer timerWithTimeInterval:1.0 / 60 repeats:YES block:^(NSTimer *timer) { [weakSelf tick]; }];
    [NSRunLoop.mainRunLoop addTimer:_timer forMode:NSRunLoopCommonModes];
}
- (void)stop { [_timer invalidate]; _timer = nil; _shown = 0; _level = 0; }
- (void)dealloc { [_timer invalidate]; }
- (void)tick {
    _breath += 1.0 / 60;
    CGFloat target = _thinking ? 0.25 + 0.15 * sin(_breath * 4) : MAX(_level, 0.05);
    _shown += (target - _shown) * (target > _shown ? 0.3 : 0.1);
    _phase += _thinking ? 0.025 : 0.02 + _shown * 0.06;
    self.needsDisplay = YES;
}

static void QTDrawBlob(CGContextRef context, CGPoint center, CGFloat radius, NSColor *color) {
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGFloat r, g, b, a;
    [[color colorUsingColorSpace:NSColorSpace.sRGBColorSpace] getRed:&r green:&g blue:&b alpha:&a];
    CGFloat components[] = {r, g, b, a, r, g, b, 0};
    CGFloat locations[] = {0, 1};
    CGGradientRef gradient = CGGradientCreateWithColorComponents(space, components, locations, 2);
    CGContextDrawRadialGradient(context, gradient, center, 0, center, radius, 0);
    CGGradientRelease(gradient); CGColorSpaceRelease(space);
}

- (void)drawRect:(NSRect)dirtyRect {
    CGContextRef context = NSGraphicsContext.currentContext.CGContext;
    NSRect bounds = self.bounds;
    CGPoint center = CGPointMake(NSMidX(bounds), NSMidY(bounds));
    CGFloat maxRadius = MIN(bounds.size.width, bounds.size.height) / 2 - 6;   // 留出发光的位置
    CGFloat radius = maxRadius * (0.80 + 0.20 * _shown);

    // 1. 外圈柔光，说话越大声越亮。
    CGContextSaveGState(context);
    NSColor *glowColor = [NSColor colorWithSRGBRed:0.55 green:0.45 blue:1.0 alpha:0.35 + 0.5 * _shown];
    CGContextSetShadowWithColor(context, CGSizeZero, 4 + 8 * _shown, glowColor.CGColor);
    CGContextAddEllipseInRect(context, CGRectMake(center.x - radius, center.y - radius, radius * 2, radius * 2));
    CGContextSetFillColorWithColor(context, [NSColor colorWithSRGBRed:0.12 green:0.10 blue:0.30 alpha:0.9].CGColor);
    CGContextFillPath(context);
    CGContextRestoreGState(context);

    // 2. 球里的彩光：四团颜色绕中心转，半径和位置随音量变化。
    CGContextSaveGState(context);
    CGContextAddEllipseInRect(context, CGRectMake(center.x - radius, center.y - radius, radius * 2, radius * 2));
    CGContextClip(context);
    NSArray<NSColor *> *colors = @[[NSColor colorWithSRGBRed:0.10 green:0.60 blue:1.0 alpha:0.9],
                                   [NSColor colorWithSRGBRed:0.62 green:0.25 blue:1.0 alpha:0.85],
                                   [NSColor colorWithSRGBRed:1.0 green:0.28 blue:0.55 alpha:0.85],
                                   [NSColor colorWithSRGBRed:1.0 green:0.62 blue:0.20 alpha:0.7]];
    const CGFloat speeds[] = {1.0, -0.8, 1.3, -1.1}, offsets[] = {0, 1.7, 3.3, 4.6};
    CGContextSetBlendMode(context, kCGBlendModeNormal);   // 不用「滤色」：大声时会混成一片发白
    for (NSUInteger i = 0; i < colors.count; ++i) {
        CGFloat angle = _phase * speeds[i] * 2 + offsets[i];
        CGFloat orbit = radius * (0.38 + 0.18 * _shown + 0.08 * sin(_phase * 3 + i));
        CGPoint blob = CGPointMake(center.x + cos(angle) * orbit, center.y + sin(angle) * orbit);
        QTDrawBlob(context, blob, radius * (0.72 + 0.12 * _shown), colors[i]);
    }
    CGContextSetBlendMode(context, kCGBlendModeNormal);

    // 3. 玻璃高光：上半部一道由白到透明的弧光。
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGFloat highlight[] = {1, 1, 1, 0.45, 1, 1, 1, 0};
    CGFloat locations[] = {0, 1};
    CGGradientRef gloss = CGGradientCreateWithColorComponents(space, highlight, locations, 2);
    CGRect glossRect = CGRectMake(center.x - radius * 0.62, center.y + radius * 0.05, radius * 1.24, radius * 0.85);
    CGContextAddEllipseInRect(context, glossRect);
    CGContextClip(context);
    CGContextDrawLinearGradient(context, gloss, CGPointMake(center.x, CGRectGetMaxY(glossRect)), CGPointMake(center.x, CGRectGetMinY(glossRect)), 0);
    CGGradientRelease(gloss); CGColorSpaceRelease(space);
    CGContextRestoreGState(context);

    // 4. 玻璃边：一圈细亮边。
    NSBezierPath *rim = [NSBezierPath bezierPathWithOvalInRect:NSMakeRect(center.x - radius + 0.5, center.y - radius + 0.5, radius * 2 - 1, radius * 2 - 1)];
    rim.lineWidth = 1;
    [[NSColor colorWithWhite:1 alpha:0.45] setStroke];
    [rim stroke];
}
@end

@interface QTVoiceIndicator : NSPanel
- (void)showListeningNear:(NSRect)anchor;
- (void)updateDone:(NSString *)done pending:(NSString *)pending;
- (void)setLevel:(CGFloat)level;
- (void)showThinking;
- (void)showMessage:(NSString *)message;
- (void)hide;
@end

// 光标旁：上面是发光的玻璃球，下面贴着一个圆角卡片放文字。
// 卡片有底色（跟随系统浅色/深色），任何背景上都看得清；最宽 360，最多 3 行，说得长时只显示最新的部分。
static const CGFloat QTVoiceWaveWidth = 48, QTVoiceWaveHeight = 48, QTVoiceCardMaxWidth = 360;
static const CGFloat QTVoiceCardPadding = 10, QTVoiceGap = 4;
static const NSInteger QTVoiceMaxLines = 3;

@implementation QTVoiceIndicator {
    QTVoiceWaveView *_wave;
    NSVisualEffectView *_card;
    NSTextField *_label;
    NSRect _anchor;
    BOOL _waveShown;
}
- (instancetype)init {
    self = [super initWithContentRect:NSMakeRect(0, 0, 200, 80)
                            styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                              backing:NSBackingStoreBuffered defer:YES];
    if (!self) return nil;
    self.level = NSPopUpMenuWindowLevel;
    self.opaque = NO; self.backgroundColor = NSColor.clearColor; self.hasShadow = NO;
    self.ignoresMouseEvents = YES; self.hidesOnDeactivate = NO;
    self.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary;
    NSView *root = [[NSView alloc] initWithFrame:self.contentView.bounds];
    self.contentView = root;
    _wave = [[QTVoiceWaveView alloc] initWithFrame:NSMakeRect(0, 0, QTVoiceWaveWidth, QTVoiceWaveHeight)];
    [root addSubview:_wave];
    _card = [[NSVisualEffectView alloc] initWithFrame:NSZeroRect];
    _card.material = NSVisualEffectMaterialPopover; _card.state = NSVisualEffectStateActive;
    _card.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    _card.wantsLayer = YES; _card.layer.cornerRadius = 10; _card.layer.masksToBounds = YES;
    _card.layer.borderWidth = 0.5; _card.layer.borderColor = [NSColor.separatorColor CGColor];
    [root addSubview:_card];
    _label = [NSTextField wrappingLabelWithString:@""];
    _label.font = [NSFont systemFontOfSize:14];
    _label.maximumNumberOfLines = QTVoiceMaxLines;
    _label.lineBreakMode = NSLineBreakByWordWrapping;
    [_card addSubview:_label];
    return self;
}

// 文字太长时从前面截掉，保证最新说的话总在卡片里。
- (NSAttributedString *)tailFitting:(NSAttributedString *)text width:(CGFloat)width {
    NSRect bounds = [text boundingRectWithSize:NSMakeSize(width, CGFLOAT_MAX) options:NSStringDrawingUsesLineFragmentOrigin];
    CGFloat lineHeight = ceil([_label.font ascender] - [_label.font descender] + [_label.font leading]) + 1;
    CGFloat limit = lineHeight * QTVoiceMaxLines + 2;
    if (NSHeight(bounds) <= limit) return text;
    NSUInteger low = 0, high = text.length;
    while (low < high) {   // 找最少要从前面去掉多少字
        NSUInteger mid = (low + high) / 2;
        NSMutableAttributedString *candidate = [[text attributedSubstringFromRange:NSMakeRange(mid, text.length - mid)] mutableCopy];
        [candidate replaceCharactersInRange:NSMakeRange(0, 0) withString:@"…"];
        NSRect r = [candidate boundingRectWithSize:NSMakeSize(width, CGFLOAT_MAX) options:NSStringDrawingUsesLineFragmentOrigin];
        if (NSHeight(r) <= limit) high = mid; else low = mid + 1;
    }
    NSMutableAttributedString *result = [[text attributedSubstringFromRange:NSMakeRange(low, text.length - low)] mutableCopy];
    [result replaceCharactersInRange:NSMakeRange(0, 0) withString:@"…"];
    return result;
}

- (void)layoutWithText:(NSAttributedString *)text wave:(BOOL)wave {
    _waveShown = wave;
    _wave.hidden = !wave;
    BOOL hasText = text.length > 0;
    _card.hidden = !hasText;
    NSScreen *screen = NSScreen.mainScreen;
    for (NSScreen *candidate in NSScreen.screens) if (NSPointInRect(_anchor.origin, candidate.frame)) { screen = candidate; break; }
    NSRect visible = screen.visibleFrame;
    CGFloat maxText = MIN(QTVoiceCardMaxWidth, visible.size.width - 40) - QTVoiceCardPadding * 2;
    NSAttributedString *shown = hasText ? [self tailFitting:text width:maxText] : text;
    _label.attributedStringValue = shown;
    NSRect textBounds = hasText ? [shown boundingRectWithSize:NSMakeSize(maxText, CGFLOAT_MAX) options:NSStringDrawingUsesLineFragmentOrigin] : NSZeroRect;
    CGFloat textWidth = hasText ? MIN(ceil(NSWidth(textBounds)) + 4, maxText) : 0;
    CGFloat textHeight = hasText ? ceil(NSHeight(textBounds)) : 0;
    NSSize card = hasText ? NSMakeSize(textWidth + QTVoiceCardPadding * 2, textHeight + 12) : NSZeroSize;
    CGFloat waveHeight = wave ? QTVoiceWaveHeight : 0;
    CGFloat width = MAX(wave ? QTVoiceWaveWidth : 0, card.width);
    CGFloat height = waveHeight + (hasText && wave ? QTVoiceGap : 0) + card.height;
    // 卡片在下、声波在上（窗口坐标原点在左下）。
    _card.frame = NSMakeRect(0, 0, card.width, card.height);
    _label.frame = NSMakeRect(QTVoiceCardPadding, 6, textWidth, textHeight);
    _wave.frame = NSMakeRect(0, height - waveHeight, QTVoiceWaveWidth, waveHeight);
    // 默认放在光标下方；下面放不下就放上方。
    NSRect frame = NSMakeRect(NSMinX(_anchor), NSMinY(_anchor) - 6 - height, width, height);
    if (NSIsEmptyRect(_anchor) && NSEqualPoints(_anchor.origin, NSZeroPoint))
        frame.origin = NSMakePoint(NSMidX(visible) - width / 2, NSMinY(visible) + 80);
    if (NSMinY(frame) < NSMinY(visible)) frame.origin.y = NSMaxY(_anchor) + 6;
    frame.origin.x = MAX(NSMinX(visible) + 4, MIN(frame.origin.x, NSMaxX(visible) - width - 4));
    [self setFrame:frame display:YES];
}

- (NSAttributedString *)textDone:(NSString *)done pending:(NSString *)pending {
    NSMutableAttributedString *value = [NSMutableAttributedString new];
    NSFont *font = [NSFont systemFontOfSize:14];
    if (done.length) [value appendAttributedString:[[NSAttributedString alloc] initWithString:done
        attributes:@{NSFontAttributeName: font, NSForegroundColorAttributeName: NSColor.labelColor}]];
    if (pending.length) [value appendAttributedString:[[NSAttributedString alloc] initWithString:pending
        attributes:@{NSFontAttributeName: font, NSForegroundColorAttributeName: NSColor.secondaryLabelColor}]];
    return value;
}
- (void)showListeningNear:(NSRect)anchor {
    _anchor = anchor;
    _wave.thinking = NO; _wave.level = 0; [_wave start];
    [self layoutWithText:[NSAttributedString new] wave:YES];
    [self orderFrontRegardless];
}
- (void)updateDone:(NSString *)done pending:(NSString *)pending {
    if (!self.visible) return;
    [self layoutWithText:[self textDone:done pending:pending] wave:YES];
}
- (void)setLevel:(CGFloat)level { _wave.level = level; }
- (void)showThinking { _wave.thinking = YES; }
- (void)showMessage:(NSString *)message {
    [_wave stop];
    [self layoutWithText:[self textDone:message pending:@""] wave:NO];
    [self orderFrontRegardless];
}
- (void)hide { [_wave stop]; [self orderOut:nil]; }
@end

#pragma mark - 语音输入

@implementation QTVoiceInput {
    QTVoiceKeyTracker *_tracker;
    QTVoiceIndicator *_indicator;
    NSTimer *_holdTimer;
    __weak id<QTVoiceInputHost> _host;
    NSArray<NSString *> *_lexicon;
    NSUInteger _generation;
    BOOL _recording, _finishing;
}

+ (QTVoiceInput *)sharedInput {
    static QTVoiceInput *input;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ input = [QTVoiceInput new]; });
    return input;
}

+ (BOOL)available {
    Class type = NSClassFromString(@"QTVoiceRecognizer");
    return type && [[type valueForKey:@"isSupported"] boolValue];
}

- (instancetype)init {
    if ((self = [super init])) { _tracker = [QTVoiceKeyTracker new]; _holdDelay = 0.2; _refineEnabled = YES; }
    return self;
}

- (id<QTVoiceRecognizing>)recognizer {
    if (!_recognizer && QTVoiceInput.available) _recognizer = [NSClassFromString(@"QTVoiceRecognizer") new];
    return _recognizer;
}

- (BOOL)canRecord { return _recognizer != nil || QTVoiceInput.available; }
- (BOOL)recording { return _recording; }
- (BOOL)busy { return _recording || _finishing; }

- (void)prepare {
    // 古诗文 / 成语近音纠错的数据（约 3 MB）在后台加载，加载完之前不纠。
    [QTVoicePhraseMatcher loadSharedInBackground];
    id recognizer = self.recognizer;
    if ([recognizer respondsToSelector:@selector(prepareWithCompletion:)])
        [recognizer performSelector:@selector(prepareWithCompletion:) withObject:nil];
}

- (BOOL)handleFlagsChanged:(NSEvent *)event hotkey:(NSString *)hotkey host:(id<QTVoiceInputHost>)host {
    if (![_tracker.hotkey isEqualToString:hotkey]) { [self cancelPending]; [_tracker reset]; _tracker.hotkey = hotkey; }
    switch ([_tracker flagsChangedWithKeyCode:event.keyCode flags:event.modifierFlags]) {
        case QTVoiceKeyActionPress: [self pressedWithHost:host]; return NO;
        case QTVoiceKeyActionRelease: return [self released];
        case QTVoiceKeyActionCancel: [self cancelPending]; return NO;
        case QTVoiceKeyActionNone: return NO;
    }
}

- (void)handleKeyDown {
    if ([_tracker keyDown] == QTVoiceKeyActionCancel) [self cancelPending];
}

- (void)hostDidDeactivate:(id<QTVoiceInputHost>)host {
    if (_host && _host != host) return;
    [_tracker reset];
    [self cancelPending];
}

- (void)pressedWithHost:(id<QTVoiceInputHost>)host {
    if (_finishing || !self.recognizer) return;
    [self cancelPending];
    _host = host;
    __weak QTVoiceInput *weakSelf = self;
    _holdTimer = [NSTimer scheduledTimerWithTimeInterval:_holdDelay repeats:NO block:^(NSTimer *timer) { [weakSelf beginRecording]; }];
}

- (void)beginRecording {
    _holdTimer = nil;
    id<QTVoiceInputHost> host = _host;
    id<QTVoiceRecognizing> recognizer = self.recognizer;
    if (!host || !recognizer || !_tracker.held) return;
    [host voiceInputWillStart];
    _lexicon = [host voiceInputLexicon] ?: @[];
    NSUInteger generation = ++_generation;
    if (!_indicator) _indicator = [QTVoiceIndicator new];
    [_indicator showListeningNear:[host voiceInputAnchorRect]];
    __weak QTVoiceInput *weakSelf = self;
    // 边说边出字：确定的部分（已整理口头禅、按词库纠正）用正常颜色，还会变的部分用浅色。
    recognizer.onPartial = ^(NSString *done, NSString *pending) {
        QTVoiceInput *strongSelf = weakSelf;
        if (!strongSelf || strongSelf->_generation != generation) return;
        NSString *shown = done.length ? QTVoiceCorrectText(QTVoiceCleanFillers(done), strongSelf->_lexicon) : @"";
        [strongSelf->_indicator updateDone:shown pending:pending ?: @""];
    };
    if ([(id)recognizer respondsToSelector:@selector(setOnLevel:)])
        recognizer.onLevel = ^(float level) {
            QTVoiceInput *strongSelf = weakSelf;
            if (strongSelf && strongSelf->_generation == generation) [strongSelf->_indicator setLevel:level];
        };
    recognizer.onPreparing = ^{
        QTVoiceInput *strongSelf = weakSelf;
        if (strongSelf && strongSelf->_generation == generation)
            [strongSelf->_indicator updateDone:@"" pending:@"第一次使用，正在准备系统中文语音模型…"];
    };
    _recording = YES;
    BOOL started = [recognizer startWithVocabulary:@[] dictation:NO completion:^(NSString *text, NSString *error) {
        [weakSelf finishGeneration:generation text:text error:error];
    }];
    if (!started) { _recording = NO; [_indicator hide]; }
}

- (BOOL)released {
    if (_holdTimer) { [self cancelPending]; return NO; }   // 短按：不是说话，照常交给系统
    if (!_recording) return NO;
    _recording = NO; _finishing = YES;
    [_indicator showThinking];
    [self.recognizer stop];
    return YES;
}

- (void)finishGeneration:(NSUInteger)generation text:(NSString *)text error:(NSString *)error {
    if (generation != _generation) return;
    _recording = NO; _finishing = NO;
    id<QTVoiceInputHost> host = _host;
    NSString *result = [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (result.length && host) {
        // 最终上屏前整理一次：去掉嗯、呃和句首单独的啊、哈，再用词库纠正同音错字，
        // 再按读音把说错的古诗文、成语和词库里的长词换回原句（设置里关掉纠错就都不做）。
        NSString *cleaned = QTVoiceCorrectText(QTVoiceCleanFillers(result), _lexicon);
        if (QTPreferences.sharedPreferences.voiceLexiconCorrection) cleaned = QTVoiceFixPhrases(cleaned, _lexicon);
        Class recognizerClass = NSClassFromString(@"QTVoiceRecognizer");
        if (_refineEnabled && [[recognizerClass valueForKey:@"canRefine"] boolValue]) {
            // 系统有 Apple Intelligence：再做一次语义整理（最多等 1.5 秒），改动太大就不用。
            _finishing = YES;
            [_indicator showThinking];
            __weak QTVoiceInput *weakSelf = self;
            void (^refine)(NSString *, NSTimeInterval, void (^)(NSString *)) = ^(NSString *text, NSTimeInterval timeout, void (^done)(NSString *)) {
                ((void (*)(id, SEL, NSString *, NSTimeInterval, void (^)(NSString *)))objc_msgSend)(recognizerClass, NSSelectorFromString(@"refineText:timeout:completion:"), text, timeout, done);
            };
            refine(cleaned, 1.5, ^(NSString *refined) {
                QTVoiceInput *strongSelf = weakSelf;
                if (!strongSelf || strongSelf->_generation != generation) return;
                strongSelf->_finishing = NO;
                [strongSelf->_indicator hide];
                NSString *final = QTVoiceAcceptRefinement(cleaned, refined) ? refined : cleaned;
                [strongSelf->_host voiceInputInsertText:QTVoiceCorrectText(final, strongSelf->_lexicon)];
            });
            return;
        }
        [_indicator hide];
        [host voiceInputInsertText:cleaned];
        return;
    }
    [_indicator showMessage:error.length ? error : @"没有听到说话。"];
    __weak QTVoiceIndicator *indicator = _indicator;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((error.length ? 3.0 : 1.2) * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (generation == self->_generation && !self.busy) [indicator hide];
    });
}

- (void)cancelPending {
    [_holdTimer invalidate]; _holdTimer = nil;
    if (_recording || _finishing) {
        ++_generation;
        _recording = NO; _finishing = NO;
        [_recognizer cancel];
    }
    [_indicator hide];
}
@end
