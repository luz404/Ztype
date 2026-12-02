// #55：繁体输出改为按词转换（OpenCC 默认 s2t / t2s）。
// 转换器本身、选中文字互转、真控制器的候选显示与上屏、关掉繁体、学习仍按简体。
#define main QTUnusedControllerMain
#import "controller_test.m"
#undef main
#import "QTChineseConverter.h"
#import "QTEditingHelpers.h"

// 以 OpenCC 默认 s2t 为准（这里→這裏，不是這裡）。
static NSArray<NSArray<NSString *> *> *QTWordCases(void) {
    return @[@[@"toufa", @"头发", @"頭髮"], @[@"fazhan", @"发展", @"發展"], @[@"ganjing", @"干净", @"乾淨"],
             @[@"ganbu", @"干部", @"幹部"], @[@"yihou", @"以后", @"以後"], @[@"huanghou", @"皇后", @"皇后"],
             @[@"zheli", @"这里", @"這裏"]];
}

static const unsigned short QTDigitKeys[] = {kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5,
    kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9};

// 打 input，在第一页找引擎原文是 word 的候选，返回它显示的文字并按数字键上屏。
static NSString *QTCommitWord(QTInputController *controller, QTClient *client, NSString *input, NSString *word, NSString **shown) {
    QTTestTypeText(controller, client, input);
    NSArray<NSAttributedString *> *candidates = [controller candidates:client];
    NSUInteger index = NSNotFound;
    for (NSUInteger i = 0; i < MIN(candidates.count, (NSUInteger)9); i++)
        if ([QTOriginalCandidate(candidates[i]) isEqualToString:word]) { index = i; break; }
    NSCAssert(index != NSNotFound, @"%@ offers %@ on the first page", input, word);
    if (shown) *shown = candidates[index].string;
    client.committed = [@"" mutableCopy];
    NSCAssert(sendKey(controller, client, [NSString stringWithFormat:@"%lu", (unsigned long)index + 1], QTDigitKeys[index], 0),
        @"select %@", word);
    return [client.committed copy];
}

