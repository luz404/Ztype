#import "QTEditingHelpers.h"
#import "QTChineseConverter.h"
#import <CoreFoundation/CoreFoundation.h>

@interface QTEditingPlan ()
@property(nonatomic, readwrite) NSRange replacementRange;
@property(nonatomic, copy, readwrite) NSString *text;
@property(nonatomic, readwrite) NSUInteger caretOffset;
@property(nonatomic, copy, readwrite) NSString *reason;
@end
@implementation QTEditingPlan
@end

static BOOL QTValidText(NSString *text, NSUInteger maximum) {
    return [text isKindOfClass:NSString.class] && text.length <= maximum &&
        [text dataUsingEncoding:NSUTF8StringEncoding allowLossyConversion:NO] != nil &&
        [text rangeOfString:[NSString stringWithCharacters:(unichar[]){0} length:1]].location == NSNotFound;
}

static BOOL QTValidContext(NSString *before, NSString *selected, NSString *after) {
    return QTValidText(before, 2048) && QTValidText(selected, 4096) && QTValidText(after, 2048) &&
        before.length + selected.length + after.length <= 8192;
}

static BOOL QTScalarBoundary(NSString *text, NSUInteger index) {
    if (index > text.length) return NO;
    if (!index || index == text.length) return YES;
    return !(CFStringIsSurrogateHighCharacter([text characterAtIndex:index - 1]) &&
        CFStringIsSurrogateLowCharacter([text characterAtIndex:index]));
}

static QTEditingPlan *QTPlan(NSString *before, NSString *selected, NSString *after, NSRange range,
                             NSString *text, NSUInteger caret, NSString *reason) {
    NSString *window = [[before stringByAppendingString:selected] stringByAppendingString:after];
    if (range.location > window.length || range.length > window.length - range.location ||
        !QTScalarBoundary(window, range.location) || !QTScalarBoundary(window, NSMaxRange(range)) ||
        !QTValidText(text, 8192)) return nil;
    NSString *result = [window stringByReplacingCharactersInRange:range withString:text];
    if (result.length > 16384 || !QTScalarBoundary(result, caret)) return nil;
    QTEditingPlan *plan = [QTEditingPlan new];
    plan.replacementRange = range;
    plan.text = text;
    plan.caretOffset = caret;
    plan.reason = reason;
    return plan;
}

static NSDictionary<NSString *, NSString *> *QTPairs(void) {
    return @{@"(":@")", @"[":@"]", @"{":@"}", @"（":@"）", @"【":@"】", @"《":@"》",
             @"“":@"”", @"‘":@"’", @"\"":@"\"", @"'":@"'", @"［":@"］", @"｛":@"｝",
             @"＜":@"＞", @"＂":@"＂", @"＇":@"＇"};
}

static NSString *QTChineseQuote(NSString *before, NSString *selected, NSString *after,
                                NSString *opening, NSString *closing) {
    if (!selected.length && [after hasPrefix:closing]) return closing;
    // A selected range is wrapped. Otherwise a visible unmatched opener means
    // the user is finishing that quote after moving/deleting its original closer.
    if (!selected.length) {
        NSInteger unmatched = 0;
        for (NSUInteger i = 0; i < before.length; ++i) {
            unichar c = [before characterAtIndex:i];
            if (c == [opening characterAtIndex:0]) ++unmatched;
            else if (c == [closing characterAtIndex:0] && unmatched > 0) --unmatched;
        }
        if (unmatched > 0) return closing;
    }
    return opening;
}

