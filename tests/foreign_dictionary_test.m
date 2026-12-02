// 导入其他输入法的词库：用自己造的微信输入法 LevelDB（日志 + snappy 压缩的表文件）、
// 各种文本词库，最后真的合并进隔离的 Ztype 词库再导出核对。不读真实用户数据。
#import "../src/QTPinyinReading.h"
#import "../src/QTForeignDictionary.h"
#import "../src/QTRimeEngine.h"

#include <mach/mach.h>
static double QTResidentMB(void) {
    mach_task_basic_info_data_t info; mach_msg_type_number_t count = MACH_TASK_BASIC_INFO_COUNT;
    task_info(mach_task_self(), MACH_TASK_BASIC_INFO, (task_info_t)&info, &count);
    return info.resident_size / 1048576.0;
}
static void QTSpin(BOOL *done) { while (!*done) [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]]; }

static void QTAppendVarint(NSMutableData *data, uint64_t value) {
    do { uint8_t byte = value & 0x7f; value >>= 7; if (value) byte |= 0x80; [data appendBytes:&byte length:1]; } while (value);
}
static void QTAppendLE(NSMutableData *data, uint64_t value, int bytes) {
    for (int i = 0; i < bytes; i++) { uint8_t b = (value >> (8 * i)) & 0xff; [data appendBytes:&b length:1]; }
}
// 微信输入法的值（#93 按真实词库文件逐字节核对过的格式）：同一拼音下的若干条记录首尾相接，
// 每条 = [0][文字字节数 u16 小端][次数 u32 小端][时间 u32]…[40 标志][41–42 x26]…[51 文字]，
// 记录部分逐字节 +6，再接 u32 小端总长和 5a a5 5a a5。joined = 标志 0x02 + x26 ff ff（分段拼成 / 整句顺带记的）。
static NSData *QTWeTypeValues(NSArray<NSArray *> *entries) {
    NSMutableData *plain = [NSMutableData data];
    for (NSArray *entry in entries) {
        NSData *utf8 = [entry[0] dataUsingEncoding:NSUTF8StringEncoding];
        uint32_t count = [entry[1] unsignedIntValue];
        NSMutableData *head = [NSMutableData dataWithLength:51];
        uint8_t *d = head.mutableBytes;
        d[1] = utf8.length & 0xff; d[2] = utf8.length >> 8;
        for (int k = 0; k < 4; k++) d[3 + k] = (count >> (8 * k)) & 0xff;
        d[7] = 0x10; d[8] = 0x20; d[9] = 0x30; d[10] = 0x68;     // 某个 Unix 秒
        d[38] = 0x3f;                                             // 热度（浮点）的高字节
        if ([entry[2] boolValue]) { d[40] = 2; d[41] = 0xff; d[42] = 0xff; }
        [plain appendData:head]; [plain appendData:utf8];
    }
    NSMutableData *value = [NSMutableData dataWithLength:plain.length];
    for (NSUInteger i = 0; i < plain.length; i++) ((uint8_t *)value.mutableBytes)[i] = ((const uint8_t *)plain.bytes)[i] + 6;
    uint32_t total = (uint32_t)plain.length;
    [value appendBytes:&total length:4];
    const uint8_t tail[] = {0x5a, 0xa5, 0x5a, 0xa5};
    [value appendBytes:tail length:4];
    return value;
}
static NSData *QTWeTypeValue(NSString *text, uint32_t count, BOOL joined) { return QTWeTypeValues(@[@[text, @(count), @(joined)]]); }
static NSData *QTKey(NSString *string) { return [string dataUsingEncoding:NSUTF8StringEncoding]; }

