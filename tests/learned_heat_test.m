// #94 学过的词照微信按热度排：记录单测（注入时钟）+ 真引擎场景（宿主时钟可拨）+ 压力。
//   1. 热度账本（QTSelectionMemory）：再选 = 旧热度 × e^(−间隔/1 天) + 1；突发热度 = 旧 × e^(−间隔/10 秒) + 1（连按照样加热度和次数）；
//      365 天删；撤销放回一模一样；「遗忘」一起删；旧文件（没有账本）不补、它的最近选择照 #73 有效期；
//      账本里有的最近选择不套 #73 有效期；坏数据不读；长串不记；最多 1024 条。
//   2. 真引擎（和输入法同一套宿主 + Lua）：
//      选 1 次 → 立刻第 1（zhidao 直道，原来第 12）；
//      同样的词 3 天不用 → 对常用词退到第 2（yijing 意境：已经 第 1、意境 第 2）；
//      误选 1 次错词（shihou 事后）→ 一天后时候回第 1；
//      突发打折：隔 1 秒连选，选 1 次当下打折（不第 1）、选 2 次第 1（tamen 她们）；1 秒一次选 3 次和隔 1 分钟选 3 次
//      （shijie 视界）撑得一样久（20 小时、1 天仍第 1，3 天都退下）；
//      人名选 1 次 → 30 天后仍第 1（lingshijie 林师杰，常用词不在这个位置）；
//      冷了也留在首屏前 5（直道 30 天后）；quiet_ranking_off=94 退回 #48（选 1 次不进前 4）。
//   3. 压力：512 条最近选择 + 1024 条热度全在时，每键额外耗时 p95 ≤ 3ms；记一次选择 p95 ≤ 3ms。
// 用法：learned-heat-test <engine/share> <临时 profile>
#import <Foundation/Foundation.h>
#import "../src/QTRimeEngine.h"
#import "../src/QTSelectionMemory.h"
#include <time.h>

static void Check(BOOL condition, NSString *message) {
    if (!condition) { fprintf(stderr, "FAIL: %s\n", message.UTF8String); exit(1); }
}
static const NSTimeInterval Day = 86400;
static RimeApi *api;
static RimeSessionId session;
static QTRimeEngine *engine;
static NSTimeInterval offset = 0;   // 宿主时钟比真实时间快多少秒

static double NowMs(void) {
    struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec * 1e3 + t.tv_nsec / 1e6;
}
static double P95(NSMutableArray<NSNumber *> *values) {
    [values sortUsingSelector:@selector(compare:)];
    return values.count ? values[(NSUInteger)(values.count * 0.95)].doubleValue : 0;
}
static NSDictionary *Saved(NSString *path) {
    return [NSJSONSerialization JSONObjectWithData:[NSData dataWithContentsOfFile:path] options:0 error:NULL];
}
// 账本里「字母\t词」那一行的 [h, t, n]（宿主交给 Lua 的格式）。
static NSArray<NSString *> *HeatLine(QTSelectionMemory *memory, NSString *letters, NSString *text) {
    NSString *prefix = [NSString stringWithFormat:@"%@\t%@\t", letters, text];
    for (NSString *line in [memory.serializedHeat componentsSeparatedByString:@"\n"])
        if ([line hasPrefix:prefix]) return [[line substringFromIndex:prefix.length] componentsSeparatedByString:@"\t"];
    return nil;
}

