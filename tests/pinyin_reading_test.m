// #56 多音字按词注音（QTPinyinReading）：查表、最长匹配分词、查不到时回退系统转写。
// 用法: pinyin-reading-test <phrase_readings.txt> <临时目录>
#import "../src/QTPinyinReading.h"

static NSString *QTJoin(NSArray<NSString *> *syllables) { return syllables ? [syllables componentsJoinedByString:@" "] : @"(nil)"; }

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        NSCAssert(argc == 3, @"usage: pinyin-reading-test <phrase_readings.txt> <tmp>");
        NSString *table = @(argv[1]), *tmp = @(argv[2]);

        // 1. 词表：指定的 7 个词，以及整句里的最长匹配
        QTPinyinReadingSetTablePath(table);
        NSDate *start = NSDate.date;
        NSDictionary<NSString *, NSString *> *cases = @{
            @"银行": @"yin hang", @"重庆": @"chong qing", @"长大": @"zhang da", @"长度": @"chang du",
            @"行长": @"hang zhang", @"音乐": @"yin yue", @"快乐": @"kuai le",
            @"银行行长在重庆长大": @"yin hang hang zhang zai chong qing zhang da",
            @"音乐让人快乐": @"yin yue rang ren kuai le",
            @"领略": @"ling lve", @"女儿": @"nv er",
        };
        for (NSString *text in cases) {
            NSString *got = QTJoin(QTPinyinReadingSyllables(text));
            NSCAssert([got isEqualToString:cases[text]], @"%@ → %@（应为 %@）", text, got, cases[text]);
        }
        fprintf(stderr, "首次注音（含加载词表）%.0f 毫秒\n", -start.timeIntervalSinceNow * 1000);
        NSCAssert([QTJoin(QTPinyinReadingTonedSyllables(@"银行行长")) isEqualToString:@"yin2 hang2 hang2 zhang3"], @"带声调");
        NSCAssert(QTPinyinReadingSyllables(@"A银行") == nil, @"非汉字返回 nil");
        NSCAssert(QTPinyinReadingSyllables(@"") == nil, @"空串返回 nil");

        // 2. 回退：词表里只有「银行」，其余字逐字用系统转写
        NSString *small = [tmp stringByAppendingPathComponent:@"small.txt"];
        [@"# 测试\n银行\tyin2 hang2\n" writeToFile:small atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        QTPinyinReadingSetTablePath(small);
        NSCAssert([QTJoin(QTPinyinReadingSyllables(@"银行")) isEqualToString:@"yin hang"], @"小词表查到");
        NSString *perChar = [@[QTJoin(QTPinyinReadingSyllables(@"音")), QTJoin(QTPinyinReadingSyllables(@"乐"))] componentsJoinedByString:@" "];
        NSCAssert([QTJoin(QTPinyinReadingSyllables(@"音乐")) isEqualToString:perChar], @"查不到时逐字回退");
        NSCAssert([QTJoin(QTPinyinReadingSyllables(@"去银行")) hasSuffix:@" yin hang"], @"回退和查表混合");

        // 3. 没有词表 / 文件不存在：全用系统转写，照样出结果
        for (NSString *path in @[[NSNull null], [tmp stringByAppendingPathComponent:@"missing.txt"]]) {
            QTPinyinReadingSetTablePath(path == (id)NSNull.null ? nil : path);
            NSCAssert([QTJoin(QTPinyinReadingSyllables(@"快乐")) isEqualToString:@"kuai le"], @"无词表回退 %@", path);
            NSCAssert([QTJoin(QTPinyinReadingSyllables(@"领略")) isEqualToString:@"ling lve"], @"回退时 ü 写 v");
            NSCAssert(QTPinyinReadingSyllables(@"银行").count == 2, @"无词表也给两个音节");
        }
        printf("pinyin reading tests passed\n");
    }
    return 0;
}