// 日志：按 LevelDB 的格式写——每个写入批次是一条记录，记录跨 32KB 块时切成 FIRST/MIDDLE/LAST。
static void QTAppendLogRecord(NSMutableData *file, NSData *record) {
    NSUInteger offset = 0; BOOL first = YES;
    do {
        NSUInteger left = 32768 - file.length % 32768;
        if (left < 7) { [file increaseLengthBy:left]; left = 32768; }
        NSUInteger chunk = MIN(record.length - offset, left - 7);
        BOOL last = offset + chunk == record.length;
        uint8_t type = first && last ? 1 : first ? 2 : last ? 4 : 3;
        QTAppendLE(file, 0, 4); QTAppendLE(file, chunk, 2); [file appendBytes:&type length:1];
        [file appendBytes:(const uint8_t *)record.bytes + offset length:chunk];
        offset += chunk; first = NO;
    } while (offset < record.length);
}
static NSData *QTLogFile(uint64_t sequence, NSArray<NSArray *> *operations) {
    NSMutableData *file = [NSMutableData data];
    for (NSUInteger start = 0; start < operations.count; start += 100) {   // 每 100 条一个批次
        NSArray *slice = [operations subarrayWithRange:NSMakeRange(start, MIN(100, operations.count - start))];
        NSMutableData *batch = [NSMutableData data];
        QTAppendLE(batch, sequence + start, 8); QTAppendLE(batch, slice.count, 4);
        for (NSArray *op in slice) {
            NSData *key = op[0]; BOOL put = op.count > 1;
            uint8_t kind = put; [batch appendBytes:&kind length:1];
            QTAppendVarint(batch, key.length); [batch appendData:key];
            if (put) { QTAppendVarint(batch, [op[1] length]); [batch appendData:op[1]]; }
        }
        QTAppendLogRecord(file, batch);
    }
    // 写到一半的记录（崩溃或正在写）：要能忽略
    uint8_t type = 1;
    QTAppendLE(file, 0, 4); QTAppendLE(file, 500, 2); [file appendBytes:&type length:1]; [file appendBytes:"xx" length:2];
    return file;
}

// 极简 snappy 压缩：连续 5 个以上相同字节用「距离 1 的复制」，其余原样。
static NSData *QTSnappy(NSData *input) {
    NSMutableData *out = [NSMutableData data]; QTAppendVarint(out, input.length);
    const uint8_t *p = input.bytes; NSUInteger n = input.length, i = 0; __block NSUInteger literalStart = 0;
    void (^flush)(NSUInteger) = ^(NSUInteger end) {
        NSUInteger length = end - literalStart;
        while (length) {
            NSUInteger chunk = MIN(length, (NSUInteger)60);
            uint8_t tag = (uint8_t)((chunk - 1) << 2); [out appendBytes:&tag length:1];
            [out appendBytes:p + (end - length) length:chunk]; length -= chunk;
        }
    };
    while (i < n) {
        NSUInteger run = 1; while (i + run < n && p[i + run] == p[i] && run < 65) run++;
        if (run >= 5) {
            flush(i + 1); literalStart = i + run;
            uint8_t tag = (uint8_t)(((run - 1) - 1) << 2 | 2); uint8_t off[2] = {1, 0};
            [out appendBytes:&tag length:1]; [out appendBytes:off length:2];
            i += run;
        } else i++;
    }
    flush(n);
    return out;
}
static NSData *QTBlock(NSArray<NSArray<NSData *> *> *entries) {
    NSMutableData *block = [NSMutableData data];
    for (NSArray *entry in entries) {
        QTAppendVarint(block, 0); QTAppendVarint(block, [entry[0] length]); QTAppendVarint(block, [entry[1] length]);
        [block appendData:entry[0]]; [block appendData:entry[1]];
    }
    QTAppendLE(block, 0, 4); QTAppendLE(block, 1, 4);
    return block;
}
static NSData *QTInternalKey(NSString *key, uint64_t sequence, BOOL put) {
    NSMutableData *data = [QTKey(key) mutableCopy]; QTAppendLE(data, sequence << 8 | (put ? 1 : 0), 8); return data;
}
// 表文件：一个 snappy 压缩的数据块 + 不压缩的索引块 + 48 字节尾。
static NSData *QTTableFile(NSArray<NSArray<NSData *> *> *entries) {
    NSMutableData *file = [NSMutableData data];
    NSData *data = QTSnappy(QTBlock(entries));
    [file appendData:data]; uint8_t snappy = 1; [file appendBytes:&snappy length:1]; QTAppendLE(file, 0, 4);
    NSMutableData *handle = [NSMutableData data]; QTAppendVarint(handle, 0); QTAppendVarint(handle, data.length);
    NSData *index = QTBlock(@[@[QTKey(@"zzzz"), handle]]);
    uint64_t indexOffset = file.length;
    [file appendData:index]; uint8_t none = 0; [file appendBytes:&none length:1]; QTAppendLE(file, 0, 4);
    NSMutableData *footer = [NSMutableData data];
    QTAppendVarint(footer, 0); QTAppendVarint(footer, 0); QTAppendVarint(footer, indexOffset); QTAppendVarint(footer, index.length);
    footer.length = 40; QTAppendLE(footer, 0xdb4775248b80fb57ULL, 8);
    [file appendData:footer];
    return file;
}

