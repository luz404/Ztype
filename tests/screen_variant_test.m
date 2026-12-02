// #82 首屏不出只换一个字的废整句（我演完乐、我演完勒、握演完了）：真引擎回归 + 每键额外耗时
// （同一引擎开 / 关 82 对照，p95 ≤ 3ms）。
// 用法：screen-variant-test <engine/share> <临时 profile> [逐行拼音或 jsonl 文件（耗时用，可选）]
#import <Foundation/Foundation.h>
#import "../src/QTRimeEngine.h"
#include <time.h>

static void Check(BOOL condition, NSString *message) {
    if (!condition) { fprintf(stderr, "FAIL: %s\n", message.UTF8String); exit(1); }
}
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
static void Off(const char *issues) { api->set_property(session, "quiet_ranking_off", issues ?: ""); }

static NSArray<NSString *> *Page(const char *input, NSString **preedit) {
    Type(input);
    NSMutableArray *page = [NSMutableArray array];
    RIME_STRUCT(RimeContext, context);
    if (api->get_context(session, &context)) {
        for (int i = 0; i < context.menu.num_candidates; ++i) [page addObject:@(context.menu.candidates[i].text)];
        if (preedit) *preedit = context.composition.preedit ? @(context.composition.preedit) : @"";
        api->free_context(&context);
    }
    api->clear_composition(session);
    return page;
}
static NSString *First(const char *input, NSString **preedit) {
    NSArray *page = Page(input, preedit);
    return page.count ? page[0] : nil;
}
// 整个候选列表里某个候选的位置（最多看 64 个），没有返回 -1。
static int IndexOf(const char *input, NSString *text) {
    Type(input);
    RimeCandidateListIterator iterator = {0};
    int found = -1;
    if (api->candidate_list_begin(session, &iterator)) {
        while (api->candidate_list_next(&iterator) && iterator.index < 64)
            if (!strcmp(iterator.candidate.text, text.UTF8String)) { found = iterator.index; break; }
        api->candidate_list_end(&iterator);
    }
    api->clear_composition(session);
    return found;
}
static NSString *Join(NSArray *page) { return [page componentsJoinedByString:@" "]; }

static void TimeKeys(const char *input, double *out) {
    api->clear_composition(session);
    size_t n = strlen(input);
    for (size_t i = 0; i < n; ++i) {
        double t0 = NowMs();
        api->process_key(session, input[i], 0);
        RIME_STRUCT(RimeContext, context);
        if (api->get_context(session, &context)) api->free_context(&context);
        out[i] = NowMs() - t0;
    }
    api->clear_composition(session);
}
static double Percentile(NSMutableArray<NSNumber *> *values, double p) {
    if (!values.count) return 0;
    [values sortUsingSelector:@selector(compare:)];
    NSUInteger index = (NSUInteger)(p * (values.count - 1) + 0.5);
    return values[index].doubleValue;
}
static NSArray<NSString *> *LatencyInputs(NSString *share, NSString *extra) {
    NSMutableArray<NSString *> *inputs = [NSMutableArray arrayWithArray:@[
        @"woyanwanle", @"woxianghetiandele", @"nihaom", @"bixudea", @"xiangjinglininh", @"tasho",
        @"tuijianninquguanqianjieyo", @"zhegejingdia", @"woxianghuang", @"zhuajing"]];
    NSString *engineDir = [share stringByDeletingLastPathComponent];
    for (NSString *name in @[@"sentence_cases.json", @"sentence_holdout_cases.json"]) {
        NSData *data = [NSData dataWithContentsOfFile:[engineDir stringByAppendingPathComponent:name]];
        NSDictionary *json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
        for (NSDictionary *item in json[@"cases"]) if ([item[@"input"] isKindOfClass:NSString.class]) [inputs addObject:item[@"input"]];
    }
    if (extra) {
        NSString *raw = [NSString stringWithContentsOfFile:extra encoding:NSUTF8StringEncoding error:NULL];
        Check(raw != nil, @"Latency input file readable");
        [inputs removeAllObjects];
        for (NSString *line in [raw componentsSeparatedByString:@"\n"]) {
            if (!line.length) continue;
            if ([line hasPrefix:@"{"]) {
                NSDictionary *row = [NSJSONSerialization JSONObjectWithData:[line dataUsingEncoding:NSUTF8StringEncoding] options:0 error:NULL];
                if ([row[@"input"] isKindOfClass:NSString.class]) [inputs addObject:row[@"input"]];
            } else {
                [inputs addObject:line];
            }
        }
    }
    return inputs;
}

