// #91 导入词次数虚高：导入按 1 次写；一次性修复的规则（纯函数）和真引擎上的端到端（先备份、只改小、不动 t、只跑一次、
// 打字中途等一等、上次没改完接着改）。用自己造的数据和隔离的词库目录，不读真实用户数据。
#import "../src/QTImportCountRepair.h"
#import "../src/QTForeignDictionary.h"
#import "../src/QTPinyinReading.h"
#import "../src/QTRimeEngine.h"

static void QTSpin(BOOL *done) { while (!*done) [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]]; }

// ---- 造微信输入法的 LevelDB 日志（同 foreign_dictionary_test.m）----
static void QTAppendVarint(NSMutableData *data, uint64_t value) {
    do { uint8_t byte = value & 0x7f; value >>= 7; if (value) byte |= 0x80; [data appendBytes:&byte length:1]; } while (value);
}
static void QTAppendLE(NSMutableData *data, uint64_t value, int bytes) {
    for (int i = 0; i < bytes; i++) { uint8_t b = (value >> (8 * i)) & 0xff; [data appendBytes:&b length:1]; }
}
static NSData *QTWeTypeValue(NSString *text, uint16_t count) {
    NSData *utf8 = [text dataUsingEncoding:NSUTF8StringEncoding];
    NSMutableData *plain = [NSMutableData dataWithLength:51];
    uint8_t *d = plain.mutableBytes;
    d[0] = utf8.length >> 8; d[1] = utf8.length & 0xff; d[2] = count >> 8; d[3] = count & 0xff; d[38] = 0x3f;
    [plain appendData:utf8];
    NSMutableData *value = [NSMutableData dataWithLength:plain.length];
    for (NSUInteger i = 0; i < plain.length; i++) ((uint8_t *)value.mutableBytes)[i] = ((const uint8_t *)plain.bytes)[i] + 6;
    const uint8_t tail[] = {0x30, 0, 0, 0, 0x5a, 0xa5, 0x5a, 0xa5};
    [value appendBytes:tail length:8];
    return value;
}
static NSData *QTLogFile(NSArray<NSArray *> *operations) {
    NSMutableData *batch = [NSMutableData data], *file = [NSMutableData data];
    QTAppendLE(batch, 1, 8); QTAppendLE(batch, operations.count, 4);
    for (NSArray *op in operations) {
        NSData *key = [op[0] dataUsingEncoding:NSUTF8StringEncoding];
        uint8_t kind = 1; [batch appendBytes:&kind length:1];
        QTAppendVarint(batch, key.length); [batch appendData:key];
        QTAppendVarint(batch, [op[1] length]); [batch appendData:op[1]];
    }
    uint8_t type = 1;
    QTAppendLE(file, 0, 4); QTAppendLE(file, batch.length, 2); [file appendBytes:&type length:1]; [file appendData:batch];
    return file;
}

