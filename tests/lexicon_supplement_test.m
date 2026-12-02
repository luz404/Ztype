// #83 词库缺词：#58 口语短句表真的加载（表头 columns）+ 不动的首选 + 每键耗时（和「改前」share 比）。
// 用法：lexicon-supplement-test <engine/share> <临时 profile> <check|before> <每键耗时输出文件>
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
// 耗时用的输入：例子 + engine/sentence_cases*.json。
static NSArray<NSString *> *LatencyInputs(NSString *share) {
    NSMutableArray<NSString *> *inputs = [NSMutableArray arrayWithArray:@[
        @"nihaimeishui", @"wodaojiale", @"shengkuai", @"enen", @"shuodedui", @"aiyou", @"woyanwanle",
        @"woxianghetiandele", @"nihaom", @"bixudea", @"xiangjinglininh", @"zhegejingdia"]];
    NSString *engineDir = [share stringByDeletingLastPathComponent];
    for (NSString *name in @[@"sentence_cases.json", @"sentence_holdout_cases.json"]) {
        NSData *data = [NSData dataWithContentsOfFile:[engineDir stringByAppendingPathComponent:name]];
        NSDictionary *json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
        for (NSDictionary *item in json[@"cases"]) if ([item[@"input"] isKindOfClass:NSString.class]) [inputs addObject:item[@"input"]];
    }
    return inputs;
}

int main(int argc, const char **argv) { @autoreleasepool {
    // 用法：lexicon-supplement-test <share> <临时 profile> <check|before> <每键耗时输出文件>
    Check(argc == 5, @"usage: lexicon-supplement-test share disposable-profile check|before times-out");
    NSString *profile = @(argv[2]);
    Check([profile containsString:@"quiettype-lexicon-supplement."], @"Only a disposable profile is allowed");
    BOOL check = !strcmp(argv[3], "check");
    QTRimeEngine *engine = QTRimeEngine.sharedEngine; NSError *error = nil;
    double t0 = NowMs();
    Check([engine startWithSharedDirectory:@(argv[1]) userDirectory:profile error:&error], error.description ?: @"start");
    api = engine.api;
    session = [engine createSession];
    Check(session != 0, @"Session");
    [engine prepareRankingForSession:session];
    NSString *warm = First("nihao", NULL);
    double startMs = NowMs() - t0;
    Check(warm.length > 0, @"engine answers after start");

    if (check) {
        // ---- #83 口语短句表（#58，LCCC）真的加载了：以前表头没写 columns，权重被当成编码，一条也打不出来 ----
        NSArray<NSString *> *page = Page("nihaimeishui", NULL);
        printf("{\"input\":\"nihaimeishui\",\"page\":\"%s\"}\n", Join(page).UTF8String);
        Check([page.firstObject isEqualToString:@"你还没睡"], [NSString stringWithFormat:@"#83 nihaimeishui first 你还没睡 (%@)", page]);
        Check([page containsObject:@"你还没睡呢"], [NSString stringWithFormat:@"#83 colloquial phrase 你还没睡呢 is a dictionary word now (completion on page 1: %@)", page]);
        Check([First("wodaojiale", NULL) isEqualToString:@"我到家了"], @"#83 wodaojiale first 我到家了");
        Check([First("shengkuai", NULL) isEqualToString:@"生快"], @"#83 shengkuai first 生快");
        Check([Page("duida", NULL) containsObject:@"对哒"], @"#83 colloquial word 对哒 on page 1 for duida");
        // ---- 不动：正写仍是第一（口语表的 恩恩 / 说的对 / 哎呦 只排在后面）、末尾简拼、句末语气词、用户坏例 ----
        struct { const char *input, *first; } keep[] = {
            {"enen", "嗯嗯"}, {"shuodedui", "说得对"}, {"aiyou", "哎哟"}, {"nihaom", "你好吗"}, {"bixudea", "必须的啊"},
            {"woyanwanle", "我演完了"}, {"xianfei", "限飞"}, {"xiangjinglininh", "向经理您好"}, {"zhegejingdia", "这个景点"},
            {"ni", "你"}, {"de", "的"},
        };
        for (size_t i = 0; i < sizeof keep / sizeof *keep; ++i) {
            NSString *first = First(keep[i].input, NULL);
            printf("{\"keep\":\"%s\",\"first\":\"%s\"}\n", keep[i].input, first.UTF8String);
            Check([first isEqualToString:@(keep[i].first)], [NSString stringWithFormat:@"%s first %s, got %@", keep[i].input, keep[i].first, first]);
        }
        // 最近选择、#57 纠错记忆、置顶照旧优先。
        api->set_property(session, "quiet_recent_choices", "shuodedui\t说的对\t3\n");
        Check([First("shuodedui", NULL) isEqualToString:@"说的对"], @"#83: recent choice still first");
        api->set_property(session, "quiet_recent_choices", "");
        api->set_property(session, "quiet_learned_corrections", "enen\t恩恩\n");
        Check([First("enen", NULL) isEqualToString:@"恩恩"], @"#83: #57 remembered correction still first");
        api->set_property(session, "quiet_learned_corrections", "");
        api->set_property(session, "quiet_candidate_rules", "aiyou\t哎呦\tpin\n");
        Check([First("aiyou", NULL) isEqualToString:@"哎呦"], @"#83: pin rule still first");
        api->set_property(session, "quiet_candidate_rules", "");
    }

    // ---- 每键耗时（每句打 3 遍取每键最小值），写到文件里，由 run 脚本和「改前」比 ----
    NSMutableString *out = [NSMutableString string];
    for (NSString *item in LatencyInputs(@(argv[1]))) {
        const char *input = item.UTF8String;
        size_t n = strlen(input);
        if (!n || n > 256) continue;
        double best[256];
        for (size_t k = 0; k < n; ++k) best[k] = 1e9;
        for (int r = 0; r < 3; ++r) {
            double times[256];
            TimeKeys(input, times);
            for (size_t k = 0; k < n; ++k) if (times[k] < best[k]) best[k] = times[k];
        }
        for (size_t k = 0; k < n; ++k) [out appendFormat:@"%s\t%zu\t%.4f\n", input, k, best[k]];
    }
    Check([out writeToFile:@(argv[4]) atomically:YES encoding:NSUTF8StringEncoding error:NULL], @"write times");
    printf("{\"mode\":\"%s\",\"start_ms\":%.1f}\n", argv[3], startMs);
    if (check) printf("lexicon supplement check passed\n");
    return 0;
}}
