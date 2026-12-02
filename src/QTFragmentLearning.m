#import "QTFragmentLearning.h"
#import "QTRimeEngine.h"
#import <InputMethodKit/InputMethodKit.h>
#import <os/log.h>

NS_ASSUME_NONNULL_BEGIN

static const NSUInteger QTFragmentMaxCharacters = 4;
// 读得准的 App：两次上屏最多隔 30 秒（光标位置另外核对）。
static const NSTimeInterval QTFragmentGap = 30;
// 读不准、只能信任上屏记录的 App（微信、浏览器）：最多隔 15 秒。
static const NSTimeInterval QTFragmentTrustedGap = 15;

// 真机排查用：只记步骤和数量，不记文字和拼音。
// log show --predicate 'subsystem == "com.quiettype.inputmethod" && category == "fragment"'
static os_log_t QTFragmentLog(void) {
    static os_log_t log;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ log = os_log_create("com.quiettype.inputmethod", "fragment"); });
    return log;
}

@interface QTFragment : NSObject
@property(nonatomic, copy) NSString *text;
@property(nonatomic, copy) NSString *displayed;
@property(nonatomic, copy) NSString *input;
@property(nonatomic, copy, nullable) NSArray<NSString *> *syllables;
@property(nonatomic) BOOL trimmed;
@end
@implementation QTFragment
@end

static BOOL QTFragmentIsHan(NSString *text) {
    if (!text.length) return NO;
    for (NSUInteger i = 0; i < text.length; ++i) {
        unichar c = [text characterAtIndex:i];
        if (!((c >= 0x3400 && c <= 0x4DBF) || (c >= 0x4E00 && c <= 0x9FFF))) return NO;
    }
    return YES;
}