// ---- 快照 ----
static NSString *QTSnapshot(NSArray<NSArray *> *rows) {   // @[拼音, 词, c, t]
    NSMutableString *s = [NSMutableString stringWithString:@"# Rime user dictionary\n#@/db_name\tquiet_pinyin\n#@/tick\t1000\n"];
    for (NSArray *r in rows) [s appendFormat:@"%@ \t%@\tc=%@ d=1 t=%@\n", r[0], r[1], r[2], r[3]];
    return s;
}
static NSDictionary *QTEntries(NSString *root, NSString *name, NSArray<NSArray *> *rows) {
    NSString *path = [root stringByAppendingPathComponent:name];
    [QTSnapshot(rows) writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    return [QTImportCountRepair entriesFromSnapshotAtPath:path];
}

static NSInteger QTC(NSDictionary *entries, NSString *key) { return ((QTUserDBEntry *)entries[key]).count; }
static unsigned long long QTT(NSDictionary *entries, NSString *key) { return ((QTUserDBEntry *)entries[key]).tick; }

// ---- 真引擎：打拼音、选词 ----
static NSInteger QTPick(RimeApi *api, const char *input, NSString *text, NSUInteger times) {
    NSInteger index = -1;
    for (NSUInteger n = 0; n < MAX(times, (NSUInteger)1); n++) {
        RimeSessionId s = api->create_session(); api->select_schema(s, "quiet_pinyin");
        for (const char *p = input; *p; p++) api->process_key(s, *p, 0);
        RimeCandidateListIterator it = {0}; index = -1;
        if (api->candidate_list_begin(s, &it)) {
            while (api->candidate_list_next(&it)) {
                if (!strcmp(it.candidate.text, text.UTF8String)) { index = it.index; break; }
                if (it.index >= 100) break;
            }
            api->candidate_list_end(&it);
        }
        if (times && index >= 0) {
            api->select_candidate(s, (size_t)index);
            RIME_STRUCT(RimeCommit, commit); if (api->get_commit(s, &commit)) api->free_commit(&commit);
            api->process_key(s, 0xff53, 0);   // 把这次学习提交进词库
        }
        api->destroy_session(s);
    }
    return index;
}
static NSDictionary<NSString *, QTUserDBEntry *> *QTSnapshotOf(QTRimeEngine *engine, NSString *root) {
    NSURL *url = [NSURL fileURLWithPath:[root stringByAppendingPathComponent:[NSUUID.UUID.UUIDString stringByAppendingString:@".userdb.txt"]]];
    NSError *error;
    NSCAssert([engine performDictionaryOperation:@"backup" URL:url backupURL:nil error:&error] >= 0, @"%@", error);
    NSDictionary *entries = [QTImportCountRepair entriesFromSnapshotAtPath:url.path];
    [NSFileManager.defaultManager removeItemAtURL:url error:NULL];
    return entries;
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        QTPinyinReadingSetTablePath([[@(__FILE__) stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"../Resources/Pinyin/phrase_readings.txt"]);
        NSCAssert(argc == 3, @"shared-dir isolated-dir");
        NSString *root = @(argv[2]);
        NSFileManager *fm = NSFileManager.defaultManager;
        [fm createDirectoryAtPath:root withIntermediateDirectories:YES attributes:nil error:NULL];

        // 1. 导入按 1 次写（微信的次数只用来挑词）
        NSString *tsv = [QTForeignDictionary rimeTSVForWords:@[[[QTForeignWord alloc] initWithText:@"直道" code:@"zhi dao" count:100],
                                                               [[QTForeignWord alloc] initWithText:@"你门" code:@"ni men" count:5000]]];
        NSCAssert([tsv isEqualToString:@"你门\tni men\t1\n直道\tzhi dao\t1\n"], @"导入写 1 次：%@", tsv);
        printf("PASS 导入按 1 次写\n");

        // 2. 规则（纯函数）
        NSDictionary *baseline = QTEntries(root, @"baseline.txt", @[
            @[@"ni men", @"你们", @94, @500], @[@"zhi dao", @"知道", @49, @400], @[@"shi hou", @"时候", @69, @300],
            @[@"an li", @"案例", @3, @200], @[@"wan", @"万", @84, @450], @[@"bai pi shu", @"白皮书", @0, @100]]);
        NSDictionary *current = QTEntries(root, @"current.txt", @[
            @[@"ni men", @"你们", @94, @500],          // 没导入：不动
            @[@"zhi dao", @"知道", @49, @400],
            @[@"zhi dao", @"直道", @100, @0],          // t=0：导入后没选过 → 1
            @[@"ni men", @"你门", @102, @900],         // 导入 100 后又选了 2 次 → 1+2
            @[@"shi hou", @"事后", @103, @901],        // 导入 100 后又选了 3 次 → 1+3
            @[@"shi hou", @"时候", @70, @902],         // 原来 69，导入 ≤69，之后真选 1 次 → 不动
            @[@"an li", @"案例", @25, @200],           // t 和备份一样：导入抬上去的 → 3
            @[@"wan", @"万", @123, @903],              // 原来 84：导入抬到 100 后又选 23 次 → 84+23
            @[@"bai pi shu", @"白皮书", @32, @100],    // 备份里 c=0：→ 1（0 写不进去）
            @[@"hao de", @"好的", @7, @904],           // 导入后才学的新词，微信里没有：不动
            @[@"yi qi", @"一期", @2, @0],              // t=0、2 次：→ 1
            @[@"de", @"的", @1, @0],                   // 已经是 1
            @[@"bu yao", @"不要", @-3, @0],            // 删掉的
            @[@"ABC", @"坏键", @50, @0]]);             // 不是规范拼音：不碰
        NSDictionary *weType = @{@"zhi dao \t直道": @100, @"ni men \t你门": @150, @"shi hou \t事后": @100, @"shi hou \t时候": @12,
                                 @"an li \t案例": @25, @"wan \t万": @100, @"bai pi shu \t白皮书": @32, @"yi qi \t一期": @2};
        QTImportCountRepairStats *stats = [QTImportCountRepairStats new];
        NSDictionary *targets = [QTImportCountRepair targetsForCurrent:current baseline:baseline weType:weType stats:stats];
        NSDictionary *expected = @{@"zhi dao \t直道": @1, @"ni men \t你门": @3, @"shi hou \t事后": @4, @"an li \t案例": @3,
                                   @"wan \t万": @107, @"bai pi shu \t白皮书": @1, @"yi qi \t一期": @1};
        NSCAssert([targets isEqualToDictionary:expected], @"有备份、有微信次数：%@", targets);
        NSCAssert([stats.mode isEqualToString:@"baseline+wetype"] && stats.untouched == 4 && stats.chosen == 3 && stats.examined == 14, @"统计");
        printf("PASS 有导入前备份 + 微信次数\n");
        // 读不到微信词库：导入后又选过的只改 ≥100 的（超出 100 的算真选的）
        targets = [QTImportCountRepair targetsForCurrent:current baseline:baseline weType:nil stats:nil];
        expected = @{@"zhi dao \t直道": @1, @"ni men \t你门": @3, @"shi hou \t事后": @4, @"an li \t案例": @3,
                     @"wan \t万": @107, @"bai pi shu \t白皮书": @1, @"yi qi \t一期": @1};
        NSCAssert([targets isEqualToDictionary:expected], @"有备份、没有微信次数：%@", targets);
        // 微信里没有的不算导入的（好的 7 次留着）；有备份时 c ≤ b 的不动
        NSCAssert(!targets[@"hao de \t好的"] && !targets[@"shi hou \t时候"] && !targets[@"ni men \t你们"], @"真学的不动");
        printf("PASS 有导入前备份、读不到微信词库\n");
        // 没有导入前备份：只改 t=0 且 ≥3 的
        targets = [QTImportCountRepair targetsForCurrent:current baseline:nil weType:weType stats:stats];
        NSCAssert(([targets isEqualToDictionary:@{@"zhi dao \t直道": @1}] && [stats.mode isEqualToString:@"no-baseline"]), @"没有备份：%@", targets);
        printf("PASS 没有导入前备份只改 t=0 且 ≥3\n");
        NSString *targetTSV = [QTImportCountRepair tsvForTargets:@{@"zhi dao \t直道": @1, @"ni men \t你门": @3}];
        NSCAssert([targetTSV isEqualToString:@"你门\tni men\t3\n直道\tzhi dao\t1\n"], @"TSV");

        // 导入前备份：最老的 quiet_pinyin-*.userdb.txt，不算修复自己做的备份
        NSString *backupProbe = [root stringByAppendingPathComponent:@"probe-backups"];
        [fm createDirectoryAtPath:backupProbe withIntermediateDirectories:YES attributes:nil error:NULL];
        NSArray *names = @[@"quiet_pinyin-before-count-repair-1.userdb.txt", @"quiet_pinyin-OLD.userdb.txt", @"quiet_pinyin-NEW.userdb.txt", @"other.txt"];
        for (NSUInteger i = 0; i < names.count; i++) {
            NSString *path = [backupProbe stringByAppendingPathComponent:names[i]];
            [@"x" writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL];
            [fm setAttributes:@{NSFileModificationDate: [NSDate dateWithTimeIntervalSince1970:1000 + i * 100]} ofItemAtPath:path error:NULL];
        }
        NSCAssert([[QTImportCountRepair baselineSnapshotInDirectory:backupProbe].lastPathComponent isEqualToString:@"quiet_pinyin-OLD.userdb.txt"], @"最老的导入前备份");
        printf("PASS 找导入前备份\n");

        // 3. 真引擎：照 0.13～0.18 的做法导入（写次数），再修
        QTRimeEngine *engine = QTRimeEngine.sharedEngine;
        NSString *profile = [root stringByAppendingPathComponent:@"QuietType"];
        NSString *backups = [profile stringByAppendingPathComponent:@"Dictionary Backups"];
        NSError *error;
        NSCAssert([engine startWithSharedDirectory:@(argv[1]) userDirectory:[profile stringByAppendingPathComponent:@"rime"] error:&error], @"%@", error);
        RimeApi *api = engine.api;
        NSURL *probe = [NSURL fileURLWithPath:[root stringByAppendingPathComponent:@"probe.tsv"]];
        NSCAssert([engine performDictionaryOperation:@"export" URL:probe backupURL:nil error:&error] >= 0, @"%@", error);   // 关掉引擎自己的会话
        // 导入前：用户真选过的
        NSCAssert(QTPick(api, "nimen", @"你们", 6) >= 0 && QTPick(api, "zhidao", @"知道", 4) >= 0 && QTPick(api, "shihou", @"时候", 6) >= 0, @"训练");
        // 旧版导入：先备份，再把微信的次数写进去
        [fm createDirectoryAtPath:backups withIntermediateDirectories:YES attributes:nil error:NULL];
        NSURL *oldImport = [NSURL fileURLWithPath:[root stringByAppendingPathComponent:@"old-import.tsv"]];
        [@"你门\tni men\t100\n直道\tzhi dao\t100\n事后\tshi hou\t100\n知道\tzhi dao\t30\n时候\tshi hou\t2\n" writeToURL:oldImport atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        NSURL *baselineURL = [NSURL fileURLWithPath:[backups stringByAppendingPathComponent:@"quiet_pinyin-0000.userdb.txt"]];
        NSCAssert([engine performDictionaryOperation:@"merge" URL:oldImport backupURL:baselineURL error:&error] == 5, @"%@", error);
        [@"{\"asked\":[\"wetype\"]}" writeToFile:[profile stringByAppendingPathComponent:@"foreign-dictionary-import.json"] atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        // 导入后：用户选了几次错词（选一次 t 就更新），错词就排到第 1，之后按空格越滚越高
        QTPick(api, "nimen", @"你门", 3); QTPick(api, "shihou", @"事后", 3);
        NSInteger wrongShihou = QTPick(api, "shihou", @"事后", 0);
        NSCAssert(wrongShihou == 0, @"复现：事后排第 1（%ld）", (long)wrongShihou);
        NSDictionary *before = QTSnapshotOf(engine, root);
        NSCAssert(QTC(before, @"ni men \t你门") == 103 && QTC(before, @"shi hou \t事后") == 103 && QTT(before, @"zhi dao \t直道") == 0 &&
                  QTC(before, @"zhi dao \t知道") == 30, @"导入后的词库 %@", before);
        printf("PASS 复现：shihou→事后（旧导入写 100，之后又选了 3 次）\n");
        // 微信词库（读得到）
        NSString *weTypeDirectory = [root stringByAppendingPathComponent:@"WeType"];
        NSString *db = [weTypeDirectory stringByAppendingPathComponent:@"userDict/v5/1"];
        [fm createDirectoryAtPath:db withIntermediateDirectories:YES attributes:nil error:NULL];
        [@"MANIFEST-000001\n" writeToFile:[db stringByAppendingPathComponent:@"CURRENT"] atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        [QTLogFile(@[@[@"!v2u!ni,men", QTWeTypeValue(@"你门", 150)], @[@"!v2u!zhi,dao", QTWeTypeValue(@"直道", 100)],
                     @[@"!v2u!shi,hou", QTWeTypeValue(@"事后", 100)], @[@"!v2u!zhi,dao", QTWeTypeValue(@"知道", 30)]])
            writeToFile:[db stringByAppendingPathComponent:@"000003.log"] atomically:YES];
        NSCAssert([[QTImportCountRepair weTypeCountsFromDirectory:weTypeDirectory][@"ni men \t你门"] integerValue] == 150, @"读微信次数");

        // 修：批大小 2，第一批遇到「别的窗口还有没打完的拼音」等一下
        QTImportCountRepair.startDelay = 0; QTImportCountRepair.batchSize = 2; QTImportCountRepair.pause = 0.01;
        NSMutableArray<NSString *> *operations = [NSMutableArray array];
        __block BOOL busyOnce = YES; __block double worst = 0;
        QTImportCountRepair.operation = ^NSInteger(NSString *operation, NSURL *url, NSError **operationError) {
            if ([operation isEqualToString:@"recount"] && busyOnce) {
                busyOnce = NO; [operations addObject:@"busy"];
                *operationError = [NSError errorWithDomain:@"QuietType.UserDictionary" code:24 userInfo:nil];
                return -1;
            }
            if ([operation isEqualToString:@"recount"]) {
                // 改之前必须已经有完整备份
                NSArray *made = [[fm contentsOfDirectoryAtPath:backups error:NULL] filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"SELF BEGINSWITH 'quiet_pinyin-before-count-repair-'"]];
                NSCAssert(made.count == 1, @"先备份再改");
            }
            [operations addObject:operation];
            CFAbsoluteTime begin = CFAbsoluteTimeGetCurrent();
            NSInteger result = [engine performDictionaryOperation:operation URL:url backupURL:nil error:operationError];
            worst = MAX(worst, CFAbsoluteTimeGetCurrent() - begin);
            return result;
        };
        __block BOOL done = NO, ran = NO; __block NSUInteger changed = 0; __block NSError *repairError = nil;
        [QTImportCountRepair runIfNeededWithStateDirectory:profile backupDirectory:backups weTypeDirectory:weTypeDirectory
                                                completion:^(BOOL didRun, NSUInteger count, NSError *e) { ran = didRun; changed = count; repairError = e; done = YES; }];
        QTSpin(&done);
        NSCAssert(ran && !repairError && changed == 4, @"修了 %lu 条：%@", (unsigned long)changed, repairError);
        NSCAssert([operations isEqualToArray:(@[@"backup", @"busy", @"recount", @"recount"])], @"先备份、等打完、分两批：%@", operations);
        NSDictionary *after = QTSnapshotOf(engine, root);
        NSDictionary *want = @{@"ni men \t你门": @4, @"shi hou \t事后": @4, @"zhi dao \t直道": @1, @"zhi dao \t知道": @4,
                               @"ni men \t你们": @6, @"shi hou \t时候": @6};
        for (NSString *key in want) NSCAssert(QTC(after, key) == [want[key] integerValue], @"%@ 应为 %@：%ld", key, want[key], (long)QTC(after, key));
        for (NSString *key in before) NSCAssert(QTT(after, key) == QTT(before, key), @"t 不变：%@", key);
        NSCAssert(after.count == before.count, @"没删词");
        printf("PASS 修复：你门 103→4 事后 103→4 直道 100→1 知道 30→4，你们 6 / 时候 6 不动，t 不变，主线程上最长一次词库操作 %.1f 毫秒\n", worst * 1000);
        NSCAssert(QTPick(api, "nimen", @"你们", 0) == 0 && QTPick(api, "zhidao", @"知道", 0) == 0 && QTPick(api, "shihou", @"时候", 0) == 0, @"修好后首选");
        printf("PASS 修好后 nimen→你们 zhidao→知道 shihou→时候\n");
        NSString *backupName = nil;
        for (NSString *name in [fm contentsOfDirectoryAtPath:backups error:NULL]) if ([name hasPrefix:@"quiet_pinyin-before-count-repair-"]) backupName = name;
        NSDictionary *saved = [QTImportCountRepair entriesFromSnapshotAtPath:[backups stringByAppendingPathComponent:backupName]];
        NSCAssert(QTC(saved, @"ni men \t你门") == 103, @"备份里是修之前的");
        NSDictionary *state = [NSJSONSerialization JSONObjectWithData:[NSData dataWithContentsOfFile:[profile stringByAppendingPathComponent:@"import-count-repair.json"]] options:0 error:NULL];
        NSCAssert([state[@"status"] isEqual:@"done"] && [state[@"mode"] isEqual:@"baseline+wetype"] && [state[@"backup"] isEqual:backupName], @"%@", state);
        NSCAssert(![fm fileExistsAtPath:[profile stringByAppendingPathComponent:@"import-count-repair-targets.tsv"]], @"做完删目标文件");
        printf("PASS 先备份（备份里是修之前的次数）、记了做完\n");

        // 只跑一次
        [operations removeAllObjects]; done = NO;
        [QTImportCountRepair runIfNeededWithStateDirectory:profile backupDirectory:backups weTypeDirectory:weTypeDirectory
                                                completion:^(BOOL didRun, NSUInteger count, NSError *e) { ran = didRun; done = YES; }];
        QTSpin(&done);
        NSCAssert(!ran && operations.count == 0, @"做过的不再做");
        printf("PASS 标记后不再跑\n");

        // 上次改到一半：按记下的目标接着改（目标是绝对值，重复改不会越改越小）
        NSMutableDictionary *half = [state mutableCopy]; half[@"status"] = @"applying";
        [[NSJSONSerialization dataWithJSONObject:half options:0 error:NULL] writeToFile:[profile stringByAppendingPathComponent:@"import-count-repair.json"] atomically:YES];
        [@"你门\tni men\t4\n事后\tshi hou\t4\n" writeToFile:[profile stringByAppendingPathComponent:@"import-count-repair-targets.tsv"] atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        [operations removeAllObjects]; done = NO;
        [QTImportCountRepair runIfNeededWithStateDirectory:profile backupDirectory:backups weTypeDirectory:weTypeDirectory
                                                completion:^(BOOL didRun, NSUInteger count, NSError *e) { ran = didRun; changed = count; repairError = e; done = YES; }];
        QTSpin(&done);
        NSDictionary *resumed = QTSnapshotOf(engine, root);
        NSCAssert(ran && !repairError && [operations isEqualToArray:@[@"recount"]] && QTC(resumed, @"ni men \t你门") == 4 && QTC(resumed, @"shi hou \t事后") == 4, @"接着改：%@", operations);
        printf("PASS 改到一半的下次接着改\n");

        // 新的导入（这次的代码）：按 1 次写，原来有的词次数不变
        QTForeignImportJob *job = [[QTForeignImportJob alloc] initWithWords:@[[[QTForeignWord alloc] initWithText:@"意境" code:@"yi jing" count:100],
            [[QTForeignWord alloc] initWithText:@"你们" code:@"ni men" count:3]] backupDirectory:backups];
        done = NO;
        [job startWithProgress:^(NSUInteger merged, NSUInteger total) {} completion:^(NSUInteger merged, NSError *e, BOOL cancelled) { NSCAssert(!e, @"%@", e); done = YES; }];
        QTSpin(&done);
        NSDictionary *imported = QTSnapshotOf(engine, root);
        NSCAssert(QTC(imported, @"yi jing \t意境") == 1 && QTT(imported, @"yi jing \t意境") == 0 && QTC(imported, @"ni men \t你们") == 6, @"新导入 %@", imported);
        printf("PASS 新导入写 1 次（意境 100→1），已有的你们 6 不变\n");

        // 从没导入过（没有备份、没有导入记录）：不备份、不改，直接记做完
        NSString *fresh = [root stringByAppendingPathComponent:@"fresh"];
        [operations removeAllObjects]; done = NO;
        [QTImportCountRepair runIfNeededWithStateDirectory:fresh backupDirectory:[fresh stringByAppendingPathComponent:@"Dictionary Backups"] weTypeDirectory:nil
                                                completion:^(BOOL didRun, NSUInteger count, NSError *e) { ran = didRun; done = YES; }];
        QTSpin(&done);
        state = [NSJSONSerialization JSONObjectWithData:[NSData dataWithContentsOfFile:[fresh stringByAppendingPathComponent:@"import-count-repair.json"]] options:0 error:NULL];
        NSCAssert(!ran && operations.count == 0 && [state[@"status"] isEqual:@"done"] && [state[@"mode"] isEqual:@"none"], @"没导入过：%@", state);
        printf("PASS 没导入过的不动\n");

        // 备份失败：一个字都不改，也不记做完（下次再试）
        NSString *failing = [root stringByAppendingPathComponent:@"failing"];
        [fm createDirectoryAtPath:failing withIntermediateDirectories:YES attributes:nil error:NULL];
        [@"{}" writeToFile:[failing stringByAppendingPathComponent:@"foreign-dictionary-import.json"] atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        [operations removeAllObjects]; done = NO;
        QTImportCountRepair.operation = ^NSInteger(NSString *operation, NSURL *url, NSError **operationError) {
            [operations addObject:operation];
            *operationError = [NSError errorWithDomain:@"QuietType.UserDictionary" code:11 userInfo:@{NSLocalizedDescriptionKey: @"备份失败"}];
            return -1;
        };
        [QTImportCountRepair runIfNeededWithStateDirectory:failing backupDirectory:[failing stringByAppendingPathComponent:@"Dictionary Backups"] weTypeDirectory:nil
                                                completion:^(BOOL didRun, NSUInteger count, NSError *e) { repairError = e; done = YES; }];
        QTSpin(&done);
        NSCAssert(repairError && [operations isEqualToArray:@[@"backup"]] &&
                  ![fm fileExistsAtPath:[failing stringByAppendingPathComponent:@"import-count-repair.json"]], @"备份失败不改：%@", operations);
        printf("PASS 备份失败就不改、下次再试\n");

        // recount 不接受 0（librime 会让词停在删除状态）
        NSURL *zero = [NSURL fileURLWithPath:[root stringByAppendingPathComponent:@"zero.tsv"]];
        [@"你门\tni men\t0\n" writeToURL:zero atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        NSCAssert([engine performDictionaryOperation:@"recount" URL:zero backupURL:nil error:&error] < 0 && error.code == 25, @"目标 0 拒绝");
        printf("PASS 目标 0 拒绝\n");
        [engine stop];
        printf("RESULT PASS import-count-repair\n");
    }
    return 0;
}