static NSString *QTInsertionInCharacterMode(NSString *insertion, NSString *before, NSString *selected,
                                           NSString *after, QTEditingOptions options) {
    NSString *text = insertion;
    if (options & QTEditingOptionChinesePunctuation) {
        NSDictionary *punctuation = @{@"(":@"（", @")":@"）", @"[":@"【", @"]":@"】", @"<":@"《", @">":@"》",
            @",":@"，", @".":@"。", @":":@"：", @";":@"；", @"?":@"？", @"!":@"！", @"_":@"——", @"~":@"～", @"\\":@"、"};
        text = punctuation[text] ?: text;
        if ([text isEqualToString:@"\""]) text = QTChineseQuote(before, selected, after, @"“", @"”");
        else if ([text isEqualToString:@"'"]) text = QTChineseQuote(before, selected, after, @"‘", @"’");
    }
    if (options & QTEditingOptionFullWidth) {
        NSMutableString *wide = [NSMutableString stringWithCapacity:text.length];
        for (NSUInteger i = 0; i < text.length; ++i) {
            unichar c = [text characterAtIndex:i];
            if (c == ' ') c = 0x3000;
            else if (c >= 0x21 && c <= 0x7e) c += 0xfee0;
            [wide appendString:[NSString stringWithCharacters:&c length:1]];
        }
        text = wide;
    }
    return text;
}

static UTF32Char QTFirstScalar(NSString *text) {
    if (!text.length) return 0;
    unichar first = [text characterAtIndex:0];
    if (CFStringIsSurrogateHighCharacter(first) && text.length > 1)
        return CFStringGetLongCharacterForSurrogatePair(first, [text characterAtIndex:1]);
    return first;
}

static NSString *QTLastCluster(NSString *text) {
    return text.length ? [text substringWithRange:[text rangeOfComposedCharacterSequenceAtIndex:text.length - 1]] : @"";
}
static NSString *QTFirstCluster(NSString *text) {
    return text.length ? [text substringWithRange:[text rangeOfComposedCharacterSequenceAtIndex:0]] : @"";
}
static BOOL QTDigit(NSString *text) {
    UTF32Char character = QTFirstScalar(text);
    return (character >= '0' && character <= '9') || (character >= 0xff10 && character <= 0xff19);
}
static BOOL QTEnglish(NSString *text) {
    UTF32Char character = QTFirstScalar(text);
    return (character >= 'a' && character <= 'z') || (character >= 'A' && character <= 'Z') ||
        (character >= 0xff41 && character <= 0xff5a) || (character >= 0xff21 && character <= 0xff3a);
}
static BOOL QTHan(NSString *text) {
    UTF32Char character = QTFirstScalar(text);
    return (character >= 0x3400 && character <= 0x4dbf) || (character >= 0x4e00 && character <= 0x9fff) ||
        (character >= 0xf900 && character <= 0xfaff) || (character >= 0x20000 && character <= 0x323af);
}
static BOOL QTNeedsSpace(NSString *left, NSString *right, QTEditingOptions options) {
    if ((options & QTEditingOptionSpaceChineseEnglish) &&
        ((QTHan(left) && QTEnglish(right)) || (QTEnglish(left) && QTHan(right)))) return YES;
    if ((options & QTEditingOptionSpaceChineseNumber) &&
        ((QTHan(left) && QTDigit(right)) || (QTDigit(left) && QTHan(right)))) return YES;
    return NO;
}

static NSString *QTSpacedText(NSString *before, NSString *insertion, NSString *after, QTEditingOptions options) {
    NSMutableString *result = [NSMutableString string];
    __block NSString *previous = QTLastCluster(before);
    [insertion enumerateSubstringsInRange:NSMakeRange(0, insertion.length)
        options:NSStringEnumerationByComposedCharacterSequences usingBlock:^(NSString *cluster, NSRange range, NSRange enclosing, BOOL *stop) {
            if (QTNeedsSpace(previous, cluster, options)) [result appendString:@" "];
            [result appendString:cluster];
            previous = cluster;
        }];
    if (QTNeedsSpace(previous, QTFirstCluster(after), options)) [result appendString:@" "];
    return result;
}

