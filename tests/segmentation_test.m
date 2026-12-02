// #60 打字中途的切分歧义：issue 里的例子、不该动的输入、学过的词 / 纠错记忆 / 置顶照旧优先、
// 选中整段上屏，以及每次按键的额外耗时（同一引擎开 / 关对照，p95 ≤ 3ms）。
// 用法：segmentation-test <engine/share> <临时 profile> [逐行拼音或 jsonl 文件（耗时用，可选）]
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
// 首选和组合的 preedit。
static NSString *First(const char *input, NSString **preedit) {
    Type(input);
    NSString *first = nil;
    RIME_STRUCT(RimeContext, context);
    if (api->get_context(session, &context)) {
        if (context.menu.num_candidates) first = @(context.menu.candidates[0].text);
        if (preedit) *preedit = context.composition.preedit ? @(context.composition.preedit) : @"";
        api->free_context(&context);
    }
    api->clear_composition(session);
    return first;
}
static int Rank(const char *input, NSString *text) {
    Type(input);
    RimeCandidateListIterator iterator = {0};
    int found = -1;
    if (api->candidate_list_begin(session, &iterator)) {
        while (api->candidate_list_next(&iterator) && iterator.index < 64)
            if ([@(iterator.candidate.text) isEqualToString:text]) { found = iterator.index; break; }
        api->candidate_list_end(&iterator);
    }
    api->clear_composition(session);
    return found;
}
static NSString *Commit(const char *input, int index) {
    Type(input);
    NSString *text = nil;
    if (api->select_candidate(session, (size_t)index)) {
        RIME_STRUCT(RimeCommit, commit);
        if (api->get_commit(session, &commit)) {
            text = commit.text ? @(commit.text) : nil;
            api->free_commit(&commit);
        }
    }
    RIME_STRUCT(RimeContext, context);
    BOOL composing = NO;
    if (api->get_context(session, &context)) {
        composing = context.composition.length > 0;
        api->free_context(&context);
    }
    api->clear_composition(session);
    return composing ? nil : text;
}
static void SetSegmentation(BOOL on) { api->set_property(session, "quiet_segmentation", on ? "" : "off"); }

