#import "QTPasteLearning.h"
#import "QTPinyinReading.h"
#import <InputMethodKit/InputMethodKit.h>
#import <os/log.h>

NS_ASSUME_NONNULL_BEGIN

static const NSUInteger QTPasteMinimumLength = 2;
static const NSUInteger QTPasteMaximumLength = 2000;
// 粘贴位置前面核对几个字（确认文字确实插在 ⌘V 时的光标处）。
static const NSUInteger QTPasteContextLength = 8;
// 每次粘贴最多试多少个候选词、最多学会多少个。
static const NSUInteger QTPasteCandidateLimit = 40;
static const NSUInteger QTPasteLearnLimit = 10;
// 「现在打不出来」的判定：整词看前 9 个候选；单字拼成的串（多半是人名、生僻药名）只看第 1 位——
// #38 人名候选常把没学过的名字排在第 2–3 位，学了才能直接第 1 个打出来。
static const NSUInteger QTPasteWordRank = 9;
static const NSUInteger QTPasteRunRank = 1;
// ⌘V 之后第几秒读光标：App 收到按键后才粘贴，第一轮主循环多半还没变；
// 有的 App（#47 微信、浏览器）光标更新得慢，一直看到 1.5 秒。下一次按键到来时也先核对一次。
static const NSTimeInterval QTPasteCheckTimes[] = {0, 0.1, 0.3, 0.6, 1.0, 1.5};
static const NSUInteger QTPasteCheckCount = sizeof(QTPasteCheckTimes) / sizeof(QTPasteCheckTimes[0]);
// 两次学词之间留一点空，让按键先处理。
static const NSTimeInterval QTPasteLearnGap = 0.02;

// 真机排查用：只记步骤和数量，不记文字。log show --predicate 'subsystem == "com.quiettype.inputmethod" && category == "paste"'
static os_log_t QTPasteLog(void) {
    static os_log_t log;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ log = os_log_create("com.quiettype.inputmethod", "paste"); });
    return log;
}

// 切词器对多音字只给一个读音（「泊」给 pō），药名里两种都有人打（替尔泊肽 bo、泊沙康唑 po）。
// 这些字两种读音都学，和 #40 词库的读音校对表一致。
static NSDictionary<NSString *, NSArray<NSString *> *> *QTPastePolyphones(void) {
    return @{@"泊": @[@"bo", @"po"], @"柏": @[@"bai", @"bo"], @"勒": @[@"le", @"lei"]};
}

static BOOL QTPasteIsHan(unichar c) { return (c >= 0x3400 && c <= 0x4DBF) || (c >= 0x4E00 && c <= 0x9FFF); }
static BOOL QTPasteAllHan(NSString *text) {
    if (!text.length) return NO;
    for (NSUInteger i = 0; i < text.length; ++i) if (!QTPasteIsHan([text characterAtIndex:i])) return NO;
    return YES;
}

// 拉丁转写 → 不带声调的小写拼音（ü 写作 v）；只留 a-z 和分隔用的空格。其他字符返回 nil。
static NSString *_Nullable QTPastePlainPinyin(NSString *_Nullable latin) {
    if (!latin.length) return nil;
    NSString *decomposed = [latin.lowercaseString decomposedStringWithCanonicalMapping];
    // 分解后 ü 是 u + U+0308（后面可能还跟声调，所以要逐码元匹配）。
    decomposed = [decomposed stringByReplacingOccurrencesOfString:@"ü" withString:@"v" options:NSLiteralSearch range:NSMakeRange(0, decomposed.length)];
    NSMutableString *plain = [NSMutableString string];
    for (NSUInteger i = 0; i < decomposed.length; ++i) {
        unichar c = [decomposed characterAtIndex:i];
        if (c >= 'a' && c <= 'z') [plain appendFormat:@"%C", c];
        else if (c == ' ' || c == '\'') [plain appendString:@" "];
        else if (c >= 0x0300 && c <= 0x036F) continue; // 声调等组合符号
        else return nil;
    }
    return plain;
}

