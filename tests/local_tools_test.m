#import <Foundation/Foundation.h>
#import "../src/QTLocalTools.h"

static NSArray *Candidates(NSString *input, NSString *clipboard, NSArray *phrases) {
    return [QTLocalTools candidatesForInput:input date:[NSDate dateWithTimeIntervalSince1970:1791950706]
        timeZone:[NSTimeZone timeZoneForSecondsFromGMT:8 * 3600] clipboardText:clipboard customPhrases:phrases];
}
static NSString *First(NSString *input) { return [Candidates(input, nil, @[]) firstObject][@"text"]; }

int main(void) {
    @autoreleasepool {
        NSCAssert([First(@"v1+2*3") isEqualToString:@"7"], @"multiplication precedence");
        NSCAssert([First(@"v(1+2)*3") isEqualToString:@"9"], @"parentheses");
        NSCAssert([First(@"v-2^2") isEqualToString:@"-4"], @"unary minus follows exponent");
        NSCAssert([First(@"v2^3^2") isEqualToString:@"512"], @"right associative exponent");
        NSCAssert([First(@"v2^-2") isEqualToString:@"0.25"], @"negative exponent");
        NSCAssert([First(@"v50%*200") isEqualToString:@"100"], @"percent is a postfix percentage");
        NSCAssert([First(@"vcalc0.1+0.2") isEqualToString:@"0.3"], @"bounded human formatting");
        for (NSString *bad in @[@"v1/0", @"v0/0", @"v1+", @"v2**3", @"v1;system(1)", @"v2^101",
            @"v((((((((((((((((((((1))))))))))))))))))))", @"v1.2.3", @"vnan", @"v5%2"])
            NSCAssert(!Candidates(bad, nil, @[]).count, @"invalid or oversized arithmetic rejected: %@", bad);
        NSCAssert([First(@"vr123.45") isEqualToString:@"一百二十三点四五"], @"ordinary decimal");
        NSCAssert([Candidates(@"vr123.45", nil, @[])[2][@"text"] isEqualToString:@"壹佰贰拾叁元肆角伍分"], @"currency amount");
        NSCAssert([First(@"vr10") isEqualToString:@"十"], @"leading ten");
        NSCAssert([First(@"vr100010") isEqualToString:@"十万零一十"], @"cross-group zero");
        NSCAssert([First(@"vr100000001") isEqualToString:@"一亿零一"], @"empty group");
        NSCAssert([First(@"vr100100000") isEqualToString:@"一亿零一十万"], @"low group leading zero");
        NSCAssert([First(@"vr-0.00") isEqualToString:@"零点零零"], @"negative zero normalized");
        NSCAssert([Candidates(@"vr100.01", nil, @[])[2][@"text"] isEqualToString:@"壹佰元零壹分"], @"currency zero jiao");
        NSCAssert([First(@"vr9999999999999999") containsString:@"万亿"], @"sixteen digit limit");
        for (NSString *bad in @[@"vr", @"vr1.", @"vr.5", @"vr12345678901234567", @"vr1.123456789", @"vr12a"])
            NSCAssert(!Candidates(bad, nil, @[]).count, @"invalid number rejected");
        NSCAssert(Candidates(@"v", nil, @[]).count == 4, @"V entry contains actual date/time values");
        NSCAssert([First(@"vdate") isEqualToString:@"2026-10-14"], @"injected local date");
        NSCAssert([First(@"vtime") isEqualToString:@"12:05"], @"injected local time");
        NSCAssert(Candidates(@"vsymbol", nil, @[]).count == 32, @"symbols fit bounded native pages");
        NSCAssert(Candidates(@"vface", nil, @[]).count >= 10, @"face list");
        NSString *clipboard = @"fixture\n第二行\tvalue";
        NSCAssert([Candidates(@"vclip", clipboard, @[])[0][@"text"] isEqualToString:clipboard], @"explicit clipboard preserves text");
        NSCAssert(!Candidates(@"vclip", nil, @[]).count && !Candidates(@"vcl", clipboard, @[]).count, @"clipboard only exact explicit command");
        NSCAssert(!Candidates(@"vclip", [@"x" stringByPaddingToLength:2049 withString:@"x" startingAtIndex:0], @[]).count, @"clipboard bounded");
        NSArray *phrases = @[@{@"code":@"brb", @"text":@"稍后回来", @"priority":@30},
            @{@"code":@"brb", @"text":@"马上回来", @"priority":@80},
            @{@"code":@"brba", @"text":@"稍等一下", @"priority":@1000},
            @{@"code":@"brbb", @"text":@"马上回来", @"priority":@999},
            @{@"code":@"other", @"text":@"无关", @"priority":@1}];
        NSArray *custom = Candidates(@"brb", nil, phrases);
        NSCAssert(custom.count == 3 && [custom[0][@"text"] isEqualToString:@"马上回来"] &&
            [custom[1][@"text"] isEqualToString:@"稍后回来"] && [custom[2][@"kind"] isEqualToString:@"custom_prefix"],
            @"exact before prefix, priority descending, duplicate text removed");
        NSString *wire = [QTLocalTools serializedCandidates:Candidates(@"vclip", clipboard, @[]) forInput:@"vclip"];
        NSCAssert([wire hasPrefix:@"QTL1\t76636c6970\n"] && ![wire containsString:@"fixture"] &&
            [wire componentsSeparatedByString:@"\n"].count == 3, @"wire safely encodes newline/tab, no record injection");
        NSCAssert(![QTLocalTools serializedCandidates:@[] forInput:@"v"].length, @"clear empty property");
        // #43 v 模式：日期转换、数字大写、v1–v9 符号组、判断顺序。
        for (NSString *input in @[@"v2026.11.2", @"v2026-11-2", @"v2026/11/2", @"v2026n11y2r"]) {
            NSArray *texts = [Candidates(input, nil, @[]) valueForKey:@"text"];
            NSCAssert([texts.firstObject isEqualToString:@"2026年11月2日"], @"date first: %@ -> %@", input, texts.firstObject);
            NSCAssert([texts containsObject:@"2026年11月2日 星期一"] && [texts containsObject:@"二〇二六年十一月二日"] &&
                [texts containsObject:@"2026-11-02"] && [texts containsObject:@"农历丙午年九月廿四"], @"date formats + lunar: %@", input);
            NSCAssert(![texts containsObject:@"2013"], @"date is not arithmetic: %@", input);
        }
        NSArray *monthDay = [Candidates(@"v11.2", nil, @[]) valueForKey:@"text"];
        NSCAssert([monthDay.firstObject isEqualToString:@"壹拾壹元贰角整"] && [monthDay containsObject:@"11月2日"] &&
            [monthDay containsObject:@"2026年11月2日"] &&
            [monthDay indexOfObject:@"壹拾壹元贰角整"] < [monthDay indexOfObject:@"11月2日"], @"v11.2: amount first, then this year's date");
        NSCAssert([[Candidates(@"v2026.11", nil, @[]) firstObject][@"text"] isEqualToString:@"2026年11月"], @"year-month date");
        for (NSString *bad in @[@"v2026.2.30", @"v2026.13.1", @"v2025.2.29"])
            NSCAssert(![[Candidates(bad, nil, @[]) valueForKey:@"kind"] containsObject:@"date"], @"invalid date rejected: %@", bad);
        NSCAssert([[Candidates(@"v2024.2.29", nil, @[]) firstObject][@"text"] isEqualToString:@"2024年2月29日"], @"leap day");
        NSArray *integer = [Candidates(@"v1314", nil, @[]) valueForKey:@"text"];
        NSCAssert([integer.firstObject isEqualToString:@"一千三百一十四"] && [integer containsObject:@"壹仟叁佰壹拾肆"] &&
            [integer containsObject:@"一三一四"] && [integer containsObject:@"MCCCXIV"], @"v + integer like Sogou");
        NSCAssert([First(@"v424.52") isEqualToString:@"肆佰贰拾肆元伍角贰分"], @"v + decimal: amount first");
        NSCAssert([First(@"v123") isEqualToString:@"一百二十三"], @"v123 without vr");
        NSCAssert([First(@"v0") isEqualToString:@"零"], @"v0 is a number, not a symbol group");
        NSArray *numbers = Candidates(@"v2", nil, @[]);
        NSArray *numberTexts = [numbers valueForKey:@"text"];
        NSCAssert([numberTexts[0] isEqualToString:@"①"] && [numberTexts[1] isEqualToString:@"②"] && [numberTexts[2] isEqualToString:@"③"] &&
            [numbers[0][@"comment"] hasPrefix:@"v2 数字序号"] && ![numbers[1][@"comment"] length], @"v2 numbered symbols");
        for (NSUInteger group = 1; group <= 9; ++group) {
            NSArray *symbols = Candidates([NSString stringWithFormat:@"v%lu", (unsigned long)group], nil, @[]);
            NSCAssert(symbols.count >= 40 && symbols.count <= 128, @"symbol group v%lu has %lu", (unsigned long)group, (unsigned long)symbols.count);
            NSString *wire = [QTLocalTools serializedCandidates:symbols forInput:[NSString stringWithFormat:@"v%lu", (unsigned long)group]];
            NSCAssert([wire componentsSeparatedByString:@"\n"].count == symbols.count + 2, @"whole symbol group fits the wire");
        }
        NSCAssert(Candidates(@"v9", nil, @[]).count == 76 && Candidates(@"v2", nil, @[]).count == 102, @"v9 box drawing, v2 numerals");
        NSCAssert([First(@"v1+2") isEqualToString:@"3"], @"v1+2 still calculates");
        NSCAssert([First(@"vcalc1-2") isEqualToString:@"-1"], @"vcalc1-2 calculates");
        NSCAssert([First(@"v11-2") isEqualToString:@"11月2日"], @"v11-2 is this year's date");
        printf("Local tools: arithmetic, number, date, symbols, explicit clipboard, custom phrase and wire contracts passed.\n");
    }
    return 0;
}
