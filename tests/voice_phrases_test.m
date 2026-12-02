// 语音名句 / 成语近音纠错。用法：
//   voice-phrases-test <voice_phrases.txt>                 单元检查
//   voice-phrases-test <voice_phrases.txt> <结果.tsv>       跑评测：tsv 每行 id cat ref ms hyp，输出纠正后的同格式，stderr 打改动
#import "../src/QTPinyinReading.h"
#import "../src/QTVoicePhrases.h"

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        QTPinyinReadingSetTablePath([[@(__FILE__) stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"../Resources/Pinyin/phrase_readings.txt"]); // #56
        NSCAssert(argc >= 2, @"voice_phrases.txt");
        NSDate *start = NSDate.date;
        QTVoicePhraseMatcher *matcher = [[QTVoicePhraseMatcher alloc] initWithContentsOfFile:@(argv[1])];
        NSCAssert(matcher.unitCount > 50000, @"加载 %lu", (unsigned long)matcher.unitCount);
        fprintf(stderr, "加载 %.2f 秒，%lu 个小句\n", -start.timeIntervalSinceNow, (unsigned long)matcher.unitCount);
        if (argc == 3) {
            NSString *input = [NSString stringWithContentsOfFile:@(argv[2]) encoding:NSUTF8StringEncoding error:NULL];
            NSDate *t = NSDate.date; NSUInteger lines = 0;
            for (NSString *line in [input componentsSeparatedByString:@"\n"]) {
                if (!line.length) continue;
                NSMutableArray *cols = [[line componentsSeparatedByString:@"\t"] mutableCopy];
                while (cols.count < 5) [cols addObject:@""];
                NSMutableArray *log = [NSMutableArray array];
                cols[4] = [matcher correctText:cols[4] log:log];
                for (NSString *l in log) fprintf(stderr, "%s\t%s\n", [cols[0] UTF8String], l.UTF8String);
                printf("%s\n", [[cols componentsJoinedByString:@"\t"] UTF8String]); lines++;
            }
            fprintf(stderr, "平均每句 %.1f 毫秒\n", -t.timeIntervalSinceNow * 1000 / MAX(lines, 1));
            return 0;
        }
        NSArray *cases = @[
            // 改
            @[@"先帝创业未完而中道不殂", @"先帝创业未半而中道崩殂"],
            @[@"先帝创业未办而终到风俗。", @"先帝创业未半而中道崩殂。"],
            @[@"臣本不依公耕于南养狗权性命于乱世。", @"臣本布衣躬耕于南阳苟全性命于乱世。"],
            @[@"我们不能因噎废食也不能克舟求见。", @"我们不能因噎废食也不能刻舟求剑。"],
            @[@"这个方案差强仁义，但还要精益求精。", @"这个方案差强人意，但还要精益求精。"],
            // 不改
            @[@"醉翁之意不在酒在乎山水之间也。", @"醉翁之意不在酒在乎山水之间也。"],
            @[@"先天下之忧而忧后天下之乐而乐。", @"先天下之忧而忧后天下之乐而乐。"],
            @[@"他辞去了部长一职。", @"他辞去了部长一职。"],
            @[@"这一点毋庸置疑。", @"这一点毋庸置疑。"],
            @[@"大家都惊慌失措。", @"大家都惊慌失措。"],
            @[@"明天下午三点在三楼会议室开会。", @"明天下午三点在三楼会议室开会。"],
            @[@"我已经把合同发到你的邮箱了，请查收。", @"我已经把合同发到你的邮箱了，请查收。"],
        ];
        for (NSArray *item in cases) {
            NSString *out = [matcher correctText:item[0] log:nil];
            NSCAssert([out isEqualToString:item[1]], @"%@ → %@（应为 %@）", item[0], out, item[1]);
        }
        // 用户词库里的长词
        QTVoicePhraseMatcher *mine = [[QTVoicePhraseMatcher alloc] initWithPhrases:@[@"鼠标控制权移交流程", @"短词"]];
        NSCAssert(mine.unitCount == 1, @"只收 6 字以上");
        NSString *out = [mine correctText:@"我们先确认鼠标空制权移交流成。" log:nil];
        NSCAssert([out isEqualToString:@"我们先确认鼠标控制权移交流程。"], @"用户长词 %@", out);
        [QTVoicePhraseMatcher setSharedMatcher:matcher];
        NSCAssert([QTVoiceFixPhrases(@"克舟求见的故事", @[]) isEqualToString:@"刻舟求剑的故事"], @"共享匹配器");
        NSCAssert([QTVoiceFixPhrases(@"鼠标空制权移交流成", @[@"鼠标控制权移交流程"]) isEqualToString:@"鼠标控制权移交流程"], @"加词库");
        [QTVoicePhraseMatcher setSharedMatcher:nil];
        NSCAssert([QTVoiceFixPhrases(@"克舟求见", @[]) isEqualToString:@"克舟求见"], @"没加载完时不改");
        printf("voice phrase correction tests passed\n");
    }
    return 0;
}