static NSArray<NSString *> *QTPasteWords(NSString *plain) {
    NSMutableArray *words = [NSMutableArray array];
    for (NSString *piece in [plain componentsSeparatedByString:@" "]) if (piece.length) [words addObject:piece];
    return words;
}

// 一个词按字配拼音。多字词按词查多音字表（#56：银行 yin hang，切词器的转写会注成 yin xing），
// 查不到的字用系统转写；单字和注不出的再用切词器的转写（带上下文），音节数要对得上。
static NSArray<NSString *> *_Nullable QTPasteSyllables(NSString *token, NSString *_Nullable tokenizerLatin) {
    if (token.length > 1) {
        NSArray<NSString *> *syllables = QTPinyinReadingSyllables(token);
        if (syllables.count == token.length) return syllables;
    }
    NSString *whole = QTPastePlainPinyin(tokenizerLatin);
    if (!whole) return nil;
    NSArray<NSString *> *wholeWords = QTPasteWords(whole);
    return wholeWords.count == token.length ? wholeWords : nil;
}

// 单字串两头常是虚词（李政霖去 / 和邝霁岚），去掉再看。
static BOOL QTPasteIsFunctionCharacter(NSString *character) {
    static NSString *characters = @"的地得了着过是在和与及或也都就又还才把被给对向从跟去来说要会能很不没这那哪我你他她它们个吗呢吧啊呀嘛么之其而且但让请将已于以为由叫";
    return [characters rangeOfString:character].location != NSNotFound;
}

@interface QTPasteToken : NSObject
@property(nonatomic, copy) NSString *text;
@property(nonatomic, copy) NSArray<NSString *> *syllables;
@property(nonatomic) NSUInteger end;
@end
@implementation QTPasteToken
@end

@implementation QTPasteLearning {
    __weak id _client;
    NSRange _selection;
    NSString *_context;
    NSUInteger _generation;
    BOOL _pending;
    NSMutableArray<NSArray *> *_queue;
    NSUInteger _learned;
    BOOL _draining;
}

- (instancetype)init {
    if ((self = [super init])) _queue = [NSMutableArray array];
    return self;
}

+ (NSArray<NSArray<NSString *> *> *)segmentsForWord:(NSString *)word syllables:(NSArray<NSString *> *)syllables {
    if (word.length != syllables.count) return @[];
    NSMutableArray *segments = [NSMutableArray array];
    for (NSUInteger i = 0; i < word.length; ++i)
        [segments addObject:@[[word substringWithRange:NSMakeRange(i, 1)], syllables[i]]];
    return segments;
}

