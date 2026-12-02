#import "QTLocalTools.h"
#import <CoreFoundation/CoreFoundation.h>
#import <math.h>
#import <stdio.h>

NSString *const QTLocalToolsPropertyName = @"quiet_local_tools";
// #43: v1–v9 符号组最多约 110 个（v2 数字序号 102 个）。
static const NSUInteger QTToolMaximumCandidates = 128;
static const NSUInteger QTToolMaximumInput = 160;
static const NSUInteger QTToolMaximumPayload = 65536;

static BOOL QTValidPriority(id value) {
    if (![value isKindOfClass:NSNumber.class] || CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID()) return NO;
    double number = [value doubleValue];
    return isfinite(number) && floor(number) == number && number >= 0 && number <= 1000000;
}

static NSDictionary *QTToolCandidate(NSString *text, NSString *comment, NSString *kind, NSInteger priority) {
    return @{@"text": text, @"comment": comment, @"kind": kind, @"priority": @(priority)};
}

typedef struct {
    const char *source;
    NSUInteger position;
    NSUInteger length;
    NSUInteger depth;
    NSUInteger operations;
    BOOL valid;
} QTCalculator;

static void QTSkipSpace(QTCalculator *parser) {
    while (parser->position < parser->length && parser->source[parser->position] == ' ') ++parser->position;
}

static double QTExpression(QTCalculator *parser);
static double QTUnary(QTCalculator *parser);

static BOOL QTEnter(QTCalculator *parser) {
    if (++parser->depth > 16) { parser->valid = NO; return NO; }
    return YES;
}

static double QTCheckedResult(QTCalculator *parser, double value) {
    if (!isfinite(value) || fabs(value) > 1e100 || ++parser->operations > 128) parser->valid = NO;
    return value;
}

static double QTPrimary(QTCalculator *parser) {
    if (!QTEnter(parser)) return 0;
    QTSkipSpace(parser);
    double value = 0;
    if (parser->position < parser->length && parser->source[parser->position] == '(') {
        ++parser->position;
        value = QTExpression(parser);
        QTSkipSpace(parser);
        if (parser->position >= parser->length || parser->source[parser->position] != ')') parser->valid = NO;
        else ++parser->position;
    } else {
        BOOL digit = NO;
        while (parser->position < parser->length && parser->source[parser->position] >= '0' && parser->source[parser->position] <= '9') {
            digit = YES;
            value = value * 10 + parser->source[parser->position++] - '0';
        }
        if (parser->position < parser->length && parser->source[parser->position] == '.') {
            ++parser->position;
            double scale = 0.1;
            while (parser->position < parser->length && parser->source[parser->position] >= '0' && parser->source[parser->position] <= '9') {
                digit = YES;
                value += (parser->source[parser->position++] - '0') * scale;
                scale *= 0.1;
            }
        }
        if (!digit) parser->valid = NO;
    }
    QTSkipSpace(parser);
    if (parser->position < parser->length && parser->source[parser->position] == '%') {
        ++parser->position;
        value /= 100.0;
    }
    --parser->depth;
    return QTCheckedResult(parser, value);
}

static double QTPower(QTCalculator *parser) {
    double value = QTPrimary(parser);
    QTSkipSpace(parser);
    if (parser->valid && parser->position < parser->length && parser->source[parser->position] == '^') {
        ++parser->position;
        double exponent = QTUnary(parser); // right-associative; also accepts 2^-2
        if (fabs(exponent) > 100) parser->valid = NO;
        else value = QTCheckedResult(parser, pow(value, exponent));
    }
    return value;
}

static double QTUnary(QTCalculator *parser) {
    if (!QTEnter(parser)) return 0;
    QTSkipSpace(parser);
    double value;
    if (parser->position < parser->length && (parser->source[parser->position] == '+' || parser->source[parser->position] == '-')) {
        char sign = parser->source[parser->position++];
        value = QTUnary(parser);
        if (sign == '-') value = -value;
    } else value = QTPower(parser);
    --parser->depth;
    return value;
}

static double QTProduct(QTCalculator *parser) {
    double value = QTUnary(parser);
    while (parser->valid) {
        QTSkipSpace(parser);
        if (parser->position >= parser->length) break;
        char operation = parser->source[parser->position];
        if (operation != '*' && operation != '/') break;
        ++parser->position;
        double right = QTUnary(parser);
        if (operation == '/' && right == 0) { parser->valid = NO; break; }
        value = QTCheckedResult(parser, operation == '*' ? value * right : value / right);
    }
    return value;
}

static double QTExpression(QTCalculator *parser) {
    double value = QTProduct(parser);
    while (parser->valid) {
        QTSkipSpace(parser);
        if (parser->position >= parser->length) break;
        char operation = parser->source[parser->position];
        if (operation != '+' && operation != '-') break;
        ++parser->position;
        double right = QTProduct(parser);
        value = QTCheckedResult(parser, operation == '+' ? value + right : value - right);
    }
    return value;
}

