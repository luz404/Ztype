// #74 末段已是合法音节但没打完时按补全排、#75 首屏拼凑句超额又没有整句可换时让位给前半截的词：
// 真引擎回归 + 每键额外耗时（同一引擎开 / 关 74,75 对照，p95 ≤ 3ms）。
// 用法：rank-tail-test <engine/share> <临时 profile> [逐行拼音或 jsonl 文件（耗时用，可选）]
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
        @"xiangjinglininha", @"xiangjinglininh", @"bowugua", @"ninha", @"nihaoma", @"bixudea",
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
    Check(argc == 3 || argc == 4, @"usage: rank-tail-test share disposable-profile [latency-inputs]");
    NSString *profile = @(argv[2]);
    Check([profile containsString:@"quiettype-rank-tail."], @"Only a disposable profile is allowed");
    QTRimeEngine *engine = QTRimeEngine.sharedEngine; NSError *error = nil;
    Check([engine startWithSharedDirectory:@(argv[1]) userDirectory:profile error:&error], error.description ?: @"start");
    api = engine.api;
    session = [engine createSession];
    Check(session != 0, @"Session");
    [engine prepareRankingForSession:session];
    Off(NULL);

    // #75 放在 #74 前面测：#74 的上屏会把「向经理您好」学进用户词库，拼凑句就不出了。
    // ---- #75 超额的简拼拼凑句没有整句可换时，让位给前半截的词条 ----
    // xiangjinglininh：原来第 2–4 位是 喜爱那个经理您好 相近管理您好 下那个经理您好（简拼拼凑），
    // 微信首屏是 向经理您好 向经理 向井理 香精…。照微信一条都不留，都换成前半截的词，
    // 被换下的排在首屏后面（还能翻页选到）。首选不动、页大小不变。
    {
        NSArray<NSString *> *on = Page("xiangjinglininh", NULL);
        Off("75");
        NSArray<NSString *> *off = Page("xiangjinglininh", NULL);
        Off(NULL);
        printf("{\"issue\":75,\"input\":\"xiangjinglininh\",\"on\":\"%s\",\"off\":\"%s\"}\n", Join(on).UTF8String, Join(off).UTF8String);
        Check([on.firstObject isEqualToString:@"向经理您好"] && [on.firstObject isEqualToString:off.firstObject], @"#75 never moves the first candidate");
        Check(on.count == off.count, @"#75 keeps the page size");
        Check([off containsObject:@"相近管理您好"] && [off containsObject:@"下那个经理您好"], [NSString stringWithFormat:@"#75 fixture: jp sentences on page 1 when off (%@)", off]);
        Check(![on containsObject:@"相近管理您好"] && ![on containsObject:@"下那个经理您好"], [NSString stringWithFormat:@"#75 extra jp sentences leave page 1 (%@)", on]);
        // 用户 12-01 定照微信：首屏第 2–9 位一条拼凑句都不留（有前半截的词可让时）。
        Check(![on containsObject:@"喜爱那个经理您好"], [NSString stringWithFormat:@"#75 no jp sentence left on page 1 like WeChat (%@)", on]);
        NSUInteger word = [on indexOfObject:@"向经理"];
        Check(word != NSNotFound && word <= 2, [NSString stringWithFormat:@"#75 向经理 moves up to the top 3 (%@)", on]);
        Check([on containsObject:@"向井理"] && [on containsObject:@"香精"], [NSString stringWithFormat:@"#75 more partial words on page 1 (%@)", on]);
        for (NSString *moved in @[@"相近管理您好", @"下那个经理您好"]) {
            int index = IndexOf("xiangjinglininh", moved);
            Check(index >= 9, [NSString stringWithFormat:@"#75 %@ still selectable after page 1 (index %d)", moved, index]);
        }
        // 选前半截的词照旧只上屏那一段，剩下的继续打。
        int index = (int)[on indexOfObject:@"向经理"];
        Type("xiangjinglininh");
        Check(api->select_candidate(session, (size_t)index), @"#75 select 向经理");
        RIME_STRUCT(RimeContext, context);
        BOOL composing = NO;
        if (api->get_context(session, &context)) {
            composing = context.composition.length > 0;
            api->free_context(&context);
        }
        api->clear_composition(session);
        Check(composing, @"#75 partial word leaves the rest of the input composing");
    }
    // 有整句可换时仍然按 #64 换整句（tasho 他受 排在拼凑句前面）。
    {
        NSArray<NSString *> *on = Page("tasho", NULL);
        printf("{\"issue\":75,\"input\":\"tasho\",\"on\":\"%s\"}\n", Join(on).UTF8String);
        NSUInteger whole = [on indexOfObject:@"他受"];
        Check(whole != NSNotFound && whole <= 2, [NSString stringWithFormat:@"#64 tasho: 他受 still moves up (%@)", on]);
    }

    // ---- #74 末段是合法音节但没打完：补全成更长的音节排第一，原首选第二，输入框只显示打了的字母 ----
    struct { const char *input, *first, *preedit, *old; } extend[] = {
        {"xiangjinglininha", "向经理您好", "xiang'jing'li'nin'ha", "想经历您哈"},  // 用户 12-01 截图
        {"bowugua", "博物馆", "bo'wu'gua", "博物挂"},
        {"ninha", "您好", "nin'ha", "您哈"},
    };
    for (size_t i = 0; i < sizeof extend / sizeof *extend; ++i) {
        NSString *preedit = nil;
        NSArray<NSString *> *page = Page(extend[i].input, &preedit);
        Off("74");
        NSString *old = First(extend[i].input, NULL);
        Off(NULL);
        printf("{\"issue\":74,\"input\":\"%s\",\"page\":\"%s\",\"preedit\":\"%s\",\"off\":\"%s\"}\n",
               extend[i].input, Join(page).UTF8String, preedit.UTF8String, old.UTF8String);
        Check([page.firstObject isEqualToString:@(extend[i].first)], [NSString stringWithFormat:@"#74 %s first %s, got %@", extend[i].input, extend[i].first, page.firstObject]);
        Check([preedit isEqualToString:@(extend[i].preedit)], [NSString stringWithFormat:@"#74 %s preedit shows only typed letters %s, got %@", extend[i].input, extend[i].preedit, preedit]);
        Check([old isEqualToString:@(extend[i].old)], [NSString stringWithFormat:@"#74 %s was %s with #74 off, got %@", extend[i].input, extend[i].old, old]);
        Check(page.count > 1 && [page[1] isEqualToString:old], [NSString stringWithFormat:@"#74 %s: old first %@ second (%@)", extend[i].input, old, page]);
        NSString *committed = Commit(extend[i].input, 0);
        Check([committed isEqualToString:@(extend[i].first)], [NSString stringWithFormat:@"#74 %s commits whole %s, got %@", extend[i].input, extend[i].first, committed]);
    }
    // 不动：句末真的语气词（呢 哟 呀 啊）、零声母末段、末尾简拼、单个音节（ni 你）、
    // #60 -n/-ng 拆分、#67 / #69 补全、打完的词。
    struct { const char *input, *first; } keep[] = {
        {"bixudea", "必须的啊"}, {"nihaom", "你好吗"}, {"nihaoma", NULL},
        {"tuijianninquguanqianjieyo", "推荐您去观前街哟"}, {"jidiandaoshanghaine", "几点到上海呢"},
        {"tashinanianchushengdeya", "他是哪年出生的呀"},
        {"ni", "你"}, {"de", "的"}, {"ta", "他"}, {"woxianghuang", "我想换个"}, {"zhuajing", NULL},
        {"zhegejingdia", "这个景点"}, {"jiudia", "酒店"}, {"buto", "不同"}, {"xian", NULL},
    };
    for (size_t i = 0; i < sizeof keep / sizeof *keep; ++i) {
        NSString *first = First(keep[i].input, NULL);
        Off("74");
        NSString *old = First(keep[i].input, NULL);
        Off(NULL);
        printf("{\"keep\":\"%s\",\"first\":\"%s\",\"off\":\"%s\"}\n", keep[i].input, first.UTF8String, old.UTF8String);
        Check([first isEqualToString:old], [NSString stringWithFormat:@"#74 leaves %s alone (%@ vs %@)", keep[i].input, first, old]);
        if (keep[i].first) Check([first isEqualToString:@(keep[i].first)], [NSString stringWithFormat:@"%s first %s, got %@", keep[i].input, keep[i].first, first]);
    }
    // 最近选择、#57 纠错记忆、置顶仍然优先于 #74。
    api->set_property(session, "quiet_recent_choices", "ninha\t您哈\t3\n");
    Check([First("ninha", NULL) isEqualToString:@"您哈"], @"#74: recent choice still first");
    api->set_property(session, "quiet_recent_choices", "");
    api->set_property(session, "quiet_learned_corrections", "ninha\t您哈\n");
    Check([First("ninha", NULL) isEqualToString:@"您哈"], @"#74: #57 remembered correction still first");
    api->set_property(session, "quiet_learned_corrections", "");
    api->set_property(session, "quiet_candidate_rules", "ninha\t您哈\tpin\n");
    Check([First("ninha", NULL) isEqualToString:@"您哈"], @"#74: pin rule still first");
    api->set_property(session, "quiet_candidate_rules", "");

    // ---- 每次按键的额外耗时（74,75 开 vs 关，其他照旧开） ----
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
                Off(mode == 0 ? NULL : "74,75");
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
    Check(p95 <= 3.0, [NSString stringWithFormat:@"#74 #75 per-key extra time p95 %.3fms <= 3ms", p95]);
    printf("rank tail test passed\n");
    return 0;
}}