+ (NSArray<NSArray *> *)candidatesFromText:(NSString *)text limit:(NSUInteger)limit {
    if (!text.length || !limit) return @[];
    NSMutableArray *tokens = [NSMutableArray array]; // QTPasteToken 或 NSNull（断点）
    CFStringTokenizerRef tokenizer = CFStringTokenizerCreate(NULL, (__bridge CFStringRef)text, CFRangeMake(0, (CFIndex)text.length),
        kCFStringTokenizerUnitWord, (__bridge CFLocaleRef)[NSLocale localeWithLocaleIdentifier:@"zh_Hans"]);
    if (!tokenizer) return @[];
    while (CFStringTokenizerAdvanceToNextToken(tokenizer) != kCFStringTokenizerTokenNone) {
        CFRange range = CFStringTokenizerGetCurrentTokenRange(tokenizer);
        if (range.location == kCFNotFound || range.length <= 0) continue;
        NSString *piece = [text substringWithRange:NSMakeRange((NSUInteger)range.location, (NSUInteger)range.length)];
        if (!QTPasteAllHan(piece)) continue;
        NSString *latin = CFBridgingRelease(CFStringTokenizerCopyCurrentTokenAttribute(tokenizer, kCFStringTokenizerAttributeLatinTranscription));
        NSArray<NSString *> *syllables = QTPasteSyllables(piece, latin);
        if (!syllables) continue;
        QTPasteToken *token = [QTPasteToken new];
        token.text = piece; token.syllables = syllables; token.end = (NSUInteger)(range.location + range.length);
        // 不紧挨着的（中间有标点、空格、拉丁字母或者没认出的字）记一个断点。
        QTPasteToken *previous = tokens.lastObject; // 断点只在 token 前插入，最后一个总是 token
        if (previous && previous.end != (NSUInteger)range.location) [tokens addObject:(QTPasteToken *)NSNull.null];
        [tokens addObject:token];
    }
    CFRelease(tokenizer);

    NSMutableOrderedSet<NSString *> *seen = [NSMutableOrderedSet orderedSet];
    NSMutableArray<NSArray *> *runs = [NSMutableArray array], *words = [NSMutableArray array];
    void (^add)(NSMutableArray *, NSString *, NSArray *, NSUInteger) = ^(NSMutableArray *list, NSString *word, NSArray *syllables, NSUInteger rank) {
        // 多音字展开成几种读音，各学一次。
        NSMutableArray<NSArray<NSString *> *> *variants = [NSMutableArray arrayWithObject:syllables];
        for (NSUInteger i = 0; i < word.length && i < syllables.count; ++i) {
            NSArray<NSString *> *readings = QTPastePolyphones()[[word substringWithRange:NSMakeRange(i, 1)]];
            if (!readings) continue;
            NSUInteger existing = variants.count;
            for (NSUInteger v = 0; v < existing; ++v)
                for (NSString *reading in readings) {
                    if ([variants[v][i] isEqualToString:reading]) continue;
                    NSMutableArray *changed = [variants[v] mutableCopy];
                    changed[i] = reading;
                    [variants addObject:changed];
                }
        }
        for (NSArray<NSString *> *variant in variants) {
            NSString *key = [word stringByAppendingFormat:@"|%@", [variant componentsJoinedByString:@" "]];
            if ([seen containsObject:key]) continue;
            [seen addObject:key];
            [list addObject:@[word, variant, @(rank)]];
        }
    };
    NSMutableArray<QTPasteToken *> *run = [NSMutableArray array];
    void (^flush)(void) = ^{
        // 单字串在虚词处断开（「奥莱泊肽在第」→「奥莱泊肽」），每段 2～4 个字才学。
        NSMutableArray<NSArray<QTPasteToken *> *> *pieces = [NSMutableArray array];
        NSMutableArray<QTPasteToken *> *piece = [NSMutableArray array];
        for (QTPasteToken *token in run) {
            if (QTPasteIsFunctionCharacter(token.text)) { if (piece.count) [pieces addObject:[piece copy]]; [piece removeAllObjects]; }
            else [piece addObject:token];
        }
        if (piece.count) [pieces addObject:[piece copy]];
        for (NSArray<QTPasteToken *> *part in pieces) {
            if (part.count < 2 || part.count > 4) continue;
            NSMutableString *word = [NSMutableString string];
            NSMutableArray *syllables = [NSMutableArray array];
            for (QTPasteToken *token in part) { [word appendString:token.text]; [syllables addObjectsFromArray:token.syllables]; }
            add(runs, word, syllables, QTPasteRunRank);
        }
        [run removeAllObjects];
    };
    for (id item in tokens) {
        if (item == NSNull.null) { flush(); continue; }
        QTPasteToken *token = item;
        if (token.text.length == 1) { [run addObject:token]; continue; }
        flush();
        if (token.text.length <= 6) add(words, token.text, token.syllables, QTPasteWordRank);
    }
    flush();
    NSMutableArray *result = [runs mutableCopy];
    [result addObjectsFromArray:words];
    if (result.count > limit) [result removeObjectsInRange:NSMakeRange(limit, result.count - limit)];
    return result;
}

#pragma mark - 读输入框

- (BOOL)isAllowed { return _allowed && _allowed(); }