static void TestRecords(NSString *dir) {
    __block NSTimeInterval now = 1790000000;
    NSTimeInterval (^clock)(void) = ^{ return now; };
    NSTimeInterval start = now;

    // 1a. 10 秒内连按 3 次：热度 1、次数 3；隔 1 分钟选 3 次：热度 ≈ 3。
    NSString *path = [dir stringByAppendingPathComponent:@"heat.json"];
    QTSelectionMemory *memory = [[QTSelectionMemory alloc] initWithPath:path clock:clock];
    for (int i = 0; i < 3; ++i) { [memory recordText:@"她们" input:@"tamen"]; now += 1; }
    NSArray *line = HeatLine(memory, @"tamen", @"她们");
    Check(line && fabs([line[0] doubleValue] - (1 + exp(-1 / Day) + exp(-2 / Day))) < 1e-3 && [line[2] integerValue] == 3 &&
          fabs([line[3] doubleValue] - (1 + exp(-0.1) + exp(-0.2))) < 1e-3, @"Burst of 3 within 3 s: heat and picks add up like WeChat; spur 2.72");
    for (int i = 0; i < 3; ++i) { now += 60; [memory recordText:@"视界" input:@"shijie"]; }
    line = HeatLine(memory, @"shijie", @"视界");
    Check(line && fabs([line[0] doubleValue] - (1 + exp(-60 / Day) + exp(-120 / Day))) < 1e-3, @"Three picks a minute apart: heat ≈ 3");
    Check(fabs([line[1] doubleValue] - now) < 0.1 && fabs([line[3] doubleValue] - (1 + exp(-6) + exp(-12))) < 1e-3,
          @"Heat line carries the last pick time; picks a minute apart leave almost no spur");
    // 隔 1 天再选：e^−1 + 1。
    now += Day;
    [memory recordText:@"视界" input:@"shijie"];
    line = HeatLine(memory, @"shijie", @"视界");
    Check(fabs([line[0] doubleValue] - (1 + exp(-1) * (1 + exp(-60 / Day) + exp(-120 / Day)))) < 1e-3, @"Heat decays by e^-1 per day before +1");
    // 改选别的词不动别的词的热度（最近选择照旧换成新的）。
    [memory recordText:@"世界" input:@"shijie"];
    Check(HeatLine(memory, @"shijie", @"视界") && HeatLine(memory, @"shijie", @"世界"), @"Picking another word keeps the first word's heat");
    Check([memory.serializedChoices containsString:@"shijie\t世界"] && ![memory.serializedChoices containsString:@"视界"], @"Recent choice replaced");
    // 长串（整句）不进账本，最近选择照记。
    [memory recordText:@"我想喝甜的了" input:@"woxianghetiandele"];
    [memory recordText:@"我想喝点甜的了" input:@"woxianghediantiandele"];
    Check(HeatLine(memory, @"woxianghetiandele", @"我想喝甜的了") && !HeatLine(memory, @"woxianghediantiandele", @"我想喝点甜的了") &&
          [memory.serializedChoices containsString:@"我想喝点甜的了"], @"Only words up to 6 characters get heat");

    // 1b. 持久化；账本里有的最近选择 30 天后照样交给 Lua（不套 #73 的 7 天）；365 天一起删，revision 跟着变。
    memory = [[QTSelectionMemory alloc] initWithPath:path clock:clock];
    Check(HeatLine(memory, @"tamen", @"她们") && HeatLine(memory, @"shijie", @"视界"), @"Heat persists across reopening");
    now = start + 3 + 30 * Day;
    Check(HeatLine(memory, @"tamen", @"她们") && [memory.serializedChoices containsString:@"tamen\t她们"],
          @"Heat and its recent choice kept after 30 days");
    // 整句（不进账本）照 #73：选过 1 天的 7 天后不交给 Lua。
    Check(![memory.serializedChoices containsString:@"我想喝点甜的了"], @"A sentence without heat follows #73 (gone from Lua after 7 days)");
    NSString *revision = memory.revision;
    now = start + 3 + 365 * Day;
    Check(!HeatLine(memory, @"tamen", @"她们") && ![memory.serializedChoices containsString:@"她们"] &&
          ![memory.revision isEqualToString:revision], @"Heat and recent choice dropped after 365 days, revision changes");

    // 1c. 撤销放回账本一模一样；「遗忘」一起删。
    now = start + 40 * Day;
    path = [dir stringByAppendingPathComponent:@"undo.json"];
    memory = [[QTSelectionMemory alloc] initWithPath:path clock:clock];
    [memory recordText:@"直道" input:@"zhidao"];
    NSDictionary *before = Saved(path);
    now += 60;
    QTSelectionMemorySnapshot *snapshot = [memory snapshot];
    [memory recordText:@"直道" input:@"zhidao"];
    Check([memory restoreSnapshot:snapshot ifCurrentRevision:memory.revision], @"Undo");
    Check([Saved(path) isEqual:before], @"Undo restores heat and recent choice byte for byte");
    [memory removeText:@"直道" input:@"zhidao"];
    Check(!HeatLine(memory, @"zhidao", @"直道") && !Saved(path)[@"heat"][@"zhidao\t直道"], @"Forget removes heat too");

    // 1d. 0.18 build 35 以前的文件（没有账本）：不补账本（这些词照 #48 次数规则排，升级当天排序不变），
    //     最近选择照 #73 有效期；撤销放回一模一样。
    path = [dir stringByAppendingPathComponent:@"legacy.json"];
    NSDictionary *legacy = @{@"version": @1, @"entries": @{
        @"shihou": @{@"text": @"事后", @"time": @(now - 3600), @"count": @4, @"days": @2},
        @"fangan|3,3": @{@"text": @"反感", @"time": @(now - 2 * Day)},
        @"weitian": @{@"text": @"魏甜", @"time": @(now - 20 * Day)}}};
    [[NSJSONSerialization dataWithJSONObject:legacy options:0 error:NULL] writeToFile:path atomically:YES];
    memory = [[QTSelectionMemory alloc] initWithPath:path clock:clock];
    Check(!memory.serializedHeat.length, @"Legacy file: no heat seeded");
    Check([memory.serializedChoices isEqualToString:@"fangan|3,3\t反感\nshihou\t事后\t4\n"], @"Legacy recent choices follow #73 (20-day one kept on disk, not handed to Lua)");
    snapshot = [memory snapshot];
    [memory recordText:@"时候" input:@"shihou"];
    Check([memory restoreSnapshot:snapshot ifCurrentRevision:memory.revision], @"Undo on a legacy file");
    Check([Saved(path)[@"entries"] isEqual:legacy[@"entries"]], @"Undo on a legacy file restores the entries exactly");

    // 1e. 坏数据不读；容量 1024，最旧的先删。
    path = [dir stringByAppendingPathComponent:@"bad.json"];
    NSDictionary *bad = @{@"version": @1, @"entries": @{}, @"heat": @{
        @"zhidao\t直道": @[@1, @(now - 60), @2], @"zhidao\t知道": @[@"x", @(now), @1], @"ZHI\t知": @[@1, @(now), @1],
        @"nimen\t你门": @[@1, @(now + Day), @1], @"yijing\t意境": @{@"h": @1}, @"keyi\t可以": @[@(-1), @(now), @1]}};
    [[NSJSONSerialization dataWithJSONObject:bad options:0 error:NULL] writeToFile:path atomically:YES];
    memory = [[QTSelectionMemory alloc] initWithPath:path clock:clock];
    Check([memory.serializedHeat componentsSeparatedByString:@"\n"].count == 2 && HeatLine(memory, @"zhidao", @"直道"),
          [NSString stringWithFormat:@"Only the valid heat record is read: %@", memory.serializedHeat]);
    for (int i = 0; i < 1030; ++i) {
        NSString *letters = [NSString stringWithFormat:@"zz%c%c%c", (char)('a' + i / 676), (char)('a' + i / 26 % 26), (char)('a' + i % 26)];
        [memory recordText:@"词" input:letters];
        now += 11;
    }
    NSUInteger lines = [memory.serializedHeat componentsSeparatedByString:@"\n"].count - 1;
    Check(lines == 1024 && !HeatLine(memory, @"zhidao", @"直道") && !HeatLine(memory, @"zzaaa", @"词") && HeatLine(memory, @"zzaag", @"词") && HeatLine(memory, @"zzbmm", @"词"),
          [NSString stringWithFormat:@"Capacity 1024, oldest dropped (%lu)", (unsigned long)lines]);
    puts("PASS: heat ledger: decay, burst spur, 365-day drop, #73 only without heat, persistence, undo, forget, legacy files, bad data, capacity");
}

