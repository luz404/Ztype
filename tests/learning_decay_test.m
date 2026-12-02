// #73 学到的词按天衰减：真引擎回归 + 记录单测 + 压力测试（隔离目录）。
// #94（用户 12-02「照微信改」）改了最近选择这一半：热度账本里有的（升级后选过的 6 字以内的词）不再按「几天里用过」
// 定 7～30 天有效期，常用字词位置上排不排第一改由热度管（tests/learned_heat_test.m），只按容量和 365 天删；
// 账本里没有的（旧文件、整句）照旧 #73。下面改过的期望都标了「#94」。
//   1. 记录单测（注入时钟）：同一天里连着选多少次都只算 1 天（days 照记）；#94 起选过的词 7 天、23 天后照样交给 Lua，
//      365 天删；旧文件（没有 days、没有账本）照旧按 #73、撤销放回一模一样；纠错记忆（#57）30 天 / 最多 90 天（没改）。
//   2. 真引擎：构造带时间的学习文件（#94 起带热度账本），放进隔离 profile 启动引擎：1 小时前选过的「仕」排第一，
//      20 天前的「宰」不再霸占首选（「在」第一），20 天前、10 天里都选过的「沃」#94 起也不再第一（冷了）；
//      #66 切分记录按热度、#57 纠错记忆按时间；人名（非常用字词位置）40 天前选过照旧第一。
//   3. 压力：512 条最近选择 + 512 条纠错记忆全有效时，每键额外耗时 p95 ≤ 3ms；记一次选择 p95。
// 用法：learning-decay-test <engine/share> <临时 profile>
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

static double NowMs(void) {
    struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec * 1e3 + t.tv_nsec / 1e6;
}
static void Type(const char *input) {
    api->clear_composition(session);
    for (const char *p = input; *p; ++p) api->process_key(session, *p, 0);
}
static NSString *First(const char *input) {
    Type(input);
    NSString *first = nil;
    RIME_STRUCT(RimeContext, context);
    if (api->get_context(session, &context)) {
        if (context.menu.num_candidates > 0) first = @(context.menu.candidates[0].text);
        api->free_context(&context);
    }
    api->clear_composition(session);
    return first ?: @"";
}
static void WriteJSON(NSString *path, NSDictionary *object) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:object options:0 error:NULL];
    Check([data writeToFile:path atomically:YES], [NSString stringWithFormat:@"write %@", path]);
}
static NSDictionary *Entry(NSString *text, NSTimeInterval time, NSUInteger days) {
    return days ? @{@"text": text, @"time": @(time), @"days": @(days)} : @{@"text": text, @"time": @(time)};
}
// 真引擎用：连选 3 次（#48 金刚区：常用字要选够 3 次才能进前 4，这里只看时间的作用）。
static NSDictionary *Picked(NSString *text, NSTimeInterval time, NSUInteger days) {
    NSMutableDictionary *entry = [Entry(text, time, days) mutableCopy];
    entry[@"count"] = @3;
    return entry;
}
// 本地中午（离日界远，加减小时不跨天）。
static NSTimeInterval LocalNoon(NSTimeInterval around) {
    NSCalendar *calendar = NSCalendar.currentCalendar;
    NSDate *day = [calendar startOfDayForDate:[NSDate dateWithTimeIntervalSince1970:around]];
    return [day timeIntervalSince1970] + 12 * 3600;
}
static double P95(NSMutableArray<NSNumber *> *values) {
    [values sortUsingSelector:@selector(compare:)];
    return values.count ? values[(NSUInteger)(values.count * 0.95)].doubleValue : 0;
}