- (void)schedule:(NSTimeInterval)delay block:(dispatch_block_t)block {
    if (_scheduler) { _scheduler(delay, block); return; }
    if (delay <= 0) dispatch_async(dispatch_get_main_queue(), block);
    else dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), block);
}

static BOOL QTPasteReadable(id _Nullable client) {
    return [client respondsToSelector:@selector(selectedRange)] &&
        [client respondsToSelector:@selector(attributedSubstringFromRange:)];
}

static BOOL QTPasteSelection(id client, NSRange *selection) {
    @try {
        NSRange range = [(id<IMKTextInput>)client selectedRange];
        if (range.location == NSNotFound || range.length == NSNotFound || range.length > NSUIntegerMax - range.location) return NO;
        *selection = range;
        return YES;
    } @catch (NSException *exception) { return NO; }
}

static NSString *_Nullable QTPasteRead(id client, NSRange range) {
    if (!range.length) return @"";
    @try {
        NSString *value = [[(id<IMKTextInput>)client attributedSubstringFromRange:range] string];
        return value.length == range.length ? value : nil;
    } @catch (NSException *exception) { return nil; }
}

+ (nullable NSString *)textBeforeCursorInClient:(nullable id)client limit:(NSUInteger)limit {
    if (!QTPasteReadable(client)) return nil;
    NSRange selection;
    if (!QTPasteSelection(client, &selection)) return nil;
    NSUInteger length = MIN(limit, selection.location);
    NSString *text = QTPasteRead(client, NSMakeRange(selection.location - length, length));
    if (text.length < 2) return text;
    // 开头可能截在代理对或组合字符中间：丢掉不完整的第一个字。
    NSRange first = [text rangeOfComposedCharacterSequenceAtIndex:0];
    if (first.location == 0 && first.length == 1 && CFStringIsSurrogateLowCharacter([text characterAtIndex:0]))
        return [text substringFromIndex:1];
    return text;
}

- (BOOL)hasPendingPaste { return _pending; }
- (NSUInteger)queuedCount { return _queue.count; }

- (void)cancelPendingPaste {
    _pending = NO;
    _client = nil;
    _context = nil;
    ++_generation;
}

- (void)reset {
    [self cancelPendingPaste];
    [_queue removeAllObjects];
    _learned = 0;
}

- (void)observePasteInClient:(nullable id)client {
    [self cancelPendingPaste];
    os_log(QTPasteLog(), "cmd-v reached input method");
    if (![self isAllowed]) { os_log(QTPasteLog(), "skip: learning off, secure input or terminal"); return; }
    if (!QTPasteReadable(client)) { os_log(QTPasteLog(), "skip: client cannot read text"); return; }
    NSRange selection;
    if (!QTPasteSelection(client, &selection)) { os_log(QTPasteLog(), "skip: no selection range"); return; }
    NSUInteger contextLength = MIN(QTPasteContextLength, selection.location);
    NSString *context = QTPasteRead(client, NSMakeRange(selection.location - contextLength, contextLength));
    if (!context) return;
    _client = client;
    _selection = selection;
    _context = context;
    _pending = YES;
    os_log(QTPasteLog(), "cmd-v seen");
    [self scheduleCheck:0 generation:_generation];
}

- (void)scheduleCheck:(NSUInteger)attempt generation:(NSUInteger)generation {
    __weak QTPasteLearning *weakSelf = self;
    NSTimeInterval delay = QTPasteCheckTimes[attempt] - (attempt ? QTPasteCheckTimes[attempt - 1] : 0);
    [self schedule:delay block:^{ [weakSelf checkPaste:attempt generation:generation]; }];
}

- (void)checkPendingPasteBeforeKey {
    if (!_pending) return;
    os_log(QTPasteLog(), "next key arrived: checking before giving up");
    [self checkPaste:NSNotFound generation:_generation];
}