static QTEditingPlan *QTListPlan(NSString *before, NSString *selected, NSString *after, NSString *newline, BOOL documentStart) {
    if (selected.length) return nil;
    NSRange newlineRange = [before rangeOfCharacterFromSet:NSCharacterSet.newlineCharacterSet options:NSBackwardsSearch];
    if (newlineRange.location == NSNotFound && !documentStart) return nil;
    NSUInteger start = newlineRange.location == NSNotFound ? 0 : NSMaxRange(newlineRange);
    NSString *line = [before substringFromIndex:start];
    NSRegularExpression *expression = [NSRegularExpression regularExpressionWithPattern:
        @"^([ \\t]{0,16})(?:([0-9]{1,6})([.、])([ \\t]{0,8})|\\(([0-9]{1,6})\\)([ \\t]{0,8}))(.*)$" options:0 error:NULL];
    NSTextCheckingResult *match = [expression firstMatchInString:line options:0 range:NSMakeRange(0, line.length)];
    if (!match) return nil;
    NSString *(^group)(NSUInteger) = ^NSString *(NSUInteger index) {
        NSRange range = [match rangeAtIndex:index];
        return range.location == NSNotFound ? @"" : [line substringWithRange:range];
    };
    NSString *indent = group(1), *plainNumber = group(2), *separator = group(3), *plainSpace = group(4);
    NSString *parenNumber = group(5), *parenSpace = group(6), *content = group(7);
    BOOL parenthesized = parenNumber.length != 0;
    if (!parenthesized && [separator isEqualToString:@"."] && !plainSpace.length) return nil; // decimal/version, not a list
    NSString *number = parenthesized ? parenNumber : plainNumber;
    NSUInteger value = number.integerValue;
    if (value >= 999999) return nil;
    NSRange nextNewline = [after rangeOfCharacterFromSet:NSCharacterSet.newlineCharacterSet];
    NSString *remainder = nextNewline.location == NSNotFound ? after : [after substringToIndex:nextNewline.location];
    BOOL empty = ![content stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet].length &&
        ![remainder stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet].length;
    if (empty) {
        // Only remove the verified empty marker and the visible whitespace on
        // this line. Leave an existing next newline and all following text.
        return QTPlan(before, selected, after, NSMakeRange(start, line.length + remainder.length), @"", start, @"list-exit");
    }
    NSString *next = [NSString stringWithFormat:@"%0*lu", (int)number.length, (unsigned long)value + 1];
    NSString *prefix = parenthesized ? [NSString stringWithFormat:@"%@(%@)%@", indent, next, parenSpace] :
        [NSString stringWithFormat:@"%@%@%@%@", indent, next, separator, plainSpace];
    NSString *text = [newline stringByAppendingString:prefix];
    return QTPlan(before, selected, after, NSMakeRange(before.length, 0), text, before.length + text.length, @"list-continue");
}

@implementation QTEditingHelpers
+ (QTEditingPlan *)planForBefore:(NSString *)before selected:(NSString *)selected after:(NSString *)after
    insertion:(NSString *)insertion options:(QTEditingOptions)options {
    return [self planForBefore:before selected:selected after:after insertion:insertion windowStartsAtDocumentStart:NO options:options];
}

