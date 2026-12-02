#import <Foundation/Foundation.h>
#import "../src/QTEditingHelpers.h"

static NSString *Apply(NSString *before, NSString *selected, NSString *after, QTEditingPlan *plan) {
    NSCAssert(plan != nil, @"Expected a plan");
    NSString *window = [[before stringByAppendingString:selected] stringByAppendingString:after];
    NSCAssert(NSMaxRange(plan.replacementRange) <= window.length, @"Bounded replacement");
    NSString *result = [window stringByReplacingCharactersInRange:plan.replacementRange withString:plan.text];
    NSCAssert(plan.caretOffset <= result.length, @"Caret is relative to the resulting UTF-16 window");
    return result;
}
static QTEditingPlan *Plan(NSString *before, NSString *selected, NSString *after, NSString *insertion, QTEditingOptions options) {
    return [QTEditingHelpers planForBefore:before selected:selected after:after insertion:insertion windowStartsAtDocumentStart:YES options:options];
}

int main(void) {
    @autoreleasepool {
        QTEditingPlan *plan = Plan(@"", @"", @"", @"(", QTEditingOptionPairSymbols);
        NSCAssert([Apply(@"", @"", @"", plan) isEqualToString:@"()"] && plan.caretOffset == 1, @"pair insertion caret inside");
        plan = Plan(@"前", @"选中文本", @"后", @"“", QTEditingOptionPairSymbols);
        NSCAssert([Apply(@"前", @"选中文本", @"后", plan) isEqualToString:@"前“选中文本”后"] && plan.caretOffset == 7, @"wrap known selection");
        plan = Plan(@"(x", @"", @")z", @")", QTEditingOptionPairSymbols);
        NSCAssert([Apply(@"(x", @"", @")z", plan) isEqualToString:@"(x)z"] && plan.caretOffset == 3, @"skip existing close without deleting");
        NSCAssert(!Plan(@"can", @"", @"", @"'", QTEditingOptionPairSymbols), @"apostrophe does not become paired quote");
        NSCAssert(!Plan(@"", @"", @"middle", @"(", QTEditingOptionPairSymbols), @"middle of word does not insert extra closing symbol");
        plan = [QTEditingHelpers planForBackwardDeleteBefore:@"😀(" selected:@"" after:@")尾" options:QTEditingOptionPairSymbols];
        NSCAssert([Apply(@"😀(", @"", @")尾", plan) isEqualToString:@"😀尾"] && plan.replacementRange.location == 2 && plan.caretOffset == 2,
            @"pair deletion preserves surrogate pair");
        NSCAssert(![QTEditingHelpers planForBackwardDeleteBefore:@"(" selected:@"x" after:@")" options:QTEditingOptionPairSymbols], @"selected deletion stays host-owned");

        QTEditingOptions chinesePairs = QTEditingOptionPairSymbols | QTEditingOptionChinesePunctuation;
        for (NSArray *quote in @[@[@"\"", @"“", @"”"], @[@"'", @"‘", @"’"]]) {
            plan = Plan(@"", @"", @"", quote[0], chinesePairs);
            NSString *pair = [quote[1] stringByAppendingString:quote[2]];
            NSCAssert([Apply(@"", @"", @"", plan) isEqualToString:pair] && plan.caretOffset == 1, @"Chinese quote pair and caret");
            plan = Plan(quote[1], @"", quote[2], quote[0], chinesePairs);
            NSCAssert([Apply(quote[1], @"", quote[2], plan) isEqualToString:pair] && plan.caretOffset == 2, @"Raw quote skips matching Chinese closer");
            plan = Plan([quote[1] stringByAppendingString:@"内容"], @"", @"", quote[0], chinesePairs);
            NSCAssert([plan.text isEqualToString:quote[2]], @"Finishing visible unmatched quote does not re-open or delegate stale native quote state");
            plan = [QTEditingHelpers planForBackwardDeleteBefore:quote[1] selected:@"" after:quote[2] options:chinesePairs];
            NSCAssert([Apply(quote[1], @"", quote[2], plan) isEqualToString:@""], @"Chinese quote pair deletion");
        }
        plan = Plan(@"前", @"内容", @"后", @"\"", chinesePairs);
        NSCAssert([Apply(@"前", @"内容", @"后", plan) isEqualToString:@"前“内容”后"], @"Raw Chinese quote wraps selection");
        plan = Plan(@"", @"", @"", @"\"", QTEditingOptionPairSymbols);
        NSCAssert([Apply(@"", @"", @"", plan) isEqualToString:@"\"\""], @"ASCII quote mode preserved");
        plan = Plan(@"中文", @"", @"", @"3", QTEditingOptionFullWidth | QTEditingOptionSpaceChineseNumber);
        NSCAssert([Apply(@"中文", @"", @"", plan) isEqualToString:@"中文 ３"], @"Numeric spacing preserves full-width digit");
        plan = Plan(@"中", @"", @"", @"A", QTEditingOptionFullWidth | QTEditingOptionSpaceChineseEnglish);
        NSCAssert([Apply(@"中", @"", @"", plan) isEqualToString:@"中 Ａ"], @"Letter spacing preserves full-width letter");
        plan = Plan(@"", @"", @"", @"[", QTEditingOptionFullWidth | QTEditingOptionPairSymbols);
        NSCAssert([Apply(@"", @"", @"", plan) isEqualToString:@"［］"], @"Full-width pair preserves character mode");
        NSCAssert(!Plan(@"", @"", @"", @"3", QTEditingOptionFullWidth), @"Width mode alone leaves ordinary key to engine");
        NSCAssert(!Plan(@"", @"", @"", @".", QTEditingOptionChinesePunctuation), @"Punctuation mode alone leaves ordinary key to engine");

        plan = Plan(@"3", @"", @"14", @"。", QTEditingOptionASCIIBetweenDigits);
        NSCAssert([Apply(@"3", @"", @"14", plan) isEqualToString:@"3.14"], @"decimal between known digits");
        plan = Plan(@"12", @"", @"30", @"：", QTEditingOptionASCIIBetweenDigits);
        NSCAssert([Apply(@"12", @"", @"30", plan) isEqualToString:@"12:30"], @"colon between digits");
        plan = Plan(@"3。", @"", @"", @"14", QTEditingOptionASCIIBetweenDigits);
        NSCAssert([Apply(@"3。", @"", @"", plan) isEqualToString:@"3.14"] && plan.replacementRange.location == 1 && plan.replacementRange.length == 1,
            @"next numeric commit corrects only verified adjacent punctuation");
        NSCAssert(!Plan(@"句子", @"", @"", @"。", QTEditingOptionASCIIBetweenDigits), @"ordinary punctuation untouched");
        NSCAssert(!Plan(@"3", @"", @"", @"。", QTEditingOptionASCIIBetweenDigits), @"do not guess future digit");

        plan = Plan(@"我用", @"", @"学习", @"Obsidian", QTEditingOptionSpaceChineseEnglish);
        NSCAssert([Apply(@"我用", @"", @"学习", plan) isEqualToString:@"我用 Obsidian 学习"], @"two boundary English spacing");
        plan = Plan(@"", @"", @"", @"中文English中文42字", QTEditingOptionSpaceChineseEnglish);
        NSCAssert([Apply(@"", @"", @"", plan) isEqualToString:@"中文 English 中文42字"], @"English and number options independent");
        plan = Plan(@"", @"", @"", @"中文English中文42字", QTEditingOptionSpaceChineseNumber);
        NSCAssert([Apply(@"", @"", @"", plan) isEqualToString:@"中文English中文 42 字"], @"numeric spacing separately enabled");
        NSCAssert(!Plan(@"中文 ", @"", @" 中文", @"English", QTEditingOptionSpaceChineseEnglish), @"no duplicate spaces");
        plan = Plan(@"𠀀", @"", @"😀", @"A", QTEditingOptionSpaceChineseEnglish);
        NSCAssert([Apply(@"𠀀", @"", @"😀", plan) isEqualToString:@"𠀀 A😀"] && plan.caretOffset == 4, @"supplementary Han scalar/UTF16 caret");
        plan = Plan(@"中", @"", @"", @"e\u0301", QTEditingOptionSpaceChineseEnglish);
        NSCAssert([Apply(@"中", @"", @"", plan) isEqualToString:@"中 e\u0301"], @"combining sequence stays intact");

        plan = Plan(@"1. 内容", @"", @"", @"\n", QTEditingOptionContinueList);
        NSCAssert([Apply(@"1. 内容", @"", @"", plan) isEqualToString:@"1. 内容\n2. "], @"number-dot continuation");
        plan = Plan(@"标题\n  9、项目", @"", @"", @"\n", QTEditingOptionContinueList);
        NSCAssert([Apply(@"标题\n  9、项目", @"", @"", plan) isEqualToString:@"标题\n  9、项目\n  10、"], @"Chinese list separator and indent");
        plan = Plan(@"(009) 内容", @"", @"", @"\n", QTEditingOptionContinueList);
        NSCAssert([Apply(@"(009) 内容", @"", @"", plan) isEqualToString:@"(009) 内容\n(010) "], @"parentheses and padded numbering");
        plan = Plan(@"1. 内容\n2. ", @"", @"\n下一段", @"\n", QTEditingOptionContinueList);
        NSCAssert([Apply(@"1. 内容\n2. ", @"", @"\n下一段", plan) isEqualToString:@"1. 内容\n\n下一段"], @"empty item exits without deleting following line");
        NSCAssert(!Plan(@"3.14", @"", @"", @"\n", QTEditingOptionContinueList), @"decimal is not list marker");
        NSCAssert(![QTEditingHelpers planForBefore:@"1. 内容" selected:@"" after:@"" insertion:@"\n" options:QTEditingOptionContinueList],
            @"unknown clipped line start does not trigger list");
        NSCAssert(!Plan(@"999999. 内容", @"", @"", @"\n", QTEditingOptionContinueList), @"bounded list counter");

        plan = [QTEditingHelpers planForSelectedChineseBefore:@"😀前" selected:@"汉语后台" after:@"后" traditional:YES];
        NSCAssert([Apply(@"😀前", @"汉语后台", @"后", plan) isEqualToString:@"😀前漢語後台后"], @"only selected Chinese transformed");
        plan = [QTEditingHelpers planForSelectedChineseBefore:@"" selected:@"漢語" after:@"" traditional:NO];
        NSCAssert([Apply(@"", @"漢語", @"", plan) isEqualToString:@"汉语"], @"reverse conversion");
        unichar broken[] = {0xd83d};
        NSString *invalid = [NSString stringWithCharacters:broken length:1];
        NSCAssert(!Plan(invalid, @"", @"", @"(", QTEditingOptionPairSymbols), @"unpaired surrogate fails closed");
        NSCAssert(!Plan([@"x" stringByPaddingToLength:2049 withString:@"x" startingAtIndex:0], @"", @"", @"(", QTEditingOptionPairSymbols), @"bounded read context");
        NSCAssert(!Plan(@"中", @"", @"", @"A", 0), @"disabled options preserve ordinary insertion");
        printf("Editing helpers: pair/skip/delete, numeric punctuation, independent spacing, bounded lists, system Chinese transform and UTF-16 safety passed.\n");
    }
    return 0;
}