int main(int argc, const char **argv) { @autoreleasepool {
    Check(argc == 3 || argc == 4, @"usage: screen-variant-test share disposable-profile [latency-inputs]");
    NSString *profile = @(argv[2]);
    Check([profile containsString:@"quiettype-screen-variant."], @"Only a disposable profile is allowed");
    QTRimeEngine *engine = QTRimeEngine.sharedEngine; NSError *error = nil;
    Check([engine startWithSharedDirectory:@(argv[1]) userDirectory:profile error:&error], error.description ?: @"start");
    api = engine.api;
    session = [engine createSession];
    Check(session != 0, @"Session");
    [engine prepareRankingForSession:session];
    Off(NULL);

    // ---- #82 和首选只差一个字的整句挪到首屏后面 ----
    // 用户 12-01 截图：woyanwanle 首屏「我演完了 我演完乐 我演完勒 握演完了 沃衍 我…」。
    struct { const char *input, *first; const char *variants[4]; const char *stay; } cases[] = {
        // 12-01 按用户反馈收了「验完」：「我验完了」进首屏第 2，「握演完了」本来就被挤出首屏，不再当本例的废变体。
        {"woyanwanle", "我演完了", {"我演完乐", "我演完勒", NULL, NULL}, "我验完了"},
        // 用户 12-01 第二条：差不止一个字的整句（我想和田的了）留在首屏。
        {"woxianghetiandele", "我想和提案的了", {"我想和提案的乐", "我想和提案的勒", NULL, NULL}, "我想和田的了"},
    };
    for (size_t i = 0; i < sizeof cases / sizeof *cases; ++i) {
        NSArray<NSString *> *on = Page(cases[i].input, NULL);
        Off("82");
        NSArray<NSString *> *off = Page(cases[i].input, NULL);
        Off(NULL);
        printf("{\"issue\":82,\"input\":\"%s\",\"on\":\"%s\",\"off\":\"%s\"}\n", cases[i].input, Join(on).UTF8String, Join(off).UTF8String);
        Check([on.firstObject isEqualToString:@(cases[i].first)] && [off.firstObject isEqualToString:on.firstObject],
              [NSString stringWithFormat:@"#82 %s first stays %s (%@ / %@)", cases[i].input, cases[i].first, on.firstObject, off.firstObject]);
        Check(on.count == off.count, @"#82 keeps the page size");
        for (int k = 0; k < 4 && cases[i].variants[k]; ++k) {
            NSString *variant = @(cases[i].variants[k]);
            Check([off containsObject:variant], [NSString stringWithFormat:@"#82 fixture: %@ on page 1 when off (%@)", variant, off]);
            Check(![on containsObject:variant], [NSString stringWithFormat:@"#82 %@ leaves page 1 (%@)", variant, on]);
            int index = IndexOf(cases[i].input, variant);
            Check(index >= 9, [NSString stringWithFormat:@"#82 %@ still selectable after page 1 (index %d)", variant, index]);
        }
        if (cases[i].stay) Check([on containsObject:@(cases[i].stay)], [NSString stringWithFormat:@"#82 %s keeps %s on page 1 (%@)", cases[i].input, cases[i].stay, on]);
        // 首屏剩下的整句都和首选不只差一个字（废变体全走了）。
        for (NSUInteger k = 1; k < on.count; ++k) {
            NSString *a = on.firstObject, *b = on[k];
            if (a.length != b.length || a.length < 3) continue;
            if (cases[i].stay && [b isEqualToString:@(cases[i].stay)]) continue;  // 指定留下的（我验完了：差一个字但是常用词，不是废变体）
            NSUInteger differ = 0;
            for (NSUInteger c = 0; c < a.length; ++c) if ([a characterAtIndex:c] != [b characterAtIndex:c]) ++differ;
            Check(differ != 1, [NSString stringWithFormat:@"#82 %s: no one-character sentence variant left on page 1 (%@)", cases[i].input, b]);
        }
    }
    // 常见互换（他 / 她）、打字中途最后一个字是下一个词开头（我家还 / 我家孩、…沟通和 / …沟通合）的变体留在首屏：
    // 评测集里这些变体常常就是标准答案。
    struct { const char *input, *stay; } stay[] = {
        {"tachuleshiyimingyanyuanzhiwaihaishiyiming", "她除了是一名演员之外还是一名"},
        {"wojiahai", "我家孩"},
        {"jiaqiangyuguojitiyuzuzhidegoutonghe", "加强与国际体育组织的沟通合"},
    };
    for (size_t i = 0; i < sizeof stay / sizeof *stay; ++i) {
        NSArray<NSString *> *on = Page(stay[i].input, NULL);
        printf("{\"stay\":\"%s\",\"on\":\"%s\"}\n", stay[i].input, Join(on).UTF8String);
        Check([on containsObject:@(stay[i].stay)], [NSString stringWithFormat:@"#82 keeps %s on page 1 (%@)", stay[i].stay, on]);
    }
    // ---- 不动：末简（你好吗 / 你好嘛 是词库词，不是整句）、#74 #75、打完的词、单音节 ----
    const char *keep[] = {"nihaom", "nihaoma", "bixudea", "xiangjinglininh", "tasho", "ni", "de", "zhuajing",
                          "zhegejingdia", "woxianghuang", "tuijianninquguanqianjieyo", "jidiandaoshanghaine"};
    for (size_t i = 0; i < sizeof keep / sizeof *keep; ++i) {
        NSArray<NSString *> *on = Page(keep[i], NULL);
        Off("82");
        NSArray<NSString *> *off = Page(keep[i], NULL);
        Off(NULL);
        printf("{\"keep\":\"%s\",\"on\":\"%s\"}\n", keep[i], Join(on).UTF8String);
        Check([on.firstObject isEqualToString:off.firstObject], [NSString stringWithFormat:@"#82 leaves the first of %s alone (%@ vs %@)", keep[i], on.firstObject, off.firstObject]);
    }
    Check([First("nihaom", NULL) isEqualToString:@"你好吗"], @"nihaom first 你好吗");
    NSArray<NSString *> *nihaom = Page("nihaom", NULL);
    Off("82");
    Check([nihaom isEqualToArray:Page("nihaom", NULL)], @"#82 nihaom page unchanged (你好嘛 你好么 are words, not sentences)");
    Off(NULL);
    Check([First("bixudea", NULL) isEqualToString:@"必须的啊"], @"bixudea first 必须的啊");
    // 最近选择、#57 纠错记忆、置顶仍然优先（首选由它们定，#82 只看第 2～9 位）。
    api->set_property(session, "quiet_recent_choices", "woyanwanle\t我演完乐\t3\n");
    Check([First("woyanwanle", NULL) isEqualToString:@"我演完乐"], @"#82: recent choice (page-2 variant) still first");
    api->set_property(session, "quiet_recent_choices", "");
    api->set_property(session, "quiet_learned_corrections", "woyanwanle\t我演完勒\n");
    Check([First("woyanwanle", NULL) isEqualToString:@"我演完勒"], @"#82: #57 remembered correction still first");
    api->set_property(session, "quiet_learned_corrections", "");
    api->set_property(session, "quiet_candidate_rules", "woyanwanle\t我演完乐\tpin\n");
    Check([First("woyanwanle", NULL) isEqualToString:@"我演完乐"], @"#82: pin rule still first");
    api->set_property(session, "quiet_candidate_rules", "");
    // 首选是最近选择换上来的变体（我演完乐）时，原来分数最高的「我演完了」留在首屏。
    api->set_property(session, "quiet_recent_choices", "woyanwanle\t我演完乐\t3\n");
    NSArray<NSString *> *recent = Page("woyanwanle", NULL);
    api->set_property(session, "quiet_recent_choices", "");
    printf("{\"issue\":82,\"recent\":\"%s\"}\n", Join(recent).UTF8String);
    Check([recent containsObject:@"我演完了"], [NSString stringWithFormat:@"#82 higher-scored 我演完了 stays on page 1 after a recent variant (%@)", recent]);
    // 挪到后面的变体照样能选、整段上屏（放最后：上屏会学进用户词库）。
    {
        int index = IndexOf("woyanwanle", @"我演完乐");
        Type("woyanwanle");
        Check(index >= 9 && api->select_candidate(session, (size_t)index), @"#82 select a moved variant");
        RIME_STRUCT(RimeCommit, commit);
        NSString *committed = nil;
        if (api->get_commit(session, &commit)) { committed = commit.text ? @(commit.text) : nil; api->free_commit(&commit); }
        api->clear_composition(session);
        Check([committed isEqualToString:@"我演完乐"], [NSString stringWithFormat:@"#82 moved variant commits 我演完乐, got %@", committed]);
    }

    // ---- 每次按键的额外耗时（82 开 vs 关，其他照旧开） ----
    NSArray<NSString *> *inputs = LatencyInputs(@(argv[1]), argc == 4 ? @(argv[3]) : nil);
    NSMutableArray<NSNumber *> *extra = [NSMutableArray array];
    NSMutableArray<NSNumber *> *onTimes = [NSMutableArray array], *offTimes = [NSMutableArray array];
    const int reps = 3;
    for (NSString *item in inputs) {
        const char *input = item.UTF8String;
        size_t n = strlen(input);
        if (!n || n > 256) continue;
        double best[2][256];
        for (int m = 0; m < 2; ++m) for (size_t k = 0; k < n; ++k) best[m][k] = 1e9;
        for (int r = 0; r < reps; ++r) {
            for (int step = 0; step < 2; ++step) {
                int mode = (r + step) % 2;
                Off(mode == 0 ? NULL : "82");
                double times[256];
                TimeKeys(input, times);
                for (size_t k = 0; k < n; ++k) if (times[k] < best[mode][k]) best[mode][k] = times[k];
            }
        }
        Off(NULL);
        for (size_t k = 0; k < n; ++k) {
            [extra addObject:@(best[0][k] - best[1][k])];
            [onTimes addObject:@(best[0][k])];
            [offTimes addObject:@(best[1][k])];
        }
    }
    double p95 = Percentile(extra, 0.95);
    printf("{\"latency\":{\"inputs\":%lu,\"keys\":%lu,\"extra_p50_ms\":%.3f,\"extra_p95_ms\":%.3f,\"extra_max_ms\":%.3f,"
           "\"on_p95_ms\":%.3f,\"off_p95_ms\":%.3f}}\n",
           (unsigned long)inputs.count, (unsigned long)extra.count, Percentile(extra, 0.5), p95, Percentile(extra, 1.0),
           Percentile(onTimes, 0.95), Percentile(offTimes, 0.95));
    Check(p95 <= 3.0, [NSString stringWithFormat:@"#82 per-key extra time p95 %.3fms <= 3ms", p95]);
    printf("screen variant test passed\n");
    return 0;
}}