// ---- 真引擎：和输入法里一样，开始打字前宿主交最近选择 / 热度 / 现在的时间 ----
static NSArray<NSString *> *Candidates(NSString *input, NSUInteger limit) {
    api->clear_composition(session);
    [engine prepareRankingForSession:session];
    for (const char *p = input.UTF8String; *p; ++p) api->process_key(session, *p, 0);
    NSMutableArray *list = [NSMutableArray array];
    RimeCandidateListIterator it = {0};
    if (api->candidate_list_begin(session, &it)) {
        while (api->candidate_list_next(&it) && list.count < limit) [list addObject:@(it.candidate.text)];
        api->candidate_list_end(&it);
    }
    return list;
}
static NSString *First(NSString *input) {
    NSArray *list = Candidates(input, 1);
    api->clear_composition(session);
    return list.firstObject ?: @"";
}
static NSUInteger Rank(NSString *input, NSString *text) {
    NSArray *list = Candidates(input, 30);
    api->clear_composition(session);
    NSUInteger index = [list indexOfObject:text];
    return index == NSNotFound ? 0 : index + 1;
}
// 选词上屏：librime 学习 + 宿主记录（QTInputController refreshClient 里的那一步）。
static void Pick(NSString *input, NSString *text) {
    NSArray *list = Candidates(input, 200);
    NSUInteger index = [list indexOfObject:text];
    Check(index != NSNotFound, [NSString stringWithFormat:@"%@ selectable for %@", text, input]);
    Check(api->select_candidate(session, index), @"select");
    RIME_STRUCT(RimeCommit, commit);
    Check(api->get_commit(session, &commit) && !strcmp(commit.text, text.UTF8String), @"commit");
    api->free_commit(&commit);
    [engine recordSelectedText:text input:input session:session];
    api->clear_composition(session);
}
static void Advance(NSTimeInterval seconds) { offset += seconds; }

