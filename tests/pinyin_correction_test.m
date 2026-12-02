// #44 纠错提示的纯函数：解析标记、逐音节对齐、拼音行。不需要引擎。
#import <Foundation/Foundation.h>
#import "../src/QTPinyinCorrection.h"
#import "../src/QTCandidatePanel.h"

static int failures = 0;
#define CHECK(cond, ...) do { if (!(cond)) { ++failures; fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__); fprintf(stderr, __VA_ARGS__); fputc('\n', stderr); } } while (0)

// 把富文本写成看得见的样子：[x] = 划掉（wrong），{x} = 补出来（missing）。
static NSString *Render(NSAttributedString *text) {
    if (!text) return @"<nil>";
    NSMutableString *out = [NSMutableString string];
    [text enumerateAttribute:QTPinyinMarkAttribute inRange:NSMakeRange(0, text.length) options:0 usingBlock:^(id mark, NSRange range, BOOL *stop) { (void)stop;
        NSString *part = [text.string substringWithRange:range];
        if ([mark isEqual:@"wrong"]) {
            for (NSUInteger i = 0; i < part.length; ++i) [out appendFormat:@"[%@]", [part substringWithRange:NSMakeRange(i, 1)]];
        } else if ([mark isEqual:@"missing"]) {
            for (NSUInteger i = 0; i < part.length; ++i) [out appendFormat:@"{%@}", [part substringWithRange:NSMakeRange(i, 1)]];
        } else [out appendString:part];
    }];
    return out;
}

static NSString *QTMarker(NSString *body) { return [NSString stringWithFormat:@"\x1E%@\x1F", body]; }

static QTPinyinCorrectionHint *Hint(NSString *body) {
    QTPinyinCorrectionHint *hint = nil;
    QTPinyinCorrectionStripComment(QTMarker(body), &hint);
    return hint;
}

static void Align(NSString *typed, NSString *correct, NSString *expected) {
    NSString *got = Render(QTPinyinAlignSyllable(typed, correct));
    CHECK([got isEqualToString:expected], "align %s -> %s: expected %s, got %s", typed.UTF8String, correct.UTF8String, expected.UTF8String, got.UTF8String);
}

static void Row(NSString *body, NSString *prefix, NSString *input, NSString *expected) {
    QTPinyinCorrectionHint *hint = Hint(body);
    NSString *got = hint ? Render(QTPinyinCorrectionRow(hint, prefix, input)) : @"<no hint>";
    CHECK([got isEqualToString:expected], "row %s: expected %s, got %s", body.UTF8String, expected.UTF8String, got.UTF8String);
}