static void TestRecords(NSString *dir) {
    __block NSTimeInterval now = LocalNoon(NSDate.date.timeIntervalSince1970) - 60 * Day;
    NSTimeInterval (^clock)(void) = ^{ return now; };
    NSTimeInterval start = now;

    // 1a. 同一天刷 10 次：次数 10（#48 照旧），只算 1 天。#94：7 天后照样交给 Lua（0.16～0.18 build 35 是 7 天后不交）。
    NSString *path = [dir stringByAppendingPathComponent:@"burst.json"];
    QTSelectionMemory *memory = [[QTSelectionMemory alloc] initWithPath:path clock:clock];
    for (int i = 0; i < 10; ++i) { [memory recordText:@"仕" input:@"shi"]; now += 60; }
    Check([memory.serializedChoices isEqualToString:@"shi\t仕\t10\n"], @"Burst keeps the #48 count");
    NSDictionary *saved = [NSJSONSerialization JSONObjectWithData:[NSData dataWithContentsOfFile:path] options:0 error:NULL];
    Check([saved[@"entries"][@"shi"][@"days"] integerValue] == 1, @"A burst on one day counts one day");
    now = start + 7.1 * Day;
    Check([memory.serializedChoices isEqualToString:@"shi\t仕\t10\n"], @"#94: still handed to Lua after 7 days");
    memory = [[QTSelectionMemory alloc] initWithPath:path clock:clock];
    Check([memory.serializedChoices containsString:@"仕"], @"#94: still there after reopening");
    // 再选一次：算第 2 天。
    [memory recordText:@"仕" input:@"shi"];
    Check([memory.serializedChoices isEqualToString:@"shi\t仕\t11\n"], @"Picking again counts on");
    saved = [NSJSONSerialization JSONObjectWithData:[NSData dataWithContentsOfFile:path] options:0 error:NULL];
    Check([saved[@"entries"][@"shi"][@"days"] integerValue] == 2, @"Second day counted");
    now += 11.9 * Day;
    Check([memory.serializedChoices containsString:@"仕"], @"#94: used on 2 days, still there after 11.9 days");
    NSString *revision = memory.revision;
    now += 364 * Day;
    Check(!memory.serializedChoices.length && ![memory.revision isEqualToString:revision], @"#94: deleted after 365 days");

    // 1b. 10 天里都选过：20 天没用照旧有效，30 天删掉。
    now = start;
    path = [dir stringByAppendingPathComponent:@"frequent.json"];
    memory = [[QTSelectionMemory alloc] initWithPath:path clock:clock];
    for (int i = 0; i < 10; ++i) { [memory recordText:@"沃" input:@"wo"]; now += Day; }
    now -= Day;
    NSTimeInterval last = now;
    saved = [NSJSONSerialization JSONObjectWithData:[NSData dataWithContentsOfFile:path] options:0 error:NULL];
    Check([saved[@"entries"][@"wo"][@"days"] integerValue] == 10, @"Ten separate days counted");
    now = last + 20 * Day;
    Check([memory.serializedChoices isEqualToString:@"wo\t沃\t10\n"], @"Frequent use survives 20 idle days");
    now = last + 23.2 * Day;
    Check([memory.serializedChoices isEqualToString:@"wo\t沃\t10\n"], @"#94: no 23.1-day limit any more");
    now = last + 365 * Day;
    (void)memory.revision;
    memory = [[QTSelectionMemory alloc] initWithPath:path clock:clock];
    [memory recordText:@"我" input:@"ni"];
    saved = [NSJSONSerialization JSONObjectWithData:[NSData dataWithContentsOfFile:path] options:0 error:NULL];
    Check(saved[@"entries"][@"wo"] == nil, @"#94: deleted after 365 days (was 30)");

    // 1c. 旧文件（0.15，没有 days）：能读、按 1 天算，撤销放回一模一样。
    now = start;
    path = [dir stringByAppendingPathComponent:@"legacy.json"];
    NSDictionary *legacy = @{@"version": @1, @"entries": @{@"ling": Entry(@"凌", now - 3 * Day, 0),
                                                            @"lingshi": @{@"text": @"零食", @"time": @(now - 8 * Day), @"count": @5}}};
    WriteJSON(path, legacy);
    memory = [[QTSelectionMemory alloc] initWithPath:path clock:clock];
    Check([memory.serializedChoices isEqualToString:@"ling\t凌\n"], @"Old records read as one day (8-day-old one hidden, as 0.15 dropped it)");
    QTSelectionMemorySnapshot *snapshot = [memory snapshot];
    [memory recordText:@"灵" input:@"ling"];
    Check([memory restoreSnapshot:snapshot ifCurrentRevision:memory.revision], @"Undo works");
    saved = [NSJSONSerialization JSONObjectWithData:[NSData dataWithContentsOfFile:path] options:0 error:NULL];
    Check([saved[@"entries"] isEqual:legacy[@"entries"]], @"Undo restores old records byte for byte (no days added)");

    // 1d. 撤销放回 days：第二天选完马上删掉，回到「1 天」。
    path = [dir stringByAppendingPathComponent:@"undo.json"];
    now = start;
    memory = [[QTSelectionMemory alloc] initWithPath:path clock:clock];
    [memory recordText:@"仕" input:@"shi"];
    now += Day;
    snapshot = [memory snapshot];
    [memory recordText:@"仕" input:@"shi"];
    Check([memory restoreSnapshot:snapshot ifCurrentRevision:memory.revision], @"Undo second-day pick");
    saved = [NSJSONSerialization JSONObjectWithData:[NSData dataWithContentsOfFile:path] options:0 error:NULL];
    Check([saved[@"entries"][@"shi"][@"days"] integerValue] == 1 && [saved[@"entries"][@"shi"][@"time"] doubleValue] == start,
          @"Undone pick does not count as another day");

    // 1e. #57 纠错记忆：改过 1 天的 30 天有效；3 天的 63 天；90 天删掉。
    now = start;
    path = [dir stringByAppendingPathComponent:@"corrections.json"];
    QTCorrectionMemory *corrections = [[QTCorrectionMemory alloc] initWithPath:path clock:clock];
    [corrections recordText:@"唯心" input:@"wiexin"];
    for (int i = 0; i < 3; ++i) { [corrections recordText:@"拼音" input:@"pinyim"]; [corrections recordText:@"拼音" input:@"pinyim"]; now += Day; }
    now -= Day;
    revision = corrections.revision;
    now = start + 29.9 * Day;
    Check([corrections.serialized isEqualToString:@"pinyim\t拼音\nwiexin\t唯心\n"], @"Corrections valid for 30 days");
    now = start + 30.1 * Day;
    Check([corrections.serialized isEqualToString:@"pinyim\t拼音\n"] && ![corrections.revision isEqualToString:revision],
          @"One-day correction stale after 30 days");
    now = start + 2 * Day + 62.9 * Day;
    Check([corrections.serialized isEqualToString:@"pinyim\t拼音\n"], @"Three-day correction valid for 63 days");
    now = start + 2 * Day + 63.1 * Day;
    Check(!corrections.serialized.length, @"Three-day correction stale after 63 days");
    puts("PASS: burst counted as one day, #94 recent choices kept 365 days, legacy files and undo, #57 day-based decay");
}