static NSString *QTCalculate(NSString *expression) {
    NSData *ascii = [expression dataUsingEncoding:NSASCIIStringEncoding allowLossyConversion:NO];
    if (!ascii.length || ascii.length > 128) return nil;
    QTCalculator parser = {.source = ascii.bytes, .position = 0, .length = ascii.length,
        .depth = 0, .operations = 0, .valid = YES};
    double value = QTExpression(&parser);
    QTSkipSpace(&parser);
    if (!parser.valid || parser.position != parser.length || !isfinite(value)) return nil;
    if (value == 0) value = 0; // Suppress a negative zero display.
    NSNumberFormatter *formatter = [NSNumberFormatter new];
    formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    formatter.numberStyle = NSNumberFormatterDecimalStyle;
    formatter.usesGroupingSeparator = NO;
    formatter.usesSignificantDigits = YES;
    formatter.maximumSignificantDigits = 12;
    formatter.minimumSignificantDigits = 1;
    if (fabs(value) >= 1e15 || (value != 0 && fabs(value) < 1e-9)) formatter.numberStyle = NSNumberFormatterScientificStyle;
    return [formatter stringFromNumber:@(value)];
}

static NSString *QTChineseGroup(NSUInteger value, BOOL financial) {
    NSArray *digits = financial ? @[@"零", @"壹", @"贰", @"叁", @"肆", @"伍", @"陆", @"柒", @"捌", @"玖"] :
        @[@"零", @"一", @"二", @"三", @"四", @"五", @"六", @"七", @"八", @"九"];
    NSArray *units = financial ? @[@"", @"拾", @"佰", @"仟"] : @[@"", @"十", @"百", @"千"];
    NSMutableString *result = [NSMutableString string];
    BOOL zero = NO;
    NSUInteger powers[] = {1, 10, 100, 1000};
    for (NSInteger index = 3; index >= 0; --index) {
        NSUInteger digit = (value / powers[index]) % 10;
        if (!digit) { if (result.length) zero = YES; continue; }
        if (zero) { [result appendString:@"零"]; zero = NO; }
        [result appendString:digits[digit]];
        [result appendString:units[index]];
    }
    return result;
}

static NSString *QTChineseInteger(NSString *integer, BOOL financial) {
    NSMutableArray<NSNumber *> *groups = [NSMutableArray array];
    NSUInteger end = integer.length;
    while (end) {
        NSUInteger start = end > 4 ? end - 4 : 0;
        [groups addObject:@([[integer substringWithRange:NSMakeRange(start, end - start)] integerValue])];
        end = start;
    }
    NSArray *units = @[@"", @"万", @"亿", @"万亿"];
    NSMutableString *result = [NSMutableString string];
    BOOL zero = NO;
    for (NSInteger index = (NSInteger)groups.count - 1; index >= 0; --index) {
        NSUInteger group = groups[index].unsignedIntegerValue;
        if (!group) { if (result.length) zero = YES; continue; }
        if (result.length && (zero || group < 1000)) [result appendString:@"零"];
        zero = NO;
        NSString *part = QTChineseGroup(group, financial);
        if (!financial && !result.length && [part hasPrefix:@"一十"]) part = [part substringFromIndex:1];
        [result appendString:part];
        [result appendString:units[index]];
    }
    return result.length ? result : @"零";
}