static BOOL QTFragmentIsLetters(NSString *text) {
    static NSCharacterSet *other;
    if (!other) other = [[NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyz"] invertedSet];
    return text.length && [text rangeOfCharacterFromSet:other].location == NSNotFound;
}

// Rime 选词那一刻的 preedit 按音节加了分隔符（zheng'ji）；音节数等于字数才算拆对。
static NSArray<NSString *> *_Nullable QTFragmentSyllables(NSString *text, NSString *input, NSString *preedit) {
    NSCharacterSet *delimiters = [NSCharacterSet characterSetWithCharactersInString:@"' "];
    NSMutableArray<NSString *> *pieces = [NSMutableArray array];
    for (NSString *piece in [preedit componentsSeparatedByCharactersInSet:delimiters]) {
        if (!piece.length) continue;
        if (!QTFragmentIsLetters(piece)) { [pieces removeAllObjects]; break; }
        [pieces addObject:piece];
    }
    if (pieces.count == text.length) return pieces;
    NSString *letters = [[input componentsSeparatedByCharactersInSet:delimiters] componentsJoinedByString:@""];
    if (text.length == 1 && QTFragmentIsLetters(letters)) return @[letters];
    return nil;
}

@implementation QTFragmentLearning {
    NSMutableArray<QTFragment *> *_chain;
    __weak id _client;
    NSUInteger _caret;
    NSTimeInterval _time;
    BOOL _unverified;
    // #47：链在「信任上屏记录」模式——输入框读不准，靠输入法自己记的上屏、退格组链。
    BOOL _trusted;
}

- (instancetype)init {
    if ((self = [super init])) { _chain = [NSMutableArray array]; _caret = NSNotFound; }
    return self;
}

- (NSTimeInterval)now { return _clock ? _clock() : NSProcessInfo.processInfo.systemUptime; }

- (NSString *)chainText {
    NSMutableString *text = [NSMutableString string];
    for (QTFragment *fragment in _chain) [text appendString:fragment.text];
    return text;
}
- (NSString *)chainDisplayed {
    NSMutableString *text = [NSMutableString string];
    for (QTFragment *fragment in _chain) [text appendString:fragment.displayed];
    return text;
}
- (BOOL)trusted { return _trusted; }

- (void)clear {
    [_chain removeAllObjects];
    _client = nil;
    _caret = NSNotFound;
    _time = 0;
    _unverified = NO;
    _trusted = NO;
}

- (void)reset {
    if (_chain.count) os_log(QTFragmentLog(), "break: chain discarded (%lu fragments), not learned", (unsigned long)_chain.count);
    [self clear];
}

static BOOL QTFragmentReadable(id _Nullable client) {
    return [client respondsToSelector:@selector(selectedRange)] &&
        [client respondsToSelector:@selector(attributedSubstringFromRange:)];
}

// 读光标（往前退 offset 个字）前面 length 个字。读不到返回 nil。
static NSString *_Nullable QTFragmentRead(id _Nullable client, NSUInteger offset, NSUInteger length, NSUInteger *_Nullable caretOut) {
    if (!QTFragmentReadable(client)) return nil;
    @try {
        NSRange selection = [(id<IMKTextInput>)client selectedRange];
        if (selection.location == NSNotFound || selection.length || selection.location < offset + length) return nil;
        if (caretOut) *caretOut = selection.location;
        NSRange range = NSMakeRange(selection.location - offset - length, length);
        return [[(id<IMKTextInput>)client attributedSubstringFromRange:range] string];
    } @catch (NSException *exception) {
        // Hosts may not expose text ranges. Input still works; do not learn
        // an unverified compound or read unrelated surrounding document text.
        return nil;
    }
}

static BOOL QTFragmentsQualify(NSArray<QTFragment *> *fragments) {
    if (fragments.count < 2) return NO;
    NSUInteger characters = 0;
    BOOL pieced = NO;
    for (QTFragment *fragment in fragments) {
        characters += fragment.text.length;
        if (fragment.text.length == 1 || fragment.trimmed) pieced = YES;
    }
    return pieced && characters >= 2 && characters <= QTFragmentMaxCharacters;
}

- (BOOL)chainQualifies { return QTFragmentsQualify(_chain); }

- (void)teachFragments:(NSArray<QTFragment *> *)fragments {
    NSMutableArray *segments = [NSMutableArray array];
    NSUInteger characters = 0;
    for (QTFragment *fragment in fragments) {
        NSString *input = fragment.syllables ? [fragment.syllables componentsJoinedByString:@"'"] : fragment.input;
        if (!input.length) { os_log(QTFragmentLog(), "skip learn: a fragment has no pinyin"); return; }
        [segments addObject:@[fragment.text, input]];
        characters += fragment.text.length;
    }
    // 结果 0 = 失败；1 = 学了；2 = 合起来的拼音第 1 位已经是它，不学。
    QTSegmentLearning result = [QTRimeEngine.sharedEngine learnSegments:segments recordRecent:YES];
    os_log(QTFragmentLog(), "learn: %lu fragments, %lu chars, %{public}s, result %ld", (unsigned long)segments.count,
           (unsigned long)characters, _trusted ? "commit record" : "verified", (long)result);
}

// offset：链后面已经又上屏了几个字（核对时跳过它们）。
- (void)learnChainWithClient:(nullable id)client offset:(NSUInteger)offset {
    if (!_chain.count) return;
    if (![self chainQualifies]) {
        os_log(QTFragmentLog(), "skip learn: chain does not qualify (%lu fragments, %lu chars)",
               (unsigned long)_chain.count, (unsigned long)self.chainText.length);
        return;
    }
    if (_unverified && !_trusted) {
        // 最后一个动作是交给 App 的退格，还没被核对过：输入框已经变了就不学。
        NSString *expected = [self chainDisplayed];
        NSUInteger caret = NSNotFound;
        NSString *actual = client && client == _client ? QTFragmentRead(client, offset, expected.length, &caret) : nil;
        if (![actual isEqualToString:expected] || caret - offset != _caret) {
            os_log(QTFragmentLog(), "skip learn: backspace not confirmed by the text field");
            return;
        }
    }
    [self teachFragments:_chain];
}

// 链要超过 4 个字：先学已经成立的那条，再从新这段重新开始。前 3 个字正好是整段时再学一次前 3 个字
// （凌 → 仕 → 杰 → 说 → 了：凌仕杰说、凌仕杰都学，lingshijie 第 1 位就是凌仕杰；四字人名也不丢）。
- (void)learnBeforeOverflowWithClient:(nullable id)client offset:(NSUInteger)offset {
    [self learnChainWithClient:client offset:offset];
    if (![self chainQualifies] || (_unverified && !_trusted)) return;
    NSUInteger characters = 0;
    for (NSUInteger count = 1; count < _chain.count; ++count) {
        characters += _chain[count - 1].text.length;
        if (characters < 3) continue;
        NSArray *prefix = [_chain subarrayWithRange:NSMakeRange(0, count)];
        if (characters == 3 && QTFragmentsQualify(prefix)) [self teachFragments:prefix];
        break;
    }
}

- (void)finishWithClient:(nullable id)client {
    if (_chain.count) os_log(QTFragmentLog(), "break: chain finished (%lu fragments)", (unsigned long)_chain.count);
    [self learnChainWithClient:client ?: _client offset:0];
    [self clear];
}

- (BOOL)isIdle {
    return _chain.count && [self now] - _time > (_trusted ? QTFragmentTrustedGap : QTFragmentGap);
}

- (void)observeCommittedText:(NSString *)text displayedText:(NSString *)displayedText
                       input:(NSString *)input preedit:(nullable NSString *)preedit client:(nullable id)client {
    NSString *letters = [input stringByReplacingOccurrencesOfString:@"'" withString:@""];
    if (!QTFragmentIsHan(text) || !QTFragmentIsLetters(letters) || letters.length > 48 ||
        displayedText.length != text.length) {
        // 标点、英文：链在这里断开。
        if (_chain.count) os_log(QTFragmentLog(), "break: commit is not a Chinese fragment");
        [self finishWithClient:client];
        return;
    }
    NSTimeInterval now = [self now];
    if (_trusted && _chain.count && (!client || client != _client || now - _time > QTFragmentTrustedGap)) {
        // 上屏记录组的链：换了输入框或停顿超过 15 秒，结束它（学满足条件的）。
        os_log(QTFragmentLog(), "break: %{public}s", client && client == _client ? "time gap" : "other client");
        [self learnChainWithClient:_client offset:0];
        [self clear];
    }
    QTFragment *fragment = [QTFragment new];
    fragment.text = text; fragment.displayed = displayedText; fragment.input = letters;
    fragment.syllables = QTFragmentSyllables(text, input, preedit ?: @"");

    NSUInteger caret = NSNotFound;
    NSString *inserted = QTFragmentRead(client, 0, displayedText.length, &caret);
    if (_trusted || ![inserted isEqualToString:displayedText]) {
        // 输入框读不准（不能读、光标 NSNotFound、读到的不是刚上屏的字）：改用输入法自己的上屏记录。
        if (_trusted) os_log(QTFragmentLog(), "commit: using commit record");
        else os_log(QTFragmentLog(), "commit: text field unreliable (%{public}s), using commit record",
                    !QTFragmentReadable(client) ? "cannot read" : inserted ? "text differs" : "no caret or text");
        [self appendTrustedFragment:fragment client:client now:now];
        return;
    }
    os_log(QTFragmentLog(), "commit: verified by text field");
    NSUInteger start = caret - displayedText.length;

    if (_chain.count && (client != _client || start != _caret || now - _time > QTFragmentGap)) {
        // 和上一段不连着：旧链已在它最后一次上屏时核对过，结束它。
        os_log(QTFragmentLog(), "break: %{public}s", client != _client ? "other client" : start != _caret ? "caret moved" : "time gap");
        [self learnChainWithClient:client offset:displayedText.length];
        [self clear];
    } else if (_chain.count) {
        NSString *expected = [[self chainDisplayed] stringByAppendingString:displayedText];
        NSString *actual = QTFragmentRead(client, 0, expected.length, NULL);
        if (![actual isEqualToString:expected]) {
            // App 自己补全了字、退格没真删……链对不上，换链，不学旧链。
            os_log(QTFragmentLog(), "break: text field differs from chain");
            [self reset];
        } else {
            _unverified = NO;
            [self continueWithFragment:fragment client:client offset:displayedText.length];
        }
    }
    [self appendFragment:fragment client:client caret:caret now:now];
}

// 接上新片段之前：词边界、超过 4 个字。
- (void)continueWithFragment:(QTFragment *)fragment client:(nullable id)client offset:(NSUInteger)offset {
    if (fragment.text.length > 1 && [self chainQualifies]) {
        // 拼好的词后面紧跟一个完整的词（李政霖 + 说了）：学前面那条，从这个词重新开始。
        os_log(QTFragmentLog(), "break: whole word after a pieced chain");
        [self learnChainWithClient:client offset:offset];
        [self clear];
    } else if (self.chainText.length + fragment.text.length > QTFragmentMaxCharacters) {
        os_log(QTFragmentLog(), "break: over %lu chars", (unsigned long)QTFragmentMaxCharacters);
        [self learnBeforeOverflowWithClient:client offset:offset];
        [self clear];
    }
}

- (void)appendFragment:(QTFragment *)fragment client:(nullable id)client caret:(NSUInteger)caret now:(NSTimeInterval)now {
    if (fragment.text.length > QTFragmentMaxCharacters) { [self finishWithClient:client]; return; }
    [_chain addObject:fragment];
    _client = client;
    _caret = caret;
    _time = now;
    _unverified = NO;
}

// 信任上屏记录：同一个 client、和上一次上屏相隔 15 秒以内就接上（中间的方向键、鼠标、换输入框、
// ⌘ 组合键、回车等由输入控制器断链）；读得准时记下的旧链不丢。
- (void)appendTrustedFragment:(QTFragment *)fragment client:(nullable id)client now:(NSTimeInterval)now {
    if (_chain.count && (!client || client != _client || now - _time > QTFragmentTrustedGap)) {
        os_log(QTFragmentLog(), "break: %{public}s", client && client == _client ? "time gap" : "other client");
        [self learnChainWithClient:_client offset:0];
        [self clear];
    } else if (_chain.count) {
        _trusted = YES;
        _unverified = NO;
        [self continueWithFragment:fragment client:client offset:0];
    }
    _trusted = YES;
    [self appendFragment:fragment client:client caret:NSNotFound now:now];
    if (!_chain.count) _trusted = NO;
}

// 去掉链尾一个字。拆不出音节的词被删字时整条作废。
- (BOOL)dropLastCharacter {
    QTFragment *tail = _chain.lastObject;
    if (!tail || (!_trusted && (_caret == NSNotFound || _caret < 1))) return NO;
    if (tail.text.length == 1) {
        [_chain removeLastObject];
    } else {
        if (tail.syllables.count != tail.text.length || tail.displayed.length != tail.text.length) return NO;
        tail.text = [tail.text substringToIndex:tail.text.length - 1];
        tail.displayed = [tail.displayed substringToIndex:tail.displayed.length - 1];
        tail.syllables = [tail.syllables subarrayWithRange:NSMakeRange(0, tail.syllables.count - 1)];
        tail.trimmed = YES;
    }
    if (!_trusted) --_caret;
    return YES;
}

- (void)observeConfirmedBackspaceInClient:(nullable id)client {
    if (!_chain.count || client != _client || ![self dropLastCharacter]) { [self reset]; return; }
    os_log(QTFragmentLog(), "backspace: confirmed, dropped one char");
    _time = [self now];
}

- (void)observeBackspacePassedToClient:(nullable id)client {
    if (!_chain.count || client != _client || ![self dropLastCharacter]) { [self reset]; return; }
    // 读得准的 App 等下次上屏或学之前再读输入框核对；读不准的就按「删了一个字」记，不读输入框。
    os_log(QTFragmentLog(), "backspace: passed to app, dropped one char (%{public}s)", _trusted ? "commit record" : "check later");
    if (!_trusted) _unverified = YES;
    _time = [self now];
}
@end

NS_ASSUME_NONNULL_END