int main(int argc, const char **argv) { @autoreleasepool {
    Check(argc == 3, @"usage: learning-decay-test share disposable-profile");
    NSString *profile = @(argv[2]);
    Check([profile containsString:@"quiettype-learning-decay."], @"Only a disposable profile is allowed");
    NSFileManager *files = NSFileManager.defaultManager;
    Check([files createDirectoryAtPath:profile withIntermediateDirectories:YES attributes:nil error:NULL], @"profile");
    TestRecords(profile);

    // ---- 2. 真引擎：学习文件放进 profile，引擎自己读、交给 Lua ----
    NSTimeInterval now = NSDate.date.timeIntervalSince1970;
    // #94：热度账本（「字母\t词」→ [最后一次选时的热度 h, 时间 t, 次数 n]）。热 = h × e^(−距上次 / 1 天) > 0.9。
    NSArray *(^heat)(double, NSTimeInterval, NSUInteger) = ^NSArray *(double h, NSTimeInterval t, NSUInteger n) {
        return @[@(h), @(t), @(n)];
    };
    WriteJSON([profile stringByAppendingPathComponent:@"quiettype_choices.json"], @{@"version": @1, @"entries": @{
        @"shi": Entry(@"仕", now - 3600, 1),              // 1 小时前选过：热，第一（#94 前是「昨天选过、次数 3」）
        @"zai": Picked(@"宰", now - 20 * Day, 1),         // 20 天前选过一天：不再霸占
        @"wo": Picked(@"沃", now - 20 * Day, 10),         // #94：20 天前，10 天里都选过，也冷了，不第一（#73 时照旧第一）
        @"ni": Picked(@"泥", now - 10 * Day, 1),          // 10 天前一天：不第一
        @"ta": Picked(@"塔", now - 3 * 3600, 1),          // 3 小时前、相隔不久选了 3 次：热度 3 × e^(−1/8) ≈ 2.6，第一
        @"ma": Entry(@"马", now - 3 * Day, 0),            // #94：3 天前选过（冷了），不第一（#73 时照旧第一）
        @"fangan|3,3": @{@"text": @"反感", @"time": @(now - 3600), @"count": @3, @"days": @3},   // #66 切分 + 热
        @"xian|2,2": Picked(@"西安", now - 20 * Day, 1),  // #66 切分记录 20 天前：不第一
        @"lingshijie": Entry(@"林师杰", now - 40 * Day, 1), // #94：人名（非常用字词位置）40 天前选过 1 次：照旧第一
    }, @"heat": @{
        @"shi\t仕": heat(1, now - 3600, 1), @"zai\t宰": heat(1, now - 20 * Day, 3), @"wo\t沃": heat(1.58, now - 20 * Day, 10),
        @"ni\t泥": heat(1, now - 10 * Day, 3), @"ta\t塔": heat(3, now - 3 * 3600, 3), @"ma\t马": heat(1, now - 3 * Day, 1),
        @"fangan\t反感": heat(1, now - 3600, 3), @"xian\t西安": heat(1, now - 20 * Day, 3),
        @"lingshijie\t林师杰": heat(1, now - 40 * Day, 1),
    }});
    WriteJSON([profile stringByAppendingPathComponent:@"quiettype_corrections.json"], @{@"version": @1, @"entries": @{
        @"wiexin": @{@"text": @"唯心", @"time": @(now - 40 * Day), @"count": @1, @"days": @1},   // 40 天前改过一次：不第一
        @"pinyim": @{@"text": @"拼音", @"time": @(now - 5 * Day), @"count": @1},                  // 旧记录 5 天前：第一
    }});
    QTRimeEngine *engine = QTRimeEngine.sharedEngine; NSError *error = nil;
    Check([engine startWithSharedDirectory:@(argv[1]) userDirectory:profile error:&error], error.description ?: @"start");
    api = engine.api;
    session = [engine createSession];
    Check(session != 0, @"Session");
    [engine prepareRankingForSession:session];
    struct { const char *input; const char *text; BOOL first; } cases[] = {
        {"shi", "仕", YES}, {"zai", "宰", NO}, {"wo", "沃", NO}, {"ni", "泥", NO}, {"ta", "塔", YES},
        {"ma", "马", NO}, {"fangan", "反感", YES}, {"xian", "西安", NO}, {"lingshijie", "林师杰", YES},
        {"wiexin", "唯心", NO}, {"pinyim", "拼音", YES},
    };
    for (size_t i = 0; i < sizeof cases / sizeof *cases; ++i) {
        NSString *first = First(cases[i].input);
        printf("{\"input\":\"%s\",\"learned\":\"%s\",\"first\":\"%s\"}\n", cases[i].input, cases[i].text, first.UTF8String);
        Check([first isEqualToString:@(cases[i].text)] == cases[i].first,
              [NSString stringWithFormat:@"%s: learned %@ first=%d, got %@", cases[i].input, @(cases[i].text), cases[i].first, first]);
    }
    // 对照：没有学习记录时，这些词原生都不是首选（排第一确实是学习记录的作用）。
    api->set_property(session, "quiet_recent_choices", "");
    api->set_property(session, "quiet_learned_corrections", "");
    for (size_t i = 0; i < sizeof cases / sizeof *cases; ++i)
        Check(![First(cases[i].input) isEqualToString:@(cases[i].text)],
              [NSString stringWithFormat:@"%s: %@ is not first without learning", cases[i].input, @(cases[i].text)]);
    [engine prepareRankingForSession:session];
    api->set_property(session, "quiet_recent_revision", "");
    api->set_property(session, "quiet_corrections_revision", "");
    [engine prepareRankingForSession:session];
    // 不霸占的那几条，原生首选照旧（不是被别的学习记录顶掉）。
    Check([First("zai") isEqualToString:@"在"] && [First("ni") isEqualToString:@"你"] && [First("wiexin") isEqualToString:@"微信"] &&
          [First("wo") isEqualToString:@"我"], @"Stale records leave the native first in place");

    // ---- 3. 压力：512 条最近选择 + 512 条纠错记忆，全有效 ----
    NSArray<NSString *> *inputs = @[@"zhongguo", @"woxianzaiyongweixin", @"nihaom", @"jiaqianggongzuo", @"natadoushuo",
                                    @"zhegejingdian", @"wiexin", @"pinyim", @"shi", @"fangan", @"xianzaikaishi", @"womenyiqiqu"];
    NSMutableString *bigChoices = [NSMutableString string], *bigCorrections = [NSMutableString string];
    for (NSUInteger i = 0; i < 512; ++i) {
        NSString *letters = [NSString stringWithFormat:@"zz%c%c%c", (char)('a' + i / 676), (char)('a' + i / 26 % 26), (char)('a' + i % 26)];
        [bigChoices appendFormat:@"%@\t词%lu\t3\n", letters, (unsigned long)i];
        [bigCorrections appendFormat:@"%@q\t错%lu\n", letters, (unsigned long)i];
    }
    // 评测输入自己的记录也放进去，确实走到排序路径。
    [bigChoices appendString:@"zhongguo\t中国\t2\nshi\t仕\n"];
    [bigCorrections appendString:@"wiexin\t微信\n"];
    NSMutableArray<NSNumber *> *extra = [NSMutableArray array];
    for (NSString *input in inputs) {
        const char *s = input.UTF8String;
        size_t n = strlen(s);
        double base[64] = {0}, full[64] = {0};
        for (int round = 0; round < 3; ++round) {
            for (int big = 0; big < 2; ++big) {
                api->set_property(session, "quiet_recent_choices", big ? bigChoices.UTF8String : "");
                api->set_property(session, "quiet_learned_corrections", big ? bigCorrections.UTF8String : "");
                api->clear_composition(session);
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
    printf("{\"stress\":\"512 recent + 512 corrections\",\"keys\":%lu,\"extra_p95_ms\":%.3f,\"extra_max_ms\":%.3f}\n",
           (unsigned long)extra.count, p95, extra.lastObject.doubleValue);
    Check(p95 <= 3.0, [NSString stringWithFormat:@"Per-key extra p95 %.3fms <= 3ms with 1024 learned records", p95]);
    // 记一次选择（宿主侧，满 512 条时重建 + 原子写盘）。
    NSString *storePath = [profile stringByAppendingPathComponent:@"stress-choices.json"];
    NSMutableDictionary *entries = [NSMutableDictionary dictionary];
    for (NSUInteger i = 0; i < 512; ++i)
        entries[[NSString stringWithFormat:@"zz%c%c%c", (char)('a' + i / 676), (char)('a' + i / 26 % 26), (char)('a' + i % 26)]] =
            @{@"text": @"词", @"time": @(now - (double)i * 3000), @"count": @2, @"days": @(1 + i % 20)};
    WriteJSON(storePath, @{@"version": @1, @"entries": entries});
    QTSelectionMemory *store = [[QTSelectionMemory alloc] initWithPath:storePath];
    NSMutableArray<NSNumber *> *recordMs = [NSMutableArray array];
    for (int i = 0; i < 200; ++i) {
        double t0 = NowMs();
        [store recordText:(i % 2 ? @"中国" : @"终果") input:@"zhongguo"];
        [recordMs addObject:@(NowMs() - t0)];
    }
    double recordP95 = P95(recordMs);
    printf("{\"stress\":\"record with 512 stored\",\"record_p95_ms\":%.3f}\n", recordP95);
    Check(recordP95 <= 3.0, [NSString stringWithFormat:@"Recording a choice p95 %.3fms <= 3ms with 512 records", recordP95]);
    api->destroy_session(session);
    puts("PASS: real engine #94 heat for recent choices and #66 patterns, names stay first, #57 day-based decay; stress latency");
    return 0;
}}