+ (QTEditingPlan *)planForBefore:(NSString *)before selected:(NSString *)selected after:(NSString *)after
    insertion:(NSString *)insertion windowStartsAtDocumentStart:(BOOL)startsAtBeginning options:(QTEditingOptions)options {
    if (!QTValidContext(before, selected, after) || !QTValidText(insertion, 4096) || !insertion.length) return nil;
    BOOL ChinesePairedQuote = (options & QTEditingOptionPairSymbols) && (options & QTEditingOptionChinesePunctuation) &&
        ([insertion isEqualToString:@"\""] || [insertion isEqualToString:@"'"]);
    insertion = QTInsertionInCharacterMode(insertion, before, selected, after, options);
    if ((options & QTEditingOptionContinueList) && ([insertion isEqualToString:@"\n"] || [insertion isEqualToString:@"\r"])) {
        QTEditingPlan *list = QTListPlan(before, selected, after, insertion, startsAtBeginning);
        if (list) return list;
    }
    if ((options & QTEditingOptionPairSymbols) && insertion.length == 1) {
        NSDictionary *pairs = QTPairs();
        if (!selected.length && [pairs.allValues containsObject:insertion] && [after hasPrefix:insertion])
            return QTPlan(before, selected, after, NSMakeRange(before.length, 0), @"", before.length + insertion.length, @"pair-skip");
        NSString *closing = pairs[insertion];
        BOOL apostropheInWord = !selected.length && [insertion isEqualToString:@"'"] &&
            (QTEnglish(QTLastCluster(before)) || QTDigit(QTLastCluster(before)));
        if (closing && !apostropheInWord) {
            BOOL boundary = !after.length || [NSCharacterSet.whitespaceAndNewlineCharacterSet characterIsMember:[after characterAtIndex:0]] ||
                [pairs.allValues containsObject:QTFirstCluster(after)] || [NSCharacterSet.punctuationCharacterSet characterIsMember:[after characterAtIndex:0]];
            if (selected.length || (boundary && ![after hasPrefix:closing])) {
                NSString *text = [[insertion stringByAppendingString:selected] stringByAppendingString:closing];
                NSUInteger caret = before.length + (selected.length ? text.length : insertion.length);
                return QTPlan(before, selected, after, NSMakeRange(before.length, selected.length), text, caret, @"pair-insert");
            }
        }
    }

    NSString *text = insertion;
    NSRange replacement = NSMakeRange(before.length, selected.length);
    NSString *remainingBefore = before;
    if (options & QTEditingOptionASCIIBetweenDigits) {
        NSDictionary *ascii = @{@"。":@".", @"．":@".", @"：":@":"};
        if (ascii[insertion] && QTDigit(QTLastCluster(before)) && QTDigit(QTFirstCluster(after))) text = ascii[insertion];
        else if (QTDigit(QTFirstCluster(insertion)) && before.length >= 2) {
            NSString *previous = QTLastCluster(before);
            NSString *mapped = ascii[previous];
            NSUInteger previousStart = before.length - previous.length;
            if (mapped && QTDigit(QTLastCluster([before substringToIndex:previousStart]))) {
                remainingBefore = [before substringToIndex:previousStart];
                replacement = NSMakeRange(previousStart, previous.length + selected.length);
                text = [mapped stringByAppendingString:insertion];
            }
        }
    }
    if (options & (QTEditingOptionSpaceChineseEnglish | QTEditingOptionSpaceChineseNumber)) text = QTSpacedText(remainingBefore, text, after, options);
    if (!ChinesePairedQuote && [text isEqualToString:insertion] && NSEqualRanges(replacement, NSMakeRange(before.length, selected.length))) return nil;
    return QTPlan(before, selected, after, replacement, text, replacement.location + text.length, @"text-spacing-or-number-punctuation");
}

+ (QTEditingPlan *)planForBackwardDeleteBefore:(NSString *)before selected:(NSString *)selected after:(NSString *)after options:(QTEditingOptions)options {
    if (!(options & QTEditingOptionPairSymbols) || !QTValidContext(before, selected, after) || selected.length || !before.length || !after.length) return nil;
    NSString *opening = QTLastCluster(before), *closing = QTPairs()[opening];
    if (!closing || ![after hasPrefix:closing]) return nil;
    NSUInteger start = before.length - opening.length;
    return QTPlan(before, selected, after, NSMakeRange(start, opening.length + closing.length), @"", start, @"pair-delete");
}

+ (QTEditingPlan *)planForSelectedChineseBefore:(NSString *)before selected:(NSString *)selected after:(NSString *)after traditional:(BOOL)traditional {
    if (!QTValidContext(before, selected, after) || !selected.length) return nil;
    // #55：按词转（OpenCC 默认 s2t / t2s）；数据缺失时退回逐字转换。
    NSString *converted = [QTChineseConverter convertText:selected toTraditional:traditional];
    if (!converted) {
        NSMutableString *fallback = [selected mutableCopy];
        if (!CFStringTransform((__bridge CFMutableStringRef)fallback, NULL, (__bridge CFStringRef)(traditional ? @"Hans-Hant" : @"Hant-Hans"), false)) return nil;
        converted = fallback;
    }
    if ([converted isEqualToString:selected]) return nil;
    return QTPlan(before, selected, after, NSMakeRange(before.length, selected.length), converted,
        before.length + converted.length, @"selected-chinese-conversion");
}
@end