// 读出来的词（带对方的次数，只用来挑词）。写进 Ztype 的次数一律是 1，见下面 #91。
static NSString *QTDump(NSArray<QTForeignWord *> *words) {
    NSMutableArray *lines = [NSMutableArray arrayWithObject:@""];
    for (QTForeignWord *word in words) [lines addObject:word.description];
    return [[lines sortedArrayUsingSelector:@selector(compare:)] componentsJoinedByString:@"|"];
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        QTPinyinReadingSetTablePath([[@(__FILE__) stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"../Resources/Pinyin/phrase_readings.txt"]); // #56
        NSCAssert(argc == 3, @"shared-dir isolated-dir");
        NSString *root = @(argv[2]);
        NSFileManager *fm = NSFileManager.defaultManager;

        // 1. 微信输入法：表文件里是旧数据，日志里是新数据（改次数、删词）
        NSString *wetype = [root stringByAppendingPathComponent:@"WeType"];
        NSString *db = [wetype stringByAppendingPathComponent:@"userDict/v5/123"];
        [fm createDirectoryAtPath:db withIntermediateDirectories:YES attributes:nil error:NULL];
        [@"MANIFEST-000004\n" writeToFile:[db stringByAppendingPathComponent:@"CURRENT"] atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        [QTTableFile(@[
            @[QTInternalKey(@"!v2u!gang,cai", 10, YES), QTWeTypeValue(@"刚才", 1, NO)],
            @[QTInternalKey(@"!v2u!shu,biao,kong,zhi,quan", 11, YES), QTWeTypeValue(@"鼠标控制权", 2, YES)],
            @[QTInternalKey(@"!v2u!yong,hu", 12, YES), QTWeTypeValue(@"用户", 3, NO)],
            @[QTInternalKey(@"!v2u!lv,se", 13, YES), QTWeTypeValue(@"绿色", 1, NO)],
            @[QTInternalKey(@"!v2u!wo", 14, YES), QTWeTypeValue(@"我", 9, NO)],                       // 单字不导
            @[QTInternalKey(@"!dcact!x", 15, YES), QTWeTypeValue(@"不是词", 1, NO)],                  // 别的表不导
        ]) writeToFile:[db stringByAppendingPathComponent:@"000007.ldb"] atomically:YES];
        [QTLogFile(20, @[
            @[QTKey(@"!v2u!gang,cai"), QTWeTypeValue(@"刚才", 4, NO)],          // 新版本：次数 4
            @[QTKey(@"!v2u!yong,hu")],                                           // 删掉了
            @[QTKey(@"!v2u!gang,cai,wo"), QTWeTypeValue(@"刚才我", 1, YES)],     // 自动连的、以虚字结尾：不导
            @[QTKey(@"!v2u!wang,le,shuo"), QTWeTypeValue(@"忘了说", 1, YES)],    // 自动连的但头尾不是虚字：导
            @[QTKey(@"!v2u!nve,dai"), QTWeTypeValue(@"虐待", 1, NO)],
            @[QTKey(@"!v2u!bad"), QTWeTypeValue(@"坏掉的", 1, NO)],             // 拼音和字数对不上
            // #93 同一拼音下多个词：都导入、文字和次数各归各的；次数 ≥256 不绕回（300 不读成 44）
            @[QTKey(@"!v2u!ni,xiang"), QTWeTypeValues(@[@[@"你想", @3, @NO], @[@"泥像", @300, @NO]])],
            @[QTKey(@"!v2u!shi,hou"), QTWeTypeValues(@[@[@"时候", @70000, @NO], @[@"事后", @1, @NO], @[@"是后", @2, @YES]])],
            // #93 ff ff 标志：分段拼出来的人名照旧导；头尾是虚字的（顺带记的整句）丢掉
            @[QTKey(@"!v2u!zhou,xiao,guang"), QTWeTypeValue(@"周筱光", 1, YES)],
            @[QTKey(@"!v2u!wo,zhou,xiao,guang"), QTWeTypeValues(@[@[@"我周筱光", @5, @YES], @[@"沃周筱光", @256, @NO]])],
        ]) writeToFile:[db stringByAppendingPathComponent:@"000010.log"] atomically:YES];
        NSError *error;
        NSArray *words = [QTForeignDictionary wordsFromWeTypeDirectory:wetype error:&error];
        NSCAssert(words, @"%@", error);
        NSString *dump = QTDump(words);
        // #93：同一拼音下的你想 / 泥像、时候 / 事后都在，次数各归各的；≥256 不绕回；ff ff 的人名留下，虚字开头的丢掉（是后、我周筱光）。
        NSCAssert([dump isEqualToString:@"|事后\tshi hou\t1|你想\tni xiang\t3|刚才\tgang cai\t4|周筱光\tzhou xiao guang\t1|忘了说\twang le shuo\t1|"
                                         "时候\tshi hou\t70000|沃周筱光\two zhou xiao guang\t256|泥像\tni xiang\t300|绿色\tlv se\t1|虐待\tnue dai\t1|"
                                         "鼠标控制权\tshu biao kong zhi quan\t2"],
                  @"微信词库 %@", dump);
        NSCAssert(![QTForeignDictionary wordsFromWeTypeDirectory:[root stringByAppendingPathComponent:@"none"] error:&error] && error.code == 1, @"没装");

        // 2. 文本词库
        NSArray *cases = @[
            @[@"'ni'hao 你好\n'lv'se 绿色\n", @"|你好\tni hao\t1|绿色\tlv se\t1"],                 // 搜狗
            @[@"# 注释\n中国\tzhong guo\t12\n人民 ren min 3\n", @"|中国\tzhong guo\t12|人民\tren min\t3"],
            @[@"程序员\n电脑\n", @"|电脑\tdian nao\t1|程序员\tcheng xu yuan\t1"],                    // 没拼音：自动注音（多音字可能注错，搜狗导出的自带拼音）
            @[@"你好\tni\t2\n", @"|你好\tni hao\t2"],                                               // 拼音不全：自动注音
            @[@"a\n我\n\n", @""],                                                                   // 单字、英文不导
        ];
        for (NSArray *item in cases) {
            NSArray *parsed = [QTForeignDictionary wordsFromTextData:[item[0] dataUsingEncoding:NSUTF8StringEncoding] error:&error];
            NSCAssert(parsed && [QTDump(parsed) isEqualToString:item[1]], @"文本 %@ → %@", item[0], QTDump(parsed));
        }
        NSData *utf16 = [@"'ni'hao 你好\r\n" dataUsingEncoding:NSUTF16StringEncoding];   // 带 BOM
        NSCAssert([QTDump([QTForeignDictionary wordsFromTextData:utf16 error:&error]) isEqualToString:@"|你好\tni hao\t1"], @"UTF-16");
        NSData *gbk = [@"中国 zhong guo\n" dataUsingEncoding:CFStringConvertEncodingToNSStringEncoding(kCFStringEncodingGB_18030_2000)];
        NSCAssert([QTDump([QTForeignDictionary wordsFromTextData:gbk error:&error]) isEqualToString:@"|中国\tzhong guo\t1"], @"GB18030");
        const uint8_t binary[] = {0x40, 0x15, 0, 0, 0x44, 0x43, 0x53, 0x01, 0x01, 0, 0, 0, 0xff};
        NSCAssert(![QTForeignDictionary wordsFromTextData:[NSData dataWithBytes:binary length:sizeof binary] error:&error] && error.code == 4, @"二进制文件");
        NSCAssert([[QTForeignDictionary rimeTSVForWords:@[[[QTForeignWord alloc] initWithText:@"很多" code:@"hen duo" count:5000]]]
                   isEqualToString:@"很多\then duo\t1\n"], @"#91 导入按 1 次写（对方的次数不当成选过的次数）");

        // 3. 装了哪些输入法
        NSString *methods = [root stringByAppendingPathComponent:@"Input Methods"];
        [fm createDirectoryAtPath:[methods stringByAppendingPathComponent:@"WeType.app"] withIntermediateDirectories:YES attributes:nil error:NULL];
        NSCAssert([[QTForeignDictionary installedSourcesWithInputMethodDirectories:@[methods]] isEqualToArray:@[QTForeignSourceWeType]], @"只有微信");
        [fm createDirectoryAtPath:[methods stringByAppendingPathComponent:@"SogouInput.app"] withIntermediateDirectories:YES attributes:nil error:NULL];
        NSCAssert([[QTForeignDictionary installedSourcesWithInputMethodDirectories:@[methods]] isEqualToArray:(@[QTForeignSourceWeType, QTForeignSourceSogou])], @"微信和搜狗");

        // 4. 真的合并进隔离的 Ztype 词库，再导出看词在不在
        QTRimeEngine *engine = QTRimeEngine.sharedEngine;
        NSString *profile = [root stringByAppendingPathComponent:@"profile"];
        NSCAssert([engine startWithSharedDirectory:@(argv[1]) userDirectory:profile error:&error], @"%@", error);
        NSString *backups = [root stringByAppendingPathComponent:@"backups"];
        // 分批合并（每批 2 个词，强制走多批），进度递增，第一批前备份一次
        QTForeignImportJob *job = [[QTForeignImportJob alloc] initWithWords:words backupDirectory:backups];
        job.batchSize = 2; job.pause = 0.01;
        __block BOOL finished = NO; __block NSUInteger mergedCount = 0; NSMutableArray *steps = [NSMutableArray array];
        [job startWithProgress:^(NSUInteger merged, NSUInteger total) { [steps addObject:@(merged)]; }
                    completion:^(NSUInteger merged, NSError *jobError, BOOL cancelled) {
            NSCAssert(!jobError && !cancelled, @"%@", jobError); mergedCount = merged; finished = YES;
        }];
        QTSpin(&finished);
        // 每批词数按上一批花的时间调整，只核对：第一批 2 个、只增不减、最后到全部。
        BOOL increasing = steps.count >= 2 && [steps.firstObject isEqual:@2] && [steps.lastObject unsignedIntegerValue] == words.count;
        for (NSUInteger k = 1; k < steps.count; k++) increasing = increasing && [steps[k] unsignedIntegerValue] > [steps[k - 1] unsignedIntegerValue];
        NSCAssert(mergedCount == words.count && increasing, @"分批进度 %@", steps);
        NSCAssert([fm contentsOfDirectoryAtPath:backups error:NULL].count == 1, @"只在第一批前备份一次");
        NSURL *export = [NSURL fileURLWithPath:[root stringByAppendingPathComponent:@"export.txt"]];
        NSCAssert([engine performDictionaryOperation:@"export" URL:export backupURL:nil error:&error] >= 5, @"%@", error);
        NSString *exported = [NSString stringWithContentsOfURL:export encoding:NSUTF8StringEncoding error:NULL];
        for (NSString *line in @[@"鼠标控制权\tshu biao kong zhi quan\t", @"忘了说\twang le shuo\t", @"虐待\tnue dai\t", @"绿色\tlv se\t",
                                  @"你想\tni xiang\t1", @"泥像\tni xiang\t1", @"周筱光\tzhou xiao guang\t1"])
            NSCAssert([exported containsString:line], @"导出里有 %@：%@", line, exported);
        NSCAssert(![exported containsString:@"刚才我"] && ![exported containsString:@"用户\t"], @"不该导入的没进去");

        // 5. 大词库：30 万个个人词 + 30 万条别的数据（联想等）的微信词库，后台读取的时间和内存
        NSString *big = [root stringByAppendingPathComponent:@"BigWeType"];
        NSString *bigDB = [big stringByAppendingPathComponent:@"userDict/v5/1"];
        [fm createDirectoryAtPath:bigDB withIntermediateDirectories:YES attributes:nil error:NULL];
        [@"MANIFEST-000004\n" writeToFile:[bigDB stringByAppendingPathComponent:@"CURRENT"] atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        NSArray *syllables = @[@"zhong", @"guo", @"ren", @"min", @"da", @"xue", @"sheng", @"huo", @"gong", @"zuo", @"kai", @"hui", @"shi", @"jian", @"wen", @"ti", @"fang", @"an", @"xiang", @"mu"];
        NSString *hanzi = @"中国人民大学生活工作开会时间问题方案项目";
        for (int file = 0; file < 6; file++) @autoreleasepool {
            NSMutableArray *ops = [NSMutableArray array];
            for (int i = 0; i < 50000; i++) {
                int n = file * 50000 + i, a = n % 20, b = n / 20 % 20, c = n / 400 % 20, d = n / 8000 % 20;
                NSString *code = [NSString stringWithFormat:@"!v2u!%@,%@,%@,%@", syllables[a], syllables[b], syllables[c], syllables[d]];
                NSString *text = [NSString stringWithFormat:@"%C%C%C%C", [hanzi characterAtIndex:a], [hanzi characterAtIndex:b], [hanzi characterAtIndex:c], [hanzi characterAtIndex:d]];
                [ops addObject:@[QTKey(code), QTWeTypeValue(text, (uint16_t)(n % 30 + 1), NO)]];
                [ops addObject:@[QTKey([NSString stringWithFormat:@"!dcact!%08d", n]), [NSMutableData dataWithLength:200]]];
            }
            [QTLogFile((uint64_t)file * 100000 + 1, ops) writeToFile:[bigDB stringByAppendingPathComponent:[NSString stringWithFormat:@"%06d.log", file + 10]] atomically:YES];
        }
        double before = QTResidentMB(); NSDate *start = NSDate.date; __block double lastProgress = 0; __block NSUInteger progressCalls = 0;
        NSArray *bigWords = [QTForeignDictionary wordsFromWeTypeDirectory:big progress:^(double fraction) {
            NSCAssert(fraction + 1e-9 >= lastProgress && fraction <= 1.0 + 1e-9, @"进度只增不减"); lastProgress = fraction; progressCalls++;
        } error:&error];
        double seconds = -start.timeIntervalSinceNow, grown = QTResidentMB() - before;
        printf("  大词库：读出 %lu 个词，%.2f 秒，内存增加 %.0f MB，进度回调 %lu 次\n", (unsigned long)bigWords.count, seconds, grown, (unsigned long)progressCalls);
        NSCAssert(bigWords.count == 160000 && lastProgress > 0.999, @"大词库词数 %lu", (unsigned long)bigWords.count);   // 20^4 种组合
        NSCAssert(seconds < 20 && grown < 400, @"读大词库太慢或太占内存");

        // 6. 大批量合并：每批在主线程上最多占多久（按键要等这么久）
        NSArray *some = [bigWords subarrayWithRange:NSMakeRange(0, 30000)];
        QTForeignImportJob *bigJob = [[QTForeignImportJob alloc] initWithWords:some backupDirectory:backups];
        __block double worst = 0; __block CFAbsoluteTime previous = CFAbsoluteTimeGetCurrent();
        __block BOOL bigDone = NO; __block NSUInteger bigMerged = 0;
        // 主线程上每 10 毫秒打一个点，看最长卡了多久
        NSTimer *tick = [NSTimer scheduledTimerWithTimeInterval:0.01 repeats:YES block:^(NSTimer *timer) {
            CFAbsoluteTime now = CFAbsoluteTimeGetCurrent(); worst = MAX(worst, now - previous); previous = now;
        }];
        start = NSDate.date;
        [bigJob startWithProgress:^(NSUInteger merged, NSUInteger total) {} completion:^(NSUInteger merged, NSError *jobError, BOOL cancelled) {
            NSCAssert(!jobError, @"%@", jobError); bigMerged = merged; bigDone = YES;
        }];
        QTSpin(&bigDone); [tick invalidate];
        printf("  大批量合并：%lu 个词，%.2f 秒，主线程最长卡 %.0f 毫秒\n", (unsigned long)bigMerged, -start.timeIntervalSinceNow, worst * 1000);
        NSCAssert(bigMerged == 30000 && worst < 0.5, @"主线程卡太久");

        // 7. 取消：合并到一半取消，停在批边界
        QTForeignImportJob *cancelJob = [[QTForeignImportJob alloc] initWithWords:some backupDirectory:backups];
        cancelJob.batchSize = 1000;
        __block BOOL cancelDone = NO; __block NSUInteger cancelMerged = 0; __block BOOL wasCancelled = NO;
        cancelJob.merge = ^NSInteger(NSString *tsv, BOOL backup, NSError **mergeError) { return 1000; };
        [cancelJob startWithProgress:^(NSUInteger merged, NSUInteger total) { if (merged >= 3000) [cancelJob cancel]; }
                          completion:^(NSUInteger merged, NSError *jobError, BOOL cancelled) { cancelMerged = merged; wasCancelled = cancelled; cancelDone = YES; }];
        QTSpin(&cancelDone);
        NSCAssert(wasCancelled && cancelMerged == 3000, @"取消 %lu", (unsigned long)cancelMerged);
        // 8. 正在打拼音（引擎返回 24）时等一会儿再合并这一批
        QTForeignImportJob *waitJob = [[QTForeignImportJob alloc] initWithWords:[some subarrayWithRange:NSMakeRange(0, 10)] backupDirectory:backups];
        __block int attempts = 0; __block BOOL waitDone = NO;
        waitJob.merge = ^NSInteger(NSString *tsv, BOOL backup, NSError **mergeError) {
            if (++attempts < 3) { *mergeError = [NSError errorWithDomain:@"QuietType.UserDictionary" code:24 userInfo:nil]; return -1; }
            return 10;
        };
        [waitJob startWithProgress:^(NSUInteger merged, NSUInteger total) {} completion:^(NSUInteger merged, NSError *jobError, BOOL cancelled) {
            NSCAssert(!jobError && merged == 10, @"等打完再合并"); waitDone = YES;
        }];
        QTSpin(&waitDone);
        NSCAssert(attempts == 3, @"重试 %d", attempts);

        [engine stop];
        printf("foreign dictionary import tests passed\n");
    }
    return 0;
}