// attempt = NSNotFound：下一次按键到来时的最后一次核对。
- (void)checkPaste:(NSUInteger)attempt generation:(NSUInteger)generation {
    if (!_pending || generation != _generation) return;
    id client = _client;
    NSRange selection;
    if (!client || ![self isAllowed] || !QTPasteSelection(client, &selection)) {
        os_log(QTPasteLog(), "skip: client gone, learning off or no selection range");
        [self cancelPendingPaste];
        return;
    }
    if (NSEqualRanges(selection, _selection)) {
        // App 还没粘贴完：稍后再看。
        if (attempt != NSNotFound && attempt + 1 < QTPasteCheckCount) { [self scheduleCheck:attempt + 1 generation:generation]; return; }
        // 微信、浏览器等：经 IMKTextInput 读到的光标一直不更新，这次学不到（不去读剪贴板）。
        if (attempt == NSNotFound) os_log(QTPasteLog(), "skip: cursor did not move before the next key (app does not report the paste)");
        else os_log(QTPasteLog(), "skip: cursor did not move within %.1f s (app does not report the paste; clipboard is not read)",
                    QTPasteCheckTimes[QTPasteCheckCount - 1]);
        [self cancelPendingPaste];
        return;
    }
    os_log(QTPasteLog(), "cursor moved at check %ld", attempt == NSNotFound ? -1L : (long)attempt);
    NSRange original = _selection;
    NSString *context = _context;
    [self cancelPendingPaste];
    // 粘贴后光标应在插入的文字后面、没有选中；向后移了 n 个字。
    if (selection.length || selection.location <= original.location) { os_log(QTPasteLog(), "skip: selection or cursor moved back"); return; }
    NSUInteger length = selection.location - original.location;
    if (length < QTPasteMinimumLength || length > QTPasteMaximumLength) { os_log(QTPasteLog(), "skip: length %lu", (unsigned long)length); return; }
    NSString *before = QTPasteRead(client, NSMakeRange(original.location - context.length, context.length));
    if (![before isEqualToString:context]) { os_log(QTPasteLog(), "skip: context changed"); return; }
    NSString *pasted = QTPasteRead(client, NSMakeRange(original.location, length));
    if (!pasted) { os_log(QTPasteLog(), "skip: text unreadable"); return; }
    NSArray *candidates = [QTPasteLearning candidatesFromText:pasted limit:QTPasteCandidateLimit];
    pasted = nil; // 原文到此为止，只留候选词。
    os_log(QTPasteLog(), "read %lu chars, %lu candidates", (unsigned long)length, (unsigned long)candidates.count);
    if (!candidates.count) return;
    [_queue setArray:candidates];
    _learned = 0;
    [self scheduleLearning];
}

#pragma mark - 分批学

- (void)scheduleLearning {
    if (_draining || !_queue.count) return;
    _draining = YES;
    __weak QTPasteLearning *weakSelf = self;
    [self schedule:QTPasteLearnGap block:^{ [weakSelf learnNext]; }];
}

- (void)learnNext {
    _draining = NO;
    if (!_queue.count) return;
    if (![self isAllowed] || _learned >= QTPasteLearnLimit) { [_queue removeAllObjects]; return; }
    NSArray *item = _queue.firstObject;
    [_queue removeObjectAtIndex:0];
    NSArray *segments = [QTPasteLearning segmentsForWord:item[0] syllables:item[1]];
    QTSegmentLearning result = QTSegmentLearningFailed;
    if (segments.count >= 2) {
        NSUInteger rank = [item[2] unsignedIntegerValue];
        result = _learner ? _learner(segments, rank)
            : [QTRimeEngine.sharedEngine learnSegments:segments recordRecent:NO skipIfRankedWithin:rank];
    }
    if (result == QTSegmentLearningLearned) ++_learned;
    os_log(QTPasteLog(), "learn result %ld (learned %lu)", (long)result, (unsigned long)_learned);
    if (_learned >= QTPasteLearnLimit) [_queue removeAllObjects];
    [self scheduleLearning];
}
@end

NS_ASSUME_NONNULL_END