int main(void) { @autoreleasepool {
    // 用户的验收例子：zhenji 走前后鼻音读音纠错到「政绩」：zhen + 红色下划线 g + ji。
    Row(@"QTP1\t0\t6\tzhen'ji\tzheng'ji\t-", @"", @"zhenji", @"zhen{g}'ji");
    // 多打：zhenggji → 政绩，多出的 g（后一个）划掉。
    Row(@"QTP1\t0\t8\tzhengg'ji\tzheng'ji\ta", @"", @"zhenggji", @"zheng[g]'ji");
    // 对调：wiexin → 微信。
    Row(@"QTP1\t0\t6\twie'xin\twei'xin\tac", @"", @"wiexin", @"w[i]e{i}'xin");
    // 平翘舌、n/l。
    Row(@"QTP1\t0\t7\tzong'guo\tzhong'guo\t-", @"", @"zongguo", @"z{h}ong'guo");
    Row(@"QTP1\t0\t5\tni'hao\tli'hao\t-", @"", @"nihao", @"[n]{l}i'hao");
    // 部分候选：后面剩下的字母照原样接上；前面已选好的中文照 preedit。
    Row(@"QTP1\t0\t3\twie\twei\tac", @"", @"wiexin", @"w[i]e{i}'xin");
    Row(@"QTP1\t4\t10\tzhen'ji\tzheng'ji\t-", @"我的", @"wodezhenji", @"我的zhen{g}'ji");
    Row(@"QTP1\t0\t6\tzhen'ji\tzheng'ji\t-", @"", @"zhenji'hao", @"zhen{g}'ji'hao");
    // 整句里只标打错的那个音节。
    Row(@"QTP1\t0\t14\tmei'you'fen'xi'wna\tmei'you'fen'xi'wan\tac", @"", @"meiyoufenxiwna", @"mei'you'fen'xi'w[n]a{n}");
    // 末尾补全（flags 有 c）不标；其他音节打错照标。
    Row(@"QTP1\t0\t4\twie'x\twei'xin\tac", @"", @"wiex", @"w[i]e{i}'x");
    // 只有补全 / 简拼 / ü-v 互换：没有要标的，不出拼音行（显示 preedit）。
    CHECK(!QTPinyinCorrectionSegment(Hint(@"QTP1\t0\t6\tzheng'j\tzheng'ji\tac")), "completion must not be marked");
    CHECK(!QTPinyinCorrectionSegment(Hint(@"QTP1\t0\t3\tzh'j\tzheng'ji\tac")), "abbreviation must not be marked");
    CHECK(!QTPinyinCorrectionSegment(Hint(@"QTP1\t0\t4\tlv'se\tlü'se\ta")), "ü/v must not be marked");
    CHECK(!QTPinyinCorrectionSegment(Hint(@"QTP1\t0\t2\tju\tjv\ta")), "ju/jv must not be marked");
    CHECK(!QTPinyinCorrectionSegment(Hint(@"QTP1\t0\t3\tnue\tnve\ta")), "nue/nve must not be marked");

    // 逐音节对齐。
    Align(@"zhengg", @"zheng", @"zheng[g]");
    Align(@"xib", @"xin", @"xi[b]{n}");
    Align(@"wie", @"wei", @"w[i]e{i}");
    Align(@"zhen", @"zheng", @"zhen{g}");
    Align(@"zheng", @"zhen", @"zhen[g]");
    Align(@"yn", @"yin", @"y{i}n");
    Align(@"zong", @"zhong", @"z{h}ong");
    Align(@"lv", @"nv", @"[l]{n}ü");
    Align(@"zhonng", @"zhong", @"zhon[n]g");
    // 一样的不出结果；编辑太多（对不上）不标。
    CHECK(!QTPinyinAlignSyllable(@"zheng", @"zheng"), "identical syllables have nothing to mark");
    CHECK(!QTPinyinAlignSyllable(@"abcde", @"zheng"), "unrelated syllables must not be marked");
    CHECK(!QTPinyinCorrectionSegment(Hint(@"QTP1\t0\t5\tabcde\tzheng\t-")), "one unalignable syllable drops the hint");

    // 前缀规则：读音纠错（-）里只打开头就是读音不同；主路允许简拼和末尾补全。
    CHECK(!QTPinyinSyllableAcceptable(@"zhen", @"zheng", NO, @"-"), "phonetic n/ng prefix is a correction");
    CHECK(!QTPinyinSyllableAcceptable(@"zhen", @"zheng", YES, @"-"), "phonetic last syllable is strict");
    CHECK(QTPinyinSyllableAcceptable(@"zh", @"zheng", NO, @"a"), "abbreviation");
    CHECK(!QTPinyinSyllableAcceptable(@"zhe", @"zheng", NO, @"a"), "middle partial syllable is not an abbreviation");
    CHECK(QTPinyinSyllableAcceptable(@"zhe", @"zheng", YES, @"ac"), "last-syllable completion");
    CHECK(!QTPinyinSyllableAcceptable(@"zhe", @"zheng", YES, @"a"), "completion needs flag c");

    // 解析：标记去掉、原 comment 留下；格式不对也去掉，只是没有提示；没有标记原样返回。
    QTPinyinCorrectionHint *hint = nil;
    NSString *rest = QTPinyinCorrectionStripComment([QTMarker(@"QTP1\t0\t6\tzhen'ji\tzheng'ji\t-") stringByAppendingString:@"本机剪贴板"], &hint);
    CHECK([rest isEqualToString:@"本机剪贴板"], "original comment kept, got %s", rest.UTF8String);
    CHECK(hint && hint.start == 0 && hint.end == 6 && [hint.typed isEqualToArray:(@[@"zhen", @"ji"])] &&
          [hint.correct isEqualToArray:(@[@"zheng", @"ji"])] && [hint.flags isEqualToString:@"-"], "parsed fields");
    for (NSString *bad in @[@"QTP1\t0\t6\tzhen'ji\tzheng\t-", @"QTP2\t0\t6\tzhen'ji\tzheng'ji\t-", @"QTP1\tx\t6\tzhen'ji\tzheng'ji\t-",
                            @"QTP1\t7\t6\tzhen'ji\tzheng'ji\t-", @"QTP1\t0\t6\tzhen'ji", @"QTP1\t0\t6\tzh3n'ji\tzheng'ji\t-", @""]) {
        hint = (QTPinyinCorrectionHint *)@"sentinel";
        rest = QTPinyinCorrectionStripComment([QTMarker(bad) stringByAppendingString:@"x"], &hint);
        CHECK(!hint && [rest isEqualToString:@"x"], "malformed marker %s must be stripped without a hint", bad.UTF8String);
    }
    rest = QTPinyinCorrectionStripComment(@"\x1EQTP1\t0\t6\tzhen'ji", &hint);
    CHECK(!hint && rest.length == 0, "unterminated marker is removed entirely");
    rest = QTPinyinCorrectionStripComment(@"拼写纠错", &hint);
    CHECK(!hint && [rest isEqualToString:@"拼写纠错"], "plain comment untouched");
    CHECK([QTPinyinCorrectionStripComment(@"", NULL) isEqualToString:@""], "empty comment");
    // 候选终点超出输入：对不上，不出拼音行。
    CHECK(!QTPinyinCorrectionRow(Hint(@"QTP1\t0\t9\tzhen'ji\tzheng'ji\t-"), @"", @"zhenji"), "end beyond input");

    if (failures) { fprintf(stderr, "%d failure(s)\n", failures); return 1; }
    printf("PASS: #44 pinyin correction marker parsing, syllable alignment (extra/wrong/missing/swap), prefix rules and pinyin row\n");
    return 0;
}}