static NSArray *QTNumberCandidates(NSString *number) {
    if (!number.length || number.length > 27) return @[];
    BOOL negative = [number hasPrefix:@"-"];
    if (negative || [number hasPrefix:@"+"]) number = [number substringFromIndex:1];
    NSArray<NSString *> *parts = [number componentsSeparatedByString:@"."];
    if (parts.count > 2 || !parts.firstObject.length || parts.firstObject.length > 16) return @[];
    NSString *integer = parts.firstObject;
    NSString *fraction = parts.count == 2 ? parts[1] : @"";
    if ((parts.count == 2 && !fraction.length) || fraction.length > 8) return @[];
    NSCharacterSet *nonDigits = [NSCharacterSet characterSetWithCharactersInString:@"0123456789"].invertedSet;
    if ([integer rangeOfCharacterFromSet:nonDigits].location != NSNotFound ||
        [fraction rangeOfCharacterFromSet:nonDigits].location != NSNotFound) return @[];
    while (integer.length > 1 && [integer hasPrefix:@"0"]) integer = [integer substringFromIndex:1];
    NSString *allDigits = [integer stringByAppendingString:fraction];
    BOOL nonzero = [allDigits rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"123456789"]].location != NSNotFound;
    NSString *prefix = negative && nonzero ? @"负" : @"";
    NSMutableArray *result = [NSMutableArray array];
    for (NSUInteger style = 0; style < 2; ++style) {
        NSArray *digits = style ? @[@"零", @"壹", @"贰", @"叁", @"肆", @"伍", @"陆", @"柒", @"捌", @"玖"] :
            @[@"零", @"一", @"二", @"三", @"四", @"五", @"六", @"七", @"八", @"九"];
        NSMutableString *text = [NSMutableString stringWithFormat:@"%@%@", prefix, QTChineseInteger(integer, style == 1)];
        if (fraction.length) {
            [text appendString:@"点"];
            for (NSUInteger index = 0; index < fraction.length; ++index) [text appendString:digits[[fraction characterAtIndex:index] - '0']];
        }
        [result addObject:QTToolCandidate(text, style ? @"中文大写数字" : @"中文数字", @"number", 0)];
    }
    if (fraction.length <= 2) {
        NSArray *digits = @[@"零", @"壹", @"贰", @"叁", @"肆", @"伍", @"陆", @"柒", @"捌", @"玖"];
        NSUInteger jiao = fraction.length ? [fraction characterAtIndex:0] - '0' : 0;
        NSUInteger fen = fraction.length > 1 ? [fraction characterAtIndex:1] - '0' : 0;
        NSMutableString *money = [NSMutableString stringWithFormat:@"%@%@元", prefix, QTChineseInteger(integer, YES)];
        if (jiao) [money appendFormat:@"%@角", digits[jiao]];
        else if (fen && ![integer isEqualToString:@"0"]) [money appendString:@"零"];
        if (fen) [money appendFormat:@"%@分", digits[fen]];
        else [money appendString:@"整"];
        [result addObject:QTToolCandidate(money, @"人民币大写金额", @"number", 0)];
    }
    return result;
}

static NSString *QTDateString(NSDate *date, NSTimeZone *timeZone, NSString *format) {
    NSDateFormatter *formatter = [NSDateFormatter new];
    formatter.calendar = [[NSCalendar alloc] initWithCalendarIdentifier:NSCalendarIdentifierGregorian];
    formatter.locale = [NSLocale localeWithLocaleIdentifier:@"zh_CN"];
    formatter.timeZone = timeZone;
    formatter.dateFormat = format;
    return [formatter stringFromDate:date];
}

static NSArray *QTDateCandidates(NSString *input, NSDate *date, NSTimeZone *timeZone) {
    NSArray<NSString *> *formats;
    if ([input isEqualToString:@"vdate"]) formats = @[@"yyyy-MM-dd", @"yyyy年M月d日", @"yyyy/MM/dd", @"yyyyMMdd", @"M月d日", @"EEEE"];
    else if ([input isEqualToString:@"vtime"]) formats = @[@"HH:mm", @"HH:mm:ss", @"H时m分"];
    else if ([input isEqualToString:@"vnow"]) formats = @[@"yyyy-MM-dd HH:mm:ss", @"yyyy年M月d日 HH:mm", @"yyyy-MM-dd'T'HH:mm:ssXXX"];
    else if ([input isEqualToString:@"vweek"]) formats = @[@"EEEE", @"yyyy年M月d日 EEEE"];
    else formats = @[@"yyyy-MM-dd", @"yyyy年M月d日", @"HH:mm", @"EEEE"];
    NSMutableArray *result = [NSMutableArray array];
    for (NSString *format in formats) [result addObject:QTToolCandidate(QTDateString(date, timeZone, format),
        [input isEqualToString:@"v"] ? @"本地日期/时间 · vdate / vtime" : @"本地日期/时间", @"date", 0)];
    return result;
}

static NSArray *QTListCandidates(NSArray<NSString *> *texts, NSString *comment, NSString *kind) {
    NSMutableArray *result = [NSMutableArray array];
    for (NSString *text in texts) [result addObject:QTToolCandidate(text, comment, kind, 0)];
    return result;
}