int main(int argc, const char **argv) { @autoreleasepool {
    NSCAssert(argc == 3, @"shared-dir isolated-profile"); NSError *error;
    NSString *shared = @(argv[1]);
    NSString *data = [shared stringByAppendingPathComponent:@"opencc"];
    [QTChineseConverter setDataDirectory:data];

    // 1. 转换器：词级 s2t，t2s 能转回；整句、空串。
    for (NSArray<NSString *> *c in QTWordCases()) {
        NSString *traditional = [QTChineseConverter convertText:c[1] toTraditional:YES];
        NSCAssert([traditional isEqualToString:c[2]], @"s2t %@ -> %@", c[1], traditional);
        NSString *simplified = [QTChineseConverter convertText:c[2] toTraditional:NO];
        NSCAssert([simplified isEqualToString:c[1]], @"t2s %@ -> %@", c[2], simplified);
    }
    NSString *sentence = [QTChineseConverter convertText:@"我的头发干了，以后再说 abc 123" toTraditional:YES];
    NSCAssert([sentence isEqualToString:@"我的頭髮幹了，以後再說 abc 123"], @"sentence: %@", sentence);
    NSCAssert([[QTChineseConverter convertText:@"" toTraditional:YES] isEqualToString:@""], @"empty text");

    // 2. 数据缺失：转换器返回 nil，选中互转退回逐字转换（不崩、不卡）。
    [QTChineseConverter setDataDirectory:[shared stringByAppendingPathComponent:@"missing-opencc"]];
    NSCAssert(![QTChineseConverter convertText:@"头发" toTraditional:YES], @"missing data gives nil");
    QTEditingPlan *plan = [QTEditingHelpers planForSelectedChineseBefore:@"" selected:@"头发" after:@"" traditional:YES];
    NSCAssert(plan.text.length == 2 && ![plan.text isEqualToString:@"头发"], @"per-character fallback: %@", plan.text);
    [QTChineseConverter setDataDirectory:data];

    // 3. 选中文字的简繁互转按词。
    plan = [QTEditingHelpers planForSelectedChineseBefore:@"甲" selected:@"头发干净的干部" after:@"乙" traditional:YES];
    NSCAssert([plan.text isEqualToString:@"頭髮乾淨的幹部"] && NSEqualRanges(plan.replacementRange, NSMakeRange(1, 7)),
        @"selected s2t: %@", plan.text);
    plan = [QTEditingHelpers planForSelectedChineseBefore:@"" selected:@"以後這裏的皇后" after:@"" traditional:NO];
    NSCAssert([plan.text isEqualToString:@"以后这里的皇后"], @"selected t2s: %@", plan.text);
    NSCAssert(![QTEditingHelpers planForSelectedChineseBefore:@"" selected:@"皇后" after:@"" traditional:YES],
        @"unchanged selection makes no plan");

    // 4. 真控制器：候选显示和上屏都是词级繁体。
    QTRimeEngine *engine = QTRimeEngine.sharedEngine;
    NSCAssert([engine startWithSharedDirectory:shared userDirectory:@(argv[2]) error:&error], @"%@", error);
    [QTGlossary setSharedGlossary:[[QTGlossary alloc] initWithEntries:@{}]];
    QTClient *client = [QTClient new];
    QTInputController *controller = [[QTInputController alloc] initWithServer:nil delegate:nil client:client];
    [controller activateServer:client];
    QTPreferences *preferences = QTPreferences.sharedPreferences;
    NSCAssert(([preferences applyValues:@{QTPreferenceTraditionalChinese:@YES} error:&error]), @"%@", error);
    for (NSArray<NSString *> *c in QTWordCases()) {
        NSString *shown = nil;
        NSString *committed = QTCommitWord(controller, client, c[0], c[1], &shown);
        NSCAssert([shown isEqualToString:c[2]], @"traditional display %@: %@", c[0], shown);
        NSCAssert([committed isEqualToString:c[2]], @"traditional commit %@: %@", c[0], committed);
    }

    // 5. 学习仍按简体：繁体模式下把 shishi 的第 2 个候选选 3 次，关掉繁体后它排第一、是简体原词，
    //    候选里也没有它的繁体形式。
    QTTestTypeText(controller, client, @"shishi");
    NSArray<NSAttributedString *> *candidates = [controller candidates:client];
    NSCAssert(candidates.count > 2, @"shishi has candidates");
    NSString *picked = QTOriginalCandidate(candidates[1]);
    NSString *pickedTraditional = [QTChineseConverter convertText:picked toTraditional:YES];
    QTTestCancel(controller, client);
    for (int i = 0; i < 3; i++) {
        NSString *committed = QTCommitWord(controller, client, @"shishi", picked, NULL);
        NSCAssert([committed isEqualToString:pickedTraditional], @"pick %d commits %@: %@", i, pickedTraditional, committed);
    }
    NSCAssert(([preferences applyValues:@{QTPreferenceTraditionalChinese:@NO} error:&error]), @"%@", error);
    QTTestTypeText(controller, client, @"shishi");
    candidates = [controller candidates:client];
    NSCAssert([QTOriginalCandidate(candidates[0]) isEqualToString:picked] && [candidates[0].string isEqualToString:picked],
        @"learned word stays simplified and first: %@ / %@ (picked %@)", QTOriginalCandidate(candidates[0]), candidates[0].string, picked);
    if (![pickedTraditional isEqualToString:picked])
        for (NSAttributedString *candidate in candidates)
            NSCAssert(![QTOriginalCandidate(candidate) isEqualToString:pickedTraditional], @"no traditional entry learned: %@", pickedTraditional);
    QTTestCancel(controller, client);

    // 6. 关掉繁体：显示和上屏都是简体。
    for (NSArray<NSString *> *c in QTWordCases()) {
        NSString *shown = nil;
        NSString *committed = QTCommitWord(controller, client, c[0], c[1], &shown);
        NSCAssert([shown isEqualToString:c[1]] && [committed isEqualToString:c[1]], @"simplified %@: %@ / %@", c[0], shown, committed);
    }
    printf("PASS: #55 word-level traditional output (OpenCC s2t/t2s: 头发→頭髮 发展→發展 干净→乾淨 干部→幹部 以后→以後 皇后→皇后 这里→這裏), "
        "selected conversion, missing-data fallback, display = commit, off unaffected, learning stays simplified (%s)\n", picked.UTF8String);
    return 0;
}}