int main(int argc, const char **argv) { @autoreleasepool {
    Check(argc == 3, @"usage: learned-heat-test share disposable-profile");
    NSString *profile = @(argv[2]);
    Check([profile containsString:@"quiettype-learned-heat."], @"Only a disposable profile is allowed");
    Check([NSFileManager.defaultManager createDirectoryAtPath:profile withIntermediateDirectories:YES attributes:nil error:NULL], @"profile");
    TestRecords(profile);

    engine = QTRimeEngine.sharedEngine; NSError *error = nil;
    NSString *user = [profile stringByAppendingPathComponent:@"rime"];
    Check([engine startWithSharedDirectory:@(argv[1]) userDirectory:user error:&error], error.description ?: @"start");
    // 宿主时钟可拨：换成同一个文件、带时钟的 QTSelectionMemory（引擎的 _selectionMemory 是私有的，测试里用 KVC 换）。
    QTSelectionMemory *memory = [[QTSelectionMemory alloc] initWithPath:[user stringByAppendingPathComponent:@"quiettype_choices.json"]
                                                                  clock:^NSTimeInterval { return NSDate.date.timeIntervalSince1970 + offset; }];
    [engine setValue:memory forKey:@"selectionMemory"];
    api = engine.api;
    session = [engine createSession];
    Check(session != 0, @"Session");

    // 起点：没学过时的名次（确认下面「排第一」确实是学习的作用）。
    struct { NSString *input, *word, *native; } words[] = {
        {@"zhidao", @"直道", @"知道"}, {@"yijing", @"意境", @"已经"}, {@"shihou", @"事后", @"时候"},
        {@"tamen", @"她们", @"他们"}, {@"shijie", @"视界", @"世界"}, {@"lingshijie", @"林师杰", @"令世界"},
    };
    for (size_t i = 0; i < sizeof words / sizeof *words; ++i) {
        Check([First(words[i].input) isEqualToString:words[i].native],
              [NSString stringWithFormat:@"Fixture: %@ first for %@ before learning, got %@", words[i].native, words[i].input, First(words[i].input)]);
        printf("{\"input\":\"%s\",\"word\":\"%s\",\"rank_before\":%lu}\n", words[i].input.UTF8String, words[i].word.UTF8String,
               (unsigned long)Rank(words[i].input, words[i].word));
    }
    // #48 对照（quiet_ranking_off=94）：选 1 次的直道不进前 4。
    Pick(@"zhidao", @"直道");
    Advance(60);
    api->set_property(session, "quiet_ranking_off", "94");
    NSUInteger legacyRank = Rank(@"zhidao", @"直道");
    api->set_property(session, "quiet_ranking_off", "");
    Check(legacyRank >= 5, [NSString stringWithFormat:@"#48 control: one pick stays out of the first four (%lu)", (unsigned long)legacyRank]);
    // 选 1 次 → 立刻第 1。
    Check([First(@"zhidao") isEqualToString:@"直道"], @"One pick: 直道 first right away");
    Pick(@"yijing", @"意境");
    Pick(@"shihou", @"事后");
    Pick(@"lingshijie", @"林师杰");
    // 突发打折：隔 1 秒连选，当下打折——选 1 次 1 秒后还不是第 1（第 2～3），选 2 次就第 1。
    Pick(@"tamen", @"她们"); Advance(1);
    NSUInteger burstRank = Rank(@"tamen", @"她们");
    printf("{\"burst\":\"1 pick, 1 s later\",\"tamen_first\":\"%s\",\"她们\":%lu}\n", First(@"tamen").UTF8String, (unsigned long)burstRank);
    Check(burstRank >= 2 && burstRank <= 3, @"Burst: one pick, 1 s later, not first yet (WeChat: 2-3 picks at 1 s)");
    Pick(@"tamen", @"她们"); Advance(1);
    Check([First(@"tamen") isEqualToString:@"她们"], @"Burst: two picks 1 s apart, first");
    Pick(@"tamen", @"她们"); Advance(1);
    for (int i = 0; i < 3; ++i) { Pick(@"shijie", @"视界"); Advance(60); }
    Check([First(@"yijing") isEqualToString:@"意境"] && [First(@"shihou") isEqualToString:@"事后"] &&
          [First(@"tamen") isEqualToString:@"她们"] && [First(@"shijie") isEqualToString:@"视界"] &&
          [First(@"lingshijie") isEqualToString:@"林师杰"], @"Fresh picks are first");
    Advance(20 * 3600);
    NSString *tamen = First(@"tamen"), *shijie = First(@"shijie");
    printf("{\"after\":\"20h\",\"tamen_burst3\":\"%s\",\"shijie_spaced3\":\"%s\"}\n", tamen.UTF8String, shijie.UTF8String);
    Check([tamen isEqualToString:@"她们"] && [shijie isEqualToString:@"视界"],
          @"3 picks 1 s apart last as long as 3 picks a minute apart: both first after 20 hours");
    // 误选 1 次错词 → 一天后正确词回第 1（错词留在首屏）。
    Advance(Day - 20 * 3600);
    NSUInteger shihouRank = Rank(@"shihou", @"事后");
    printf("{\"after\":\"1d\",\"shihou_first\":\"%s\",\"事后\":%lu}\n", First(@"shihou").UTF8String, (unsigned long)shihouRank);
    Check([First(@"shihou") isEqualToString:@"时候"] && shihouRank >= 2 && shihouRank <= 4, @"A wrong pick: 时候 first again after a day");
    Check([First(@"tamen") isEqualToString:@"她们"] && [First(@"shijie") isEqualToString:@"视界"], @"Both 3-pick words still first after a day");
    // 3 天不用 → 对常用词退到第 2。
    Advance(2 * Day);
    NSUInteger yijingRank = Rank(@"yijing", @"意境");
    printf("{\"after\":\"3d\",\"yijing_first\":\"%s\",\"意境\":%lu}\n", First(@"yijing").UTF8String, (unsigned long)yijingRank);
    Check([First(@"yijing") isEqualToString:@"已经"] && yijingRank == 2, @"Unused for 3 days: 已经 first, 意境 second");
    Check([First(@"tamen") isEqualToString:@"他们"] && [First(@"shijie") isEqualToString:@"世界"], @"Both 3-pick words back to second after 3 days");
    // 30 天后：人名仍第 1；直道冷了，留在前 5。
    Advance(27 * Day + 3600);
    NSUInteger zhidaoRank = Rank(@"zhidao", @"直道");
    printf("{\"after\":\"30d\",\"lingshijie\":\"%s\",\"直道\":%lu}\n", First(@"lingshijie").UTF8String, (unsigned long)zhidaoRank);
    Check([First(@"lingshijie") isEqualToString:@"林师杰"], @"A name picked once: still first after 30 days");
    Check([First(@"zhidao") isEqualToString:@"知道"] && zhidaoRank >= 2 && zhidaoRank <= 5, @"Cold after 30 days: 知道 first, 直道 on the first five");
    // 再选一次又热：第 1。
    Pick(@"yijing", @"意境");
    Advance(60);
    Check([First(@"yijing") isEqualToString:@"意境"], @"Picking again makes it hot again");
    puts("PASS: real engine: one pick first, 3 idle days second, wrong pick back after a day, burst discounted now but not later, names stay first");

    // ---- 3. 压力：512 条最近选择 + 1024 条热度 ----
    NSArray<NSString *> *inputs = @[@"zhongguo", @"woxianzaiyongweixin", @"nihaom", @"jiaqianggongzuo", @"natadoushuo",
                                    @"zhegejingdian", @"shi", @"fangan", @"xianzaikaishi", @"womenyiqiqu", @"zhidao", @"yijing"];
    NSMutableString *bigChoices = [NSMutableString string], *bigHeat = [NSMutableString string];
    double nowSeconds = floor(NSDate.date.timeIntervalSince1970 + offset);
    for (NSUInteger i = 0; i < 1024; ++i) {
        NSString *letters = [NSString stringWithFormat:@"zz%c%c%c", (char)('a' + i / 676), (char)('a' + i / 26 % 26), (char)('a' + i % 26)];
        if (i < 512) [bigChoices appendFormat:@"%@\t词%lu\t3\n", letters, (unsigned long)i];
        [bigHeat appendFormat:@"%@\t词%lu\t1.0000\t%.0f\t2\t1.0000\n", letters, (unsigned long)i, nowSeconds - (double)i * 600];
    }
    [bigChoices appendString:@"zhongguo\t中国\t2\nshi\t仕\nzhidao\t直道\n"];
    [bigHeat appendFormat:@"shi\t仕\t1.0000\t%.0f\t1\nzhidao\t直道\t1.0000\t%.0f\t3\nyijing\t意境\t2.0000\t%.0f\t5\n",
                          nowSeconds - 60, nowSeconds - 2 * Day, nowSeconds - 3600];
    NSMutableArray<NSNumber *> *extra = [NSMutableArray array];
    for (NSString *input in inputs) {
        const char *s = input.UTF8String;
        size_t n = strlen(s);
        double base[64] = {0}, full[64] = {0};
        for (int round = 0; round < 3; ++round) {
            for (int big = 0; big < 2; ++big) {
                api->clear_composition(session);
                api->set_property(session, "quiet_recent_choices", big ? bigChoices.UTF8String : "");
                api->set_property(session, "quiet_learned_heat", big ? bigHeat.UTF8String : "");
                api->set_property(session, "quiet_learned_now", [NSString stringWithFormat:@"%.0f", nowSeconds].UTF8String);
                for (size_t k = 0; k < n && k < 64; ++k) {
                    double t0 = NowMs();
                    api->process_key(session, s[k], 0);
                    RIME_STRUCT(RimeContext, context);
                    if (api->get_context(session, &context)) api->free_context(&context);
                    double ms = NowMs() - t0;
                    double *slot = big ? &full[k] : &base[k];
                    if (round == 0 || ms < *slot) *slot = ms;
                }
                api->clear_composition(session);
            }
        }
        for (size_t k = 0; k < n && k < 64; ++k) [extra addObject:@(full[k] - base[k])];
    }
    double p95 = P95(extra);
    printf("{\"stress\":\"512 recent + 1024 heat\",\"keys\":%lu,\"extra_p95_ms\":%.3f,\"extra_max_ms\":%.3f}\n",
           (unsigned long)extra.count, p95, extra.lastObject.doubleValue);
    Check(p95 <= 3.0, [NSString stringWithFormat:@"Per-key extra p95 %.3fms <= 3ms with 512 recent + 1024 heat", p95]);
    // 记一次选择：512 条最近选择 + 1024 条热度都满时（重建 + 原子写盘）。
    NSString *storePath = [profile stringByAppendingPathComponent:@"stress-choices.json"];
    NSMutableDictionary *entries = [NSMutableDictionary dictionary], *heat = [NSMutableDictionary dictionary];
    for (NSUInteger i = 0; i < 1024; ++i) {
        NSString *letters = [NSString stringWithFormat:@"zz%c%c%c", (char)('a' + i / 676), (char)('a' + i / 26 % 26), (char)('a' + i % 26)];
        if (i < 512) entries[letters] = @{@"text": @"词", @"time": @(nowSeconds - (double)i * 3000), @"count": @2, @"days": @(1 + i % 20)};
        heat[[letters stringByAppendingString:@"\t词"]] = @[@1.5, @(nowSeconds - (double)i * 1500), @2, @1.2];
    }
    [[NSJSONSerialization dataWithJSONObject:@{@"version": @1, @"entries": entries, @"heat": heat} options:0 error:NULL]
        writeToFile:storePath atomically:YES];
    QTSelectionMemory *store = [[QTSelectionMemory alloc] initWithPath:storePath];
    NSMutableArray<NSNumber *> *recordMs = [NSMutableArray array];
    for (int i = 0; i < 200; ++i) {
        double t0 = NowMs();
        [store recordText:(i % 2 ? @"中国" : @"终果") input:@"zhongguo"];
        [recordMs addObject:@(NowMs() - t0)];
    }
    double recordP95 = P95(recordMs);
    printf("{\"stress\":\"record with 512 recent + 1024 heat stored\",\"record_p95_ms\":%.3f}\n", recordP95);
    Check(recordP95 <= 3.0, [NSString stringWithFormat:@"Recording a choice p95 %.3fms <= 3ms", recordP95]);
    api->destroy_session(session);
    puts("PASS: stress latency");
    return 0;
}}