static NSArray *QTCustomCandidates(NSString *input, NSArray *phrases) {
    if (!input.length || input.length > 32 || ![phrases isKindOfClass:NSArray.class]) return @[];
    NSCharacterSet *characters = [NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyz0123456789"];
    if ([input rangeOfCharacterFromSet:characters.invertedSet].location != NSNotFound) return @[];
    NSMutableArray *matches = [NSMutableArray array];
    NSUInteger examined = 0;
    for (id phrase in phrases) {
        if (++examined > 10000) break;
        if (![phrase isKindOfClass:NSDictionary.class]) continue;
        id code = phrase[@"code"], text = phrase[@"text"], priority = phrase[@"priority"];
        if (![code isKindOfClass:NSString.class] || ![text isKindOfClass:NSString.class] ||
            !QTValidPriority(priority) || ![code hasPrefix:input] || ![text length] ||
            [code length] > 32 || [text length] > 128 ||
            [code rangeOfCharacterFromSet:characters.invertedSet].location != NSNotFound ||
            [text rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound ||
            [text rangeOfCharacterFromSet:NSCharacterSet.newlineCharacterSet].location != NSNotFound) continue;
        BOOL exact = [code isEqualToString:input];
        [matches addObject:@{@"code": code, @"candidate": QTToolCandidate(text,
            exact ? @"自定义短语" : [@"短语编码：" stringByAppendingString:code],
            exact ? @"custom_exact" : @"custom_prefix", [priority integerValue]), @"exact": @(exact), @"index": @(examined)}];
    }
    [matches sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        if ([a[@"exact"] boolValue] != [b[@"exact"] boolValue]) return [a[@"exact"] boolValue] ? NSOrderedAscending : NSOrderedDescending;
        NSInteger left = [a[@"candidate"][@"priority"] integerValue], right = [b[@"candidate"][@"priority"] integerValue];
        if (left != right) return left > right ? NSOrderedAscending : NSOrderedDescending;
        NSComparisonResult codeOrder = [a[@"code"] compare:b[@"code"] options:NSLiteralSearch];
        if (codeOrder != NSOrderedSame) return codeOrder;
        return [a[@"index"] compare:b[@"index"]];
    }];
    NSMutableArray *result = [NSMutableArray array];
    NSMutableSet *seen = [NSMutableSet set];
    for (NSDictionary *match in matches) {
        NSDictionary *candidate = match[@"candidate"];
        if ([seen containsObject:candidate[@"text"]]) continue;
        [seen addObject:candidate[@"text"]];
        [result addObject:candidate];
        if (result.count == QTToolMaximumCandidates) break;
    }
    return result;
}

// ---------------------------------------------------------------- #43 v 模式
// v1–v9 符号组（按 Unicode 自编，分组参照搜狗：标点、数字序号、数学单位、平假名、片假名、
// 希腊 / 拉丁、俄文、拼音 / 注音、制表符）。第一个候选的注释写组名，其余不带注释，横条放得下更多。
static NSArray<NSString *> *QTCharacters(NSString *text) {
    NSMutableArray *result = [NSMutableArray array];
    [text enumerateSubstringsInRange:NSMakeRange(0, text.length) options:NSStringEnumerationByComposedCharacterSequences
                          usingBlock:^(NSString *item, NSRange range, NSRange enclosing, BOOL *stop) {
        if (![item isEqualToString:@" "]) [result addObject:item];
    }];
    return result;
}

static void QTAppendRange(NSMutableArray *list, UTF32Char first, UTF32Char last, NSSet<NSNumber *> *skip) {
    for (UTF32Char code = first; code <= last; ++code) {
        if ([skip containsObject:@(code)]) continue;
        UTF32Char little = NSSwapHostIntToLittle(code);
        NSString *text = [[NSString alloc] initWithBytes:&little length:4 encoding:NSUTF32LittleEndianStringEncoding];
        if (text) [list addObject:text];
    }
}

static NSArray *QTSymbolGroup(NSUInteger group) {
    NSMutableArray<NSString *> *items = [NSMutableArray array];
    NSString *name = @"";
    switch (group) {
        case 1:
            name = @"v1 标点";
            [items addObjectsFromArray:QTCharacters(@"，。、；：？！…—·ˉˇ¨‘’“”〃々～‖∶＂＇｀｜〔〕〈〉《》「」『』〖〗【】（）［］｛｝．﹏＿")];
            [items insertObject:@"……" atIndex:7];
            [items insertObject:@"——" atIndex:8];
            break;
        case 2:
            name = @"v2 数字序号";
            QTAppendRange(items, 0x2460, 0x2473, nil); // ①–⑳
            QTAppendRange(items, 0x2474, 0x2487, nil); // ⑴–⒇
            QTAppendRange(items, 0x2488, 0x249B, nil); // ⒈–⒛
            QTAppendRange(items, 0x3220, 0x3229, nil); // ㈠–㈩
            QTAppendRange(items, 0x2160, 0x216B, nil); // Ⅰ–Ⅻ
            QTAppendRange(items, 0x2170, 0x2179, nil); // ⅰ–ⅹ
            QTAppendRange(items, 0x2776, 0x277F, nil); // ❶–❿
            break;
        case 3:
            name = @"v3 数学 / 单位";
            [items addObjectsFromArray:QTCharacters(@"＋－×÷±∶∧∨∑∏∪∩∈∷√⊥∥∠⌒⊙∫∮≡≌≈∽∝≠≮≯≤≥∞∵∴♂♀°′″℃℉％‰＄￥￡￠¤§№㎎㎏㎜㎝㎞㎡㏄㏎㏑㏒㏕")];
            break;
        case 4:
            name = @"v4 平假名";
            QTAppendRange(items, 0x3041, 0x3096, nil);
            break;
        case 5:
            name = @"v5 片假名";
            QTAppendRange(items, 0x30A1, 0x30F6, nil);
            [items addObject:@"ー"];
            break;
        case 6:
            name = @"v6 希腊 / 拉丁";
            QTAppendRange(items, 0x0391, 0x03A9, [NSSet setWithObject:@0x03A2]); // Α–Ω
            QTAppendRange(items, 0x03B1, 0x03C9, [NSSet setWithObject:@0x03C2]); // α–ω
            [items addObjectsFromArray:QTCharacters(@"ÀÁÂÃÄÅÆÇÈÉÊËÌÍÎÏÑÒÓÔÕÖØÙÚÛÜÝßàáâãäåæçèéêëìíîïñòóôõöøùúûüýÿ")];
            break;
        case 7:
            name = @"v7 俄文";
            QTAppendRange(items, 0x0410, 0x0415, nil);
            [items addObject:@"Ё"];
            QTAppendRange(items, 0x0416, 0x042F, nil);
            QTAppendRange(items, 0x0430, 0x0435, nil);
            [items addObject:@"ё"];
            QTAppendRange(items, 0x0436, 0x044F, nil);
            break;
        case 8:
            name = @"v8 拼音 / 注音";
            [items addObjectsFromArray:QTCharacters(@"āáǎàōóǒòēéěèīíǐìūúǔùǖǘǚǜüê")];
            QTAppendRange(items, 0x3105, 0x3129, nil); // ㄅ–ㄩ
            [items addObjectsFromArray:QTCharacters(@"ˉˊˇˋ˙")];
            break;
        case 9:
            name = @"v9 制表符";
            QTAppendRange(items, 0x2500, 0x254B, nil); // GB2312 的 76 个制表符
            break;
    }
    NSMutableArray *result = [NSMutableArray array];
    for (NSString *text in items)
        [result addObject:QTToolCandidate(text, result.count ? @"" : [name stringByAppendingString:@" · = 翻页"], @"symbol", 0)];
    return result;
}

// 日期：v2026.11.2、v2026-11-2、v2026/11/2、v2026n11y2r；v2026.11（年月）；v11.2（月日，今年）。
typedef NS_ENUM(NSInteger, QTDateKind) { QTDateNone, QTDateFull, QTDateYearMonth, QTDateMonthDay };

static NSArray<NSString *> *QTMatch(NSString *pattern, NSString *text) {
    NSRegularExpression *expression = [NSRegularExpression regularExpressionWithPattern:pattern options:0 error:NULL];
    NSTextCheckingResult *match = [expression firstMatchInString:text options:0 range:NSMakeRange(0, text.length)];
    if (!match) return nil;
    NSMutableArray *groups = [NSMutableArray array];
    for (NSUInteger index = 1; index < match.numberOfRanges; ++index) {
        NSRange range = [match rangeAtIndex:index];
        [groups addObject:range.location == NSNotFound ? @"" : [text substringWithRange:range]];
    }
    return groups;
}

static QTDateKind QTParseDate(NSString *body, NSInteger *year, NSInteger *month, NSInteger *day) {
    NSArray<NSString *> *groups;
    QTDateKind kind = QTDateNone;
    if ((groups = QTMatch(@"^([0-9]{4})([./-])([0-9]{1,2})\\2([0-9]{1,2})$", body))) {
        kind = QTDateFull; *year = groups[0].integerValue; *month = groups[2].integerValue; *day = groups[3].integerValue;
    } else if ((groups = QTMatch(@"^([0-9]{4})n([0-9]{1,2})y([0-9]{1,2})r?$", body))) {
        kind = QTDateFull; *year = groups[0].integerValue; *month = groups[1].integerValue; *day = groups[2].integerValue;
    } else if ((groups = QTMatch(@"^([0-9]{4})(?:[./-]|n)([0-9]{1,2})y?$", body))) {
        kind = QTDateYearMonth; *year = groups[0].integerValue; *month = groups[1].integerValue; *day = 1;
    } else if ((groups = QTMatch(@"^([0-9]{1,2})(?:[./-]|y)([0-9]{1,2})r?$", body))) {
        kind = QTDateMonthDay; *month = groups[0].integerValue; *day = groups[1].integerValue;
    }
    if (kind == QTDateNone) return kind;
    if (kind != QTDateMonthDay && (*year < 1000 || *year > 9999)) return QTDateNone;
    if (*month < 1 || *month > 12 || *day < 1) return QTDateNone;
    return kind;
}

static NSString *QTChineseSmall(NSInteger value) { // 1–31
    NSArray *digits = @[@"〇", @"一", @"二", @"三", @"四", @"五", @"六", @"七", @"八", @"九"];
    if (value < 10) return digits[value];
    NSString *tens = value / 10 == 1 ? @"十" : [digits[value / 10] stringByAppendingString:@"十"];
    return value % 10 ? [tens stringByAppendingString:digits[value % 10]] : tens;
}

static NSString *QTChineseYear(NSInteger year) {
    NSArray *digits = @[@"〇", @"一", @"二", @"三", @"四", @"五", @"六", @"七", @"八", @"九"];
    NSMutableString *result = [NSMutableString string];
    for (NSString *digit in QTCharacters([NSString stringWithFormat:@"%ld", (long)year]))
        [result appendString:digits[digit.integerValue]];
    return result;
}

static NSString *QTLunarString(NSDate *date, NSTimeZone *timeZone) {
    NSCalendar *chinese = [[NSCalendar alloc] initWithCalendarIdentifier:NSCalendarIdentifierChinese];
    chinese.timeZone = timeZone;
    NSDateComponents *lunar = [chinese components:NSCalendarUnitYear | NSCalendarUnitMonth | NSCalendarUnitDay fromDate:date];
    if (lunar.year < 1 || lunar.month < 1 || lunar.month > 12 || lunar.day < 1 || lunar.day > 30) return nil;
    NSArray *stems = @[@"甲", @"乙", @"丙", @"丁", @"戊", @"己", @"庚", @"辛", @"壬", @"癸"];
    NSArray *branches = @[@"子", @"丑", @"寅", @"卯", @"辰", @"巳", @"午", @"未", @"申", @"酉", @"戌", @"亥"];
    NSArray *months = @[@"正", @"二", @"三", @"四", @"五", @"六", @"七", @"八", @"九", @"十", @"冬", @"腊"];
    NSArray *days = @[@"初一", @"初二", @"初三", @"初四", @"初五", @"初六", @"初七", @"初八", @"初九", @"初十",
        @"十一", @"十二", @"十三", @"十四", @"十五", @"十六", @"十七", @"十八", @"十九", @"二十",
        @"廿一", @"廿二", @"廿三", @"廿四", @"廿五", @"廿六", @"廿七", @"廿八", @"廿九", @"三十"];
    NSInteger cycle = (lunar.year - 1) % 60;
    return [NSString stringWithFormat:@"农历%@%@年%@%@月%@", stems[cycle % 10], branches[cycle % 12],
        lunar.isLeapMonth ? @"闰" : @"", months[lunar.month - 1], days[lunar.day - 1]];
}

static NSArray *QTDateConversion(QTDateKind kind, NSInteger year, NSInteger month, NSInteger day,
                                 NSDate *now, NSTimeZone *timeZone) {
    NSCalendar *gregorian = [[NSCalendar alloc] initWithCalendarIdentifier:NSCalendarIdentifierGregorian];
    gregorian.timeZone = timeZone;
    if (kind == QTDateMonthDay) year = [gregorian component:NSCalendarUnitYear fromDate:now];
    NSDateComponents *components = [NSDateComponents new];
    components.year = year; components.month = month; components.day = 1; components.hour = 12;
    NSDate *first = [gregorian dateFromComponents:components];
    if (!first) return @[];
    NSRange days = [gregorian rangeOfUnit:NSCalendarUnitDay inUnit:NSCalendarUnitMonth forDate:first];
    if (day > (NSInteger)days.length) return @[];
    components.day = day;
    NSDate *date = [gregorian dateFromComponents:components];
    NSArray *weekdays = @[@"星期日", @"星期一", @"星期二", @"星期三", @"星期四", @"星期五", @"星期六"];
    NSString *weekday = weekdays[[gregorian component:NSCalendarUnitWeekday fromDate:date] - 1];
    NSString *comment = @"日期转换";
    NSMutableArray *texts = [NSMutableArray array];
    if (kind == QTDateYearMonth) {
        [texts addObject:[NSString stringWithFormat:@"%ld年%ld月", (long)year, (long)month]];
        [texts addObject:[NSString stringWithFormat:@"%@年%@月", QTChineseYear(year), QTChineseSmall(month)]];
        [texts addObject:[NSString stringWithFormat:@"%04ld-%02ld", (long)year, (long)month]];
        [texts addObject:[NSString stringWithFormat:@"%04ld/%02ld", (long)year, (long)month]];
    } else {
        NSString *full = [NSString stringWithFormat:@"%ld年%ld月%ld日", (long)year, (long)month, (long)day];
        NSString *monthDay = [NSString stringWithFormat:@"%ld月%ld日", (long)month, (long)day];
        if (kind == QTDateMonthDay) [texts addObject:monthDay];
        [texts addObject:full];
        [texts addObject:[NSString stringWithFormat:@"%@ %@", full, weekday]];
        [texts addObject:[NSString stringWithFormat:@"%@年%@月%@日", QTChineseYear(year), QTChineseSmall(month), QTChineseSmall(day)]];
        [texts addObject:[NSString stringWithFormat:@"%04ld-%02ld-%02ld", (long)year, (long)month, (long)day]];
        [texts addObject:[NSString stringWithFormat:@"%04ld/%02ld/%02ld", (long)year, (long)month, (long)day]];
        [texts addObject:[NSString stringWithFormat:@"%04ld.%02ld.%02ld", (long)year, (long)month, (long)day]];
        if (kind == QTDateFull) [texts addObject:monthDay];
    }
    NSMutableArray *result = [NSMutableArray array];
    for (NSString *text in texts) [result addObject:QTToolCandidate(text, comment, @"date", 0)];
    NSString *lunar = kind == QTDateYearMonth ? nil : QTLunarString(date, timeZone);
    if (lunar) [result addObject:QTToolCandidate(lunar, @"农历", @"date", 0)];
    return result;
}

// v + 纯数字 / 小数：和搜狗一样直接给中文数字、大写；小数时金额大写排第一。
static NSString *QTRoman(NSUInteger value) {
    if (value < 1 || value > 3999) return nil;
    NSArray *numerals = @[@"M", @"CM", @"D", @"CD", @"C", @"XC", @"L", @"XL", @"X", @"IX", @"V", @"IV", @"I"];
    NSUInteger values[] = {1000, 900, 500, 400, 100, 90, 50, 40, 10, 9, 5, 4, 1};
    NSMutableString *result = [NSMutableString string];
    for (NSUInteger index = 0; index < numerals.count; ++index)
        while (value >= values[index]) { [result appendString:numerals[index]]; value -= values[index]; }
    return result;
}

static NSArray *QTPlainNumberCandidates(NSString *number) {
    NSArray *base = QTNumberCandidates(number);
    if (base.count < 2) return base;
    if ([number containsString:@"."]) {
        if (base.count < 3) return base;
        return @[base[2], base[0], base[1]];
    }
    NSMutableArray *result = [NSMutableArray arrayWithArray:base];
    NSArray *small = @[@"〇", @"一", @"二", @"三", @"四", @"五", @"六", @"七", @"八", @"九"];
    NSArray *large = @[@"零", @"壹", @"贰", @"叁", @"肆", @"伍", @"陆", @"柒", @"捌", @"玖"];
    if (number.length > 1) {
        NSMutableString *lower = [NSMutableString string], *upper = [NSMutableString string];
        for (NSString *digit in QTCharacters(number)) {
            [lower appendString:small[digit.integerValue]];
            [upper appendString:large[digit.integerValue]];
        }
        [result addObject:QTToolCandidate(lower, @"逐位中文数字", @"number", 0)];
        [result addObject:QTToolCandidate(upper, @"逐位大写数字", @"number", 0)];
    }
    NSString *roman = number.length <= 4 ? QTRoman((NSUInteger)number.integerValue) : nil;
    if (roman) [result addObject:QTToolCandidate(roman, @"罗马数字", @"number", 0)];
    return result;
}

static NSArray *QTVModeCandidates(NSString *body, NSDate *date, NSTimeZone *timeZone) {
    if (body.length == 1 && [body characterAtIndex:0] >= '1' && [body characterAtIndex:0] <= '9')
        return QTSymbolGroup((NSUInteger)([body characterAtIndex:0] - '0'));
    NSInteger year = 0, month = 0, day = 0;
    QTDateKind kind = QTParseDate(body, &year, &month, &day);
    NSArray *dates = kind == QTDateNone ? @[] : QTDateConversion(kind, year, month, day, date, timeZone);
    BOOL numeric = QTMatch(@"^[0-9]{1,16}(\\.[0-9]{1,8})?$", body) != nil;
    NSArray *numbers = numeric ? QTPlainNumberCandidates(body) : @[];
    // 带四位年份的日期排第一；v11.2 这种先金额大写、后日期（今年）。
    if (dates.count && kind != QTDateMonthDay) return [dates arrayByAddingObjectsFromArray:numbers];
    if (dates.count) return [numbers arrayByAddingObjectsFromArray:dates];
    return numbers.count ? numbers : nil;
}

static NSString *QTHexString(NSString *text) {
    NSData *data = [text dataUsingEncoding:NSUTF8StringEncoding];
    if (!data) return nil;
    const unsigned char *bytes = data.bytes;
    NSMutableString *result = [NSMutableString stringWithCapacity:data.length * 2];
    for (NSUInteger index = 0; index < data.length; ++index) [result appendFormat:@"%02x", bytes[index]];
    return result;
}

@implementation QTLocalTools
+ (NSArray<NSDictionary<NSString *, id> *> *)candidatesForInput:(NSString *)input date:(NSDate *)date
    timeZone:(NSTimeZone *)timeZone clipboardText:(NSString *)clipboardText customPhrases:(NSArray<NSDictionary<NSString *,id> *> *)customPhrases {
    if (![input isKindOfClass:NSString.class] || !input.length || input.length > QTToolMaximumInput ||
        ![date isKindOfClass:NSDate.class] || ![timeZone isKindOfClass:NSTimeZone.class]) return @[];
    NSMutableArray *result = [NSMutableArray arrayWithArray:QTCustomCandidates(input, customPhrases)];
    NSArray *tools = @[];
    if ([@[@"v", @"vdate", @"vtime", @"vnow", @"vweek"] containsObject:input]) tools = QTDateCandidates(input, date, timeZone);
    else if ([input hasPrefix:@"vr"]) tools = QTNumberCandidates([input substringFromIndex:2]);
    else if ([input isEqualToString:@"vsymbol"]) tools = QTListCandidates(@[@"✓", @"✗", @"√", @"×", @"→", @"←", @"↑", @"↓", @"↔", @"⇒", @"∞", @"≈", @"≠", @"≤", @"≥", @"±", @"÷", @"℃", @"℉", @"°", @"‰", @"©", @"®", @"™", @"★", @"☆", @"●", @"○", @"■", @"□", @"◆", @"◇"], @"常用符号", @"symbol");
    else if ([input isEqualToString:@"vface"]) tools = QTListCandidates(@[@"^_^", @"(•̀ᴗ•́)و", @"(๑•̀ㅂ•́)و✧", @"(｡･ω･｡)", @"(≧▽≦)", @"(づ｡◕‿‿◕｡)づ", @"(ง •̀_•́)ง", @"(╥﹏╥)", @"(；一_一)", @"(￣▽￣)", @"(・∀・)", @"¯\\_(ツ)_/¯"], @"颜文字", @"face");
    else if ([input isEqualToString:@"vclip"]) {
        if ([clipboardText isKindOfClass:NSString.class] && clipboardText.length && clipboardText.length <= 2048 &&
            [clipboardText rangeOfString:[NSString stringWithCharacters:(unichar[]){0} length:1]].location == NSNotFound)
            tools = @[QTToolCandidate(clipboardText, @"剪贴板（本次读取，不记入词库）", @"clipboard", 0)];
    } else if ([input hasPrefix:@"v"]) {
        // #43 判断顺序：固定命令（上面）→ v1–v9 符号组 → 日期 → 纯数字 / 小数 → 最后才当算式。
        // vcalc 前缀永远是算式（v1 之后的 - 是翻页，要算 1-2 打 vcalc1-2）。
        NSArray *converted = [input hasPrefix:@"vcalc"] ? nil : QTVModeCandidates([input substringFromIndex:1], date, timeZone);
        NSString *expression = [input hasPrefix:@"vcalc"] ? [input substringFromIndex:5] : [input substringFromIndex:1];
        NSString *answer = converted ? nil : QTCalculate(expression);
        if (converted) tools = converted;
        if (answer) tools = @[QTToolCandidate(answer, @"计算结果 · 最多 12 位有效数字", @"calculator", 0),
            QTToolCandidate([NSString stringWithFormat:@"%@=%@", expression, answer], @"算式与结果", @"calculator", 0)];
    }
    NSMutableSet *texts = [NSMutableSet set];
    for (NSDictionary *candidate in result) [texts addObject:candidate[@"text"]];
    for (NSDictionary *candidate in tools) {
        if (result.count >= QTToolMaximumCandidates) break;
        if (![texts containsObject:candidate[@"text"]]) { [result addObject:candidate]; [texts addObject:candidate[@"text"]]; }
    }
    return [result copy];
}

+ (NSString *)serializedCandidates:(NSArray<NSDictionary<NSString *,id> *> *)candidates forInput:(NSString *)input {
    if (![candidates isKindOfClass:NSArray.class] || !candidates.count || ![input isKindOfClass:NSString.class] ||
        input.length > QTToolMaximumInput || !input.length) return @"";
    NSString *encodedInput = QTHexString(input);
    if (!encodedInput) return @"";
    NSMutableString *payload = [NSMutableString stringWithFormat:@"QTL1\t%@\n", encodedInput];
    NSSet *kinds = [NSSet setWithArray:@[@"date", @"number", @"symbol", @"face", @"clipboard", @"calculator", @"custom_exact", @"custom_prefix"]];
    NSUInteger count = 0;
    for (id candidate in candidates) {
        if (![candidate isKindOfClass:NSDictionary.class]) continue;
        id text = candidate[@"text"], comment = candidate[@"comment"], kind = candidate[@"kind"], priority = candidate[@"priority"];
        if (![text isKindOfClass:NSString.class] || ![comment isKindOfClass:NSString.class] ||
            ![kind isKindOfClass:NSString.class] || ![kinds containsObject:kind] || !QTValidPriority(priority) ||
            ![text length] || [text length] > 2048 || [comment length] > 128) continue;
        NSString *encodedText = QTHexString(text), *encodedComment = QTHexString(comment);
        if (!encodedText || !encodedComment) continue;
        NSString *line = [NSString stringWithFormat:@"%@\t%ld\t%@\t%@\n", kind, (long)[priority integerValue], encodedText, encodedComment];
        if (payload.length + line.length > QTToolMaximumPayload) break;
        [payload appendString:line];
        if (++count == QTToolMaximumCandidates) break;
    }
    return count ? payload : @"";
}
@end
