#import "QTPinyinCorrection.h"
#import "QTCandidatePanel.h"

static const unichar QTHintStart = 0x1E;
static const unichar QTHintEnd = 0x1F;
// 每个音节最多两步编辑（引擎的纠错规则本来就是一次编辑；打错 = 划掉 + 补上算一步）。
static const NSUInteger QTMaximumEdits = 2;

@interface QTPinyinCorrectionHint ()
@property(nonatomic, readwrite) NSUInteger start;
@property(nonatomic, readwrite) NSUInteger end;
@property(nonatomic, readwrite, copy) NSArray<NSString *> *typed;
@property(nonatomic, readwrite, copy) NSArray<NSString *> *correct;
@property(nonatomic, readwrite, copy) NSString *flags;
@end
@implementation QTPinyinCorrectionHint
@end

static BOOL QTIsSyllable(NSString *text) {
    static NSCharacterSet *invalid;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ invalid = [[NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyzü"] invertedSet]; });
    return text.length > 0 && [text rangeOfCharacterFromSet:invalid].location == NSNotFound;
}

static BOOL QTParseIndex(NSString *text, NSUInteger *value) {
    if (!text.length || text.length > 6) return NO;
    NSScanner *scanner = [NSScanner scannerWithString:text];
    long long number = 0;
    if (![scanner scanLongLong:&number] || !scanner.isAtEnd || number < 0) return NO;
    *value = (NSUInteger)number;
    return YES;
}

static NSArray<NSString *> *QTSplitSyllables(NSString *text) {
    NSMutableArray *parts = [NSMutableArray array];
    for (NSString *part in [text componentsSeparatedByCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"' "]])
        if (part.length) [parts addObject:part];
    return parts;
}

NSString *QTPinyinCorrectionStripComment(NSString *comment, QTPinyinCorrectionHint **hint) {
    if (hint) *hint = nil;
    if (!comment.length || [comment characterAtIndex:0] != QTHintStart) return comment ?: @"";
    NSRange close = [comment rangeOfString:[NSString stringWithCharacters:&QTHintEnd length:1]];
    NSString *marker = [comment substringWithRange:NSMakeRange(1, (close.location == NSNotFound ? comment.length : close.location) - 1)];
    NSString *rest = close.location == NSNotFound ? @"" : [comment substringFromIndex:NSMaxRange(close)];
    if (!hint) return rest;
    NSArray<NSString *> *fields = [marker componentsSeparatedByString:@"\t"];
    if (fields.count < 6 || ![fields[0] isEqualToString:@"QTP1"]) return rest;
    NSUInteger start = 0, end = 0;
    if (!QTParseIndex(fields[1], &start) || !QTParseIndex(fields[2], &end) || end < start) return rest;
    NSArray *typed = QTSplitSyllables(fields[3]), *correct = QTSplitSyllables(fields[4]);
    if (!typed.count || typed.count != correct.count) return rest;
    for (NSUInteger i = 0; i < typed.count; ++i)
        if (!QTIsSyllable(typed[i]) || !QTIsSyllable(correct[i])) return rest;
    QTPinyinCorrectionHint *parsed = [QTPinyinCorrectionHint new];
    parsed.start = start; parsed.end = end;
    parsed.typed = typed; parsed.correct = correct;
    parsed.flags = fields[5];
    *hint = parsed;
    return rest;
}

// 比较用：ü / v 一样；j q x y 后的 u / v、n l 后的 ue / ve 也一样（方案本来就这么认）。
static NSString *QTComparable(NSString *syllable) {
    NSMutableString *s = [[syllable stringByReplacingOccurrencesOfString:@"ü" withString:@"v"] mutableCopy];
    [s replaceOccurrencesOfString:@"^([jqxy])v" withString:@"$1u" options:NSRegularExpressionSearch range:NSMakeRange(0, s.length)];
    [s replaceOccurrencesOfString:@"^([nl])ue$" withString:@"$1ve" options:NSRegularExpressionSearch range:NSMakeRange(0, s.length)];
    return s;
}

// 显示用：和 schema 的 preedit_format 一样，n l 后的 v 写成 ü，j q x y 后的 v 写成 u。
static NSString *QTDisplayPinyin(NSString *text) {
    NSMutableString *s = [text mutableCopy];
    [s replaceOccurrencesOfString:@"([nl])v" withString:@"$1ü" options:NSRegularExpressionSearch range:NSMakeRange(0, s.length)];
    [s replaceOccurrencesOfString:@"([jqxy])v" withString:@"$1u" options:NSRegularExpressionSearch range:NSMakeRange(0, s.length)];
    return s;
}

BOOL QTPinyinSyllableAcceptable(NSString *typed, NSString *correct, BOOL last, NSString *flags) {
    NSString *t = QTComparable(typed), *c = QTComparable(correct);
    if ([t isEqualToString:c]) return YES;
    if (![c hasPrefix:t]) return NO;
    BOOL initialOnly = t.length == 1 || [t isEqualToString:@"zh"] || [t isEqualToString:@"ch"] || [t isEqualToString:@"sh"];
    if (initialOnly && [flags containsString:@"a"]) return YES;
    return last && [flags containsString:@"c"];
}

typedef NS_ENUM(NSInteger, QTEdit) { QTEditMatch, QTEditSwap, QTEditSubstitute, QTEditInsert, QTEditDelete };

static void QTAppend(NSMutableAttributedString *out, NSString *text, NSString *mark) {
    if (!text.length) return;
    NSDictionary *attributes = mark ? @{QTPinyinMarkAttribute: mark} : @{};
    [out appendAttributedString:[[NSAttributedString alloc] initWithString:text attributes:attributes]];
}

NSAttributedString *QTPinyinAlignSyllable(NSString *typedSyllable, NSString *correctSyllable) {
    NSString *typed = QTDisplayPinyin(typedSyllable), *correct = QTDisplayPinyin(correctSyllable);
    NSUInteger n = typed.length, m = correct.length;
    if (!n || !m || n > 12 || m > 12) return nil;
    unichar t[16], c[16];
    [typed getCharacters:t range:NSMakeRange(0, n)];
    [correct getCharacters:c range:NSMakeRange(0, m)];
    // d[i][j]：把 typed[i...] 对齐到 correct[j...] 的最少编辑步数（限定相邻对调的编辑距离）。
    // 从前往后走，平手时优先「相同」，所以连按两次时划掉的是后一个。
    NSUInteger d[17][17];
    for (NSInteger i = (NSInteger)n; i >= 0; --i) {
        for (NSInteger j = (NSInteger)m; j >= 0; --j) {
            if (i == (NSInteger)n) { d[i][j] = m - j; continue; }
            if (j == (NSInteger)m) { d[i][j] = n - i; continue; }
            NSUInteger best = 1 + MIN(d[i + 1][j + 1], MIN(d[i + 1][j], d[i][j + 1]));
            if (t[i] == c[j]) best = MIN(best, d[i + 1][j + 1]);
            if (i + 1 < (NSInteger)n && j + 1 < (NSInteger)m && t[i] == c[j + 1] && t[i + 1] == c[j] && t[i] != t[i + 1])
                best = MIN(best, 1 + d[i + 2][j + 2]);
            d[i][j] = best;
        }
    }
    if (d[0][0] == 0 || d[0][0] > QTMaximumEdits) return nil;
    NSMutableAttributedString *out = [[NSMutableAttributedString alloc] init];
    NSUInteger i = 0, j = 0;
    while (i < n || j < m) {
        QTEdit edit;
        if (i < n && j < m && t[i] == c[j] && d[i][j] == d[i + 1][j + 1]) edit = QTEditMatch;
        else if (i + 1 < n && j + 1 < m && t[i] == c[j + 1] && t[i + 1] == c[j] && t[i] != t[i + 1] && d[i][j] == 1 + d[i + 2][j + 2]) edit = QTEditSwap;
        else if (i < n && j < m && d[i][j] == 1 + d[i + 1][j + 1]) edit = QTEditSubstitute;
        else if (j < m && d[i][j] == 1 + d[i][j + 1]) edit = QTEditInsert;
        else edit = QTEditDelete;
        NSString *typedChar = i < n ? [NSString stringWithCharacters:&t[i] length:1] : @"";
        NSString *correctChar = j < m ? [NSString stringWithCharacters:&c[j] length:1] : @"";
        switch (edit) {
            case QTEditMatch: QTAppend(out, typedChar, nil); ++i; ++j; break;
            case QTEditSubstitute: QTAppend(out, typedChar, @"wrong"); QTAppend(out, correctChar, @"missing"); ++i; ++j; break;
            case QTEditInsert: QTAppend(out, correctChar, @"missing"); ++j; break;
            case QTEditDelete: QTAppend(out, typedChar, @"wrong"); ++i; break;
            case QTEditSwap:
                // 对调 = 多一个 + 少一个：wie → w i̶ e i（前一个划掉，后面补上）。
                QTAppend(out, typedChar, @"wrong");
                QTAppend(out, [NSString stringWithCharacters:&t[i + 1] length:1], nil);
                QTAppend(out, typedChar, @"missing");
                i += 2; j += 2;
                break;
        }
    }
    return out;
}

NSAttributedString *QTPinyinCorrectionSegment(QTPinyinCorrectionHint *hint) {
    if (!hint.typed.count || hint.typed.count != hint.correct.count) return nil;
    NSMutableAttributedString *out = [[NSMutableAttributedString alloc] init];
    BOOL marked = NO;
    for (NSUInteger i = 0; i < hint.typed.count; ++i) {
        if (i) QTAppend(out, @"'", nil);
        BOOL last = i + 1 == hint.typed.count;
        if (QTPinyinSyllableAcceptable(hint.typed[i], hint.correct[i], last, hint.flags ?: @"")) {
            QTAppend(out, QTDisplayPinyin(hint.typed[i]), nil);
            continue;
        }
        NSAttributedString *aligned = QTPinyinAlignSyllable(hint.typed[i], hint.correct[i]);
        if (!aligned) return nil;
        [out appendAttributedString:aligned];
        marked = YES;
    }
    return marked ? out : nil;
}

NSAttributedString *QTPinyinCorrectionRow(QTPinyinCorrectionHint *hint, NSString *convertedPrefix, NSString *rawInput) {
    NSAttributedString *segment = QTPinyinCorrectionSegment(hint);
    if (!segment) return nil;
    NSData *bytes = [rawInput ?: @"" dataUsingEncoding:NSUTF8StringEncoding];
    if (hint.end > bytes.length) return nil;
    NSString *before = [[NSString alloc] initWithData:[bytes subdataWithRange:NSMakeRange(0, hint.start)] encoding:NSUTF8StringEncoding];
    NSString *after = [[NSString alloc] initWithData:[bytes subdataWithRange:NSMakeRange(hint.end, bytes.length - hint.end)] encoding:NSUTF8StringEncoding];
    if (!before || !after) return nil;
    NSMutableAttributedString *row = [[NSMutableAttributedString alloc] init];
    // 候选前面是已经选好的部分：preedit 里那段中文；万一没有，就用原始字母。
    if (hint.start) QTAppend(row, convertedPrefix.length ? convertedPrefix : [QTDisplayPinyin(before) stringByAppendingString:@"'"], nil);
    [row appendAttributedString:segment];
    if (after.length) {
        unichar first = [after characterAtIndex:0];
        QTAppend(row, first == '\'' || first == ' ' ? QTDisplayPinyin(after) : [@"'" stringByAppendingString:QTDisplayPinyin(after)], nil);
    }
    return row;
}