static NSArray<NSString *> *LatencyInputs(NSString *projectShare, NSString *extra) {
    NSMutableArray<NSString *> *inputs = [NSMutableArray arrayWithArray:@[
        @"zhuajing", @"xiexiening", @"tamenshuoxian", @"woxianghuang", @"nihaom",
        @"woxianghuangyigegongzuo", @"xiexienindebangzhu", @"tamenshuoxianzouleyouhaoduorenzaidengni"]];
    NSString *engineDir = [projectShare stringByDeletingLastPathComponent];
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

// 逐键打一遍，记下每一键（process_key + 取候选窗）的耗时。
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

int main(int argc, const char **argv) { @autoreleasepool {
    Check(argc == 3 || argc == 4, @"usage: segmentation-test share disposable-profile [latency-inputs]");
    NSString *profile = @(argv[2]);
    Check([profile containsString:@"quiettype-segmentation."], @"Only a disposable profile is allowed");
    QTRimeEngine *engine = QTRimeEngine.sharedEngine; NSError *error = nil;
    Check([engine startWithSharedDirectory:@(argv[1]) userDirectory:profile error:&error], error.description ?: @"start");
    api = engine.api;
    session = [engine createSession];
    Check(session != 0, @"Session");
    [engine prepareRankingForSession:session];

    // ---- issue #60 的四个例子（空词库） ----
    struct { const char *input, *prefix, *preedit; } cases[] = {
        {"zhuajing", "抓紧", "zhua'jin'g"},          // 原来是「抓经」
        {"xiexiening", "谢谢您", "xie'xie'nin'g"},    // 原来是「谢谢宁」
        {"tamenshuoxian", "他们说先", "ta'men'shuo'xian"}, // 原来是「他们说西安」
        {"woxianghuang", "我想换", "wo'xiang'huan'g"}, // 原来是「我想黄」
    };
    for (size_t i = 0; i < sizeof cases / sizeof *cases; ++i) {
        NSString *preedit = nil;
        NSString *first = First(cases[i].input, &preedit);
        printf("{\"input\":\"%s\",\"first\":\"%s\",\"preedit\":\"%s\"}\n", cases[i].input, first.UTF8String, preedit.UTF8String);
        Check([first hasPrefix:@(cases[i].prefix)], [NSString stringWithFormat:@"%s first starts with %s, got %@", cases[i].input, cases[i].prefix, first]);
        Check([preedit isEqualToString:@(cases[i].preedit)], [NSString stringWithFormat:@"%s preedit %s, got %@", cases[i].input, cases[i].preedit, preedit]);
        // 关掉 #60 时是原来的样子：证明是这次改动起的作用。
        SetSegmentation(NO);
        NSString *old = First(cases[i].input, NULL);
        SetSegmentation(YES);
        Check(![old isEqualToString:first], [NSString stringWithFormat:@"%s changed by #60 (old %@)", cases[i].input, old]);
        // 原来的首选还在第一页（排第二或更后，但不丢）。
        int oldRank = Rank(cases[i].input, old);
        Check(oldRank >= 1 && oldRank < 9, [NSString stringWithFormat:@"%s old first %@ still on page 1 (rank %d)", cases[i].input, old, oldRank + 1]);
        // 选中新的首选整段上屏（候选覆盖整串输入）。
        NSString *committed = Commit(cases[i].input, 0);
        Check([committed isEqualToString:first], [NSString stringWithFormat:@"%s commits whole first %@, got %@", cases[i].input, first, committed]);
    }

    // ---- 没有歧义 / 明确切分的输入不变 ----
    struct { const char *input, *first; } same[] = {
        {"nihaom", "你好吗"}, {"xian", "先"}, {"jing", "经"}, {"zhuajin", "抓紧"}, {"zhua'jin'g", NULL},
        {"xiexie", "谢谢"}, {"tamenshuo", "他们说"},
    };
    for (size_t i = 0; i < sizeof same / sizeof *same; ++i) {
        NSString *first = First(same[i].input, NULL);
        SetSegmentation(NO);
        NSString *old = First(same[i].input, NULL);
        SetSegmentation(YES);
        printf("{\"input\":\"%s\",\"first\":\"%s\",\"off\":\"%s\"}\n", same[i].input, first.UTF8String, old.UTF8String);
        Check([first isEqualToString:old], [NSString stringWithFormat:@"%s unchanged (%@ vs %@)", same[i].input, first, old]);
        if (same[i].first) Check([first isEqualToString:@(same[i].first)], [NSString stringWithFormat:@"%s first %s", same[i].input, same[i].first]);
    }

    // ---- 学过的、记住的、置顶的照旧优先 ----
    // #57 纠错记忆：zhuajing 记住选「抓经」。
    api->set_property(session, "quiet_learned_corrections", "zhuajing\t抓经\n");
    Check([First("zhuajing", NULL) isEqualToString:@"抓经"], @"#57 remembered choice still first");
    api->set_property(session, "quiet_learned_corrections", "");
    // 最近选择（quiet_rank）。
    api->set_property(session, "quiet_recent_choices", "xiexiening\t谢谢宁\t1\n");
    Check([First("xiexiening", NULL) isEqualToString:@"谢谢宁"], @"Recent choice still first");
    api->set_property(session, "quiet_recent_choices", "");
    // 置顶规则。
    api->set_property(session, "quiet_candidate_rules", "woxianghuang\t我想黄\tpin\n");
    Check([First("woxianghuang", NULL) isEqualToString:@"我想黄"], @"Pin rule still first");
    api->set_property(session, "quiet_candidate_rules", "");
    // 用户词库：选过「抓经」以后原生首选是学过的词，不再拆。
    int index = Rank("zhuajing", @"抓经");
    Check(index > 0, @"抓经 on the menu");
    for (int i = 0; i < 3; ++i) {
        Check([Commit("zhuajing", Rank("zhuajing", @"抓经")) isEqualToString:@"抓经"], @"Commit 抓经");
    }
    NSString *learned = First("zhuajing", NULL);
    printf("{\"learned\":\"抓经\",\"first_after\":\"%s\"}\n", learned.UTF8String);
    Check([learned isEqualToString:@"抓经"], @"A word the user chose is not pushed down by #60");

    // ---- 每次按键的额外耗时 ----
    NSArray<NSString *> *inputs = LatencyInputs(@(argv[1]), argc == 4 ? @(argv[3]) : nil);
    NSMutableArray<NSNumber *> *extra = [NSMutableArray array], *extraTail = [NSMutableArray array];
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
                int mode = (r + step) % 2; // 交替先后，避免顺序偏差
                SetSegmentation(mode == 0);
                double times[256];
                TimeKeys(input, times);
                for (size_t k = 0; k < n; ++k) if (times[k] < best[mode][k]) best[mode][k] = times[k];
            }
        }
        SetSegmentation(YES);
        for (size_t k = 0; k < n; ++k) {
            double delta = best[0][k] - best[1][k];
            [extra addObject:@(delta)];
            [onTimes addObject:@(best[0][k])];
            [offTimes addObject:@(best[1][k])];
            if (input[k] == 'n' || input[k] == 'g') [extraTail addObject:@(delta)];
        }
    }
    double p95 = Percentile(extra, 0.95), p50 = Percentile(extra, 0.5), worst = Percentile(extra, 1.0);
    double tailP95 = Percentile(extraTail, 0.95);
    printf("{\"latency\":{\"inputs\":%lu,\"keys\":%lu,\"extra_p50_ms\":%.3f,\"extra_p95_ms\":%.3f,\"extra_max_ms\":%.3f,"
           "\"ng_keys\":%lu,\"ng_extra_p95_ms\":%.3f,\"on_p95_ms\":%.3f,\"off_p95_ms\":%.3f}}\n",
           (unsigned long)inputs.count, (unsigned long)extra.count, p50, p95, worst,
           (unsigned long)extraTail.count, tailP95, Percentile(onTimes, 0.95), Percentile(offTimes, 0.95));
    Check(p95 <= 3.0, [NSString stringWithFormat:@"Per-key extra time p95 %.3fms <= 3ms", p95]);
    // 只看会多查一次的键（打到 n / g）也要 ≤ 3ms。
    Check(tailP95 <= 3.0, [NSString stringWithFormat:@"n/g key extra time p95 %.3fms <= 3ms", tailP95]);
    printf("segmentation test passed\n");
    return 0;
}}
