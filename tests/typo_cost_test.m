// #72 纠错按类型分别扣分：真引擎回归测试（隔离目录）。
//   1. 扣分以后，打对的长句不再被纠错整句抢首选（tongchouliyongxiany 统筹利用现有…），
//      关掉扣分（quiet_typo_cost=off）是原来的样子，原来的纠错首选还在候选里；
//   2. 认得出纠错类型：只给某一类加大代价，只动这一类（漏字母的只在漏字母 +50 时挪，换位的只在换位 +50 时挪）；
//   3. 真打错的照样能纠（wiexin 微信第 1；pinyim / zhnogguo… 在首屏）；
//   4. 学过的照旧优先：#57 纠错记忆、最近选择能把被挪走的纠错候选排回第一；nihaom、#60 不变；
//   5. 每次按键的额外耗时（同一会话扣分开 / 关对照）p95 ≤ 3ms。
// 用法：typo-cost-test <engine/share> <临时 profile>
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
static void SetCost(const char *value) { api->set_property(session, "quiet_typo_cost", value); }

// 首屏：文字 + 是否键盘纠错（#44 标记的 flags 不是 "-"）。
static NSArray<NSString *> *Page(const char *input, NSMutableArray<NSNumber *> *typo) {
    Type(input);
    NSMutableArray<NSString *> *texts = [NSMutableArray array];
    RIME_STRUCT(RimeContext, context);
    if (api->get_context(session, &context)) {
        for (int i = 0; i < context.menu.num_candidates; ++i) {
            [texts addObject:@(context.menu.candidates[i].text)];
            const char *c = context.menu.candidates[i].comment;
            BOOL k = NO;
            if (c && !strncmp(c, "\x1eQTP1\t", 6)) {
                const char *end = strchr(c, '\x1f');
                k = end && !(end - c >= 2 && end[-1] == '-' && end[-2] == '\t');
            }
            [typo addObject:@(k)];
        }
        api->free_context(&context);
    }
    api->clear_composition(session);
    return texts;
}
static NSString *First(const char *input) { return Page(input, nil).firstObject ?: @""; }
static int Rank(const char *input, NSString *text) {
    Type(input);
    RimeCandidateListIterator iterator = {0};
    int found = -1;
    if (api->candidate_list_begin(session, &iterator)) {
        while (api->candidate_list_next(&iterator) && iterator.index < 128)
            if ([@(iterator.candidate.text) isEqualToString:text]) { found = iterator.index; break; }
        api->candidate_list_end(&iterator);
    }
    api->clear_composition(session);
    return found;
}
static double Percentile(NSMutableArray<NSNumber *> *values, double p) {
    if (!values.count) return 0;
    [values sortUsingSelector:@selector(compare:)];
    return values[(NSUInteger)(p * (values.count - 1) + 0.5)].doubleValue;
}

int main(int argc, const char **argv) { @autoreleasepool {
    Check(argc == 3, @"usage: typo-cost-test share disposable-profile");
    NSString *profile = @(argv[2]);
    Check([profile containsString:@"quiettype-typo-cost."], @"Only a disposable profile is allowed");
    QTRimeEngine *engine = QTRimeEngine.sharedEngine; NSError *error = nil;
    Check([engine startWithSharedDirectory:@(argv[1]) userDirectory:profile error:&error], error.description ?: @"start");
    api = engine.api;
    session = [engine createSession];
    Check(session != 0, @"Session");
    [engine prepareRankingForSession:session];

    // ---- 1. 打对的长句：纠错整句扣完分排到精确整句后面 ----
    // 评测集里的真实前缀；0.16.0 的首选是带纠错的整句（「统筹利用光线有」：xian 被当成 xiang 的漏字母 + 简拼）。
    struct { const char *input, *expected; } fixed[] = {
        {"tongchouliyongxiany", "统筹利用现有"},
        {"guligediliyongxiany", "鼓励各地利用现有"},
        {"zhoubiandejingdianhaiyougugon", "周边的景点还有故宫"},
    };
    for (size_t i = 0; i < sizeof fixed / sizeof *fixed; ++i) {
        NSMutableArray<NSNumber *> *typo = [NSMutableArray array];
        NSArray<NSString *> *page = Page(fixed[i].input, typo);
        SetCost("off");
        NSMutableArray<NSNumber *> *offTypo = [NSMutableArray array];
        NSArray<NSString *> *off = Page(fixed[i].input, offTypo);
        SetCost("");
        printf("{\"input\":\"%s\",\"first\":\"%s\",\"off_first\":\"%s\",\"off_first_is_typo\":%d}\n", fixed[i].input,
               page.firstObject.UTF8String, off.firstObject.UTF8String, offTypo.firstObject.intValue);
        Check([page.firstObject isEqualToString:@(fixed[i].expected)],
              [NSString stringWithFormat:@"%s first %@, got %@", fixed[i].input, @(fixed[i].expected), page.firstObject]);
        Check(!typo.firstObject.boolValue, [NSString stringWithFormat:@"%s first is not a correction", fixed[i].input]);
        Check(offTypo.firstObject.boolValue && ![off.firstObject isEqualToString:@(fixed[i].expected)],
              [NSString stringWithFormat:@"%s: without the cost a correction is first (%@)", fixed[i].input, off.firstObject]);
        Check(Rank(fixed[i].input, off.firstObject) >= 0, [NSString stringWithFormat:@"%s: old first %@ still a candidate", fixed[i].input, off.firstObject]);
    }

    // ---- 2. 认得出类型：只给一类加大代价（其余和补全代价都写 0），只动这一类 ----
    // tongchouliyongxiany 的纠错整句「统筹利用光线有」是漏字母（xiang 漏了 g）；
    // zhoubiandejingdianhaiyougugon 的「周边的景点还有个国内」是换位。
    struct { const char *input, *cost, *expected; BOOL moved; } kinds[] = {
        {"tongchouliyongxiany", "completion=0,neighbor=0,swap=0,repeat_key=0,other=0,omit=50", "统筹利用现有", YES},
        {"tongchouliyongxiany", "completion=0,omit=0,neighbor=50,swap=50,repeat_key=50,other=50", "统筹利用现有", NO},
        {"zhoubiandejingdianhaiyougugon", "completion=0,neighbor=0,omit=0,repeat_key=0,other=0,swap=50", "周边的景点还有故宫", YES},
        {"zhoubiandejingdianhaiyougugon", "completion=0,swap=0,neighbor=50,omit=50,repeat_key=50,other=50", "周边的景点还有故宫", NO},
    };
    for (size_t i = 0; i < sizeof kinds / sizeof *kinds; ++i) {
        SetCost(kinds[i].cost);
        NSString *first = First(kinds[i].input);
        SetCost("");
        printf("{\"input\":\"%s\",\"cost\":\"%s\",\"first\":\"%s\"}\n", kinds[i].input, kinds[i].cost, first.UTF8String);
        Check([first isEqualToString:@(kinds[i].expected)] == kinds[i].moved,
              [NSString stringWithFormat:@"%s with %s: moved=%d, got %@", kinds[i].input, kinds[i].cost, kinds[i].moved, first]);
    }
    Check([First("wiexin") isEqualToString:@"微信"], @"wiexin 微信 first (no exact rival: nothing to demote below)");

    // ---- 3. 真打错的照样能纠（首屏里有） ----
    struct { const char *input, *text; } typos[] = {
        {"pinyim", "拼音"}, {"pinyn", "拼音"}, {"piniyn", "拼音"}, {"pinyiin", "拼音"}, {"zhnogguo", "中国"},
        {"zhongguoo", "中国"}, {"womneshi", "我们是"}, {"xainzai", "现在"},
    };
    for (size_t i = 0; i < sizeof typos / sizeof *typos; ++i) {
        NSArray<NSString *> *page = Page(typos[i].input, nil);
        Check([page containsObject:@(typos[i].text)], [NSString stringWithFormat:@"%s: %@ on page 1 (%@)", typos[i].input,
              @(typos[i].text), [page componentsJoinedByString:@" "]]);
    }

    // ---- 4. 学过的照旧优先；0.15 的不变 ----
    SetCost("off");
    NSString *oldFirst = First("tongchouliyongxiany");
    SetCost("");
    NSString *line = [NSString stringWithFormat:@"tongchouliyongxiany\t%@\n", oldFirst];
    api->set_property(session, "quiet_learned_corrections", line.UTF8String);
    Check([First("tongchouliyongxiany") isEqualToString:oldFirst], @"#57 remembered correction stays first");
    api->set_property(session, "quiet_learned_corrections", "");
    line = [NSString stringWithFormat:@"tongchouliyongxiany\t%@\t1\n", oldFirst];
    api->set_property(session, "quiet_recent_choices", line.UTF8String);
    Check([First("tongchouliyongxiany") isEqualToString:oldFirst], @"Recent choice stays first");
    api->set_property(session, "quiet_recent_choices", "");
    Check([First("nihaom") isEqualToString:@"你好吗"], @"nihaom 你好吗");
    Check([First("zhuajing") hasPrefix:@"抓紧"], @"#60 zhuajing 抓紧…");
    Check([First("qizhon") hasPrefix:@"其中"], @"#62 qizhon 其中");
    Check([First("weixin") isEqualToString:@"微信"], @"weixin 微信");

    // ---- 5. 每次按键的额外耗时：扣分开 / 关 ----
    NSMutableArray<NSString *> *inputs = [NSMutableArray arrayWithArray:@[
        @"tongchouliyongxiany", @"zhoubiandejingdianhaiyougugon", @"wiexin", @"pinyim", @"zhnogguo", @"meiyoufenxiwna",
        @"jiaqianggongzuo", @"natadoushuo", @"woxianzaiyongweixin", @"nihaom", @"zhegejingdia", @"yanjiugaijib"]];
    NSString *engineDir = [@(argv[1]) stringByDeletingLastPathComponent];
    for (NSString *name in @[@"sentence_cases.json", @"sentence_holdout_cases.json"]) {
        NSData *data = [NSData dataWithContentsOfFile:[engineDir stringByAppendingPathComponent:name]];
        NSDictionary *json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
        for (NSDictionary *item in json[@"cases"]) if ([item[@"input"] isKindOfClass:NSString.class]) [inputs addObject:item[@"input"]];
    }
    NSMutableArray<NSNumber *> *extra = [NSMutableArray array];
    for (NSString *item in inputs) {
        const char *input = item.UTF8String;
        size_t n = strlen(input);
        if (!n || n > 256) continue;
        double best[2][256];
        for (int m = 0; m < 2; ++m) for (size_t k = 0; k < n; ++k) best[m][k] = 1e9;
        for (int r = 0; r < 3; ++r) {
            for (int step = 0; step < 2; ++step) {
                int mode = (r + step) % 2;
                SetCost(mode == 0 ? "" : "off");
                api->clear_composition(session);
                for (size_t k = 0; k < n; ++k) {
                    double t0 = NowMs();
                    api->process_key(session, input[k], 0);
                    RIME_STRUCT(RimeContext, context);
                    if (api->get_context(session, &context)) api->free_context(&context);
                    double ms = NowMs() - t0;
                    if (ms < best[mode][k]) best[mode][k] = ms;
                }
                api->clear_composition(session);
            }
        }
        SetCost("");
        for (size_t k = 0; k < n; ++k) [extra addObject:@(best[0][k] - best[1][k])];
    }
    double p95 = Percentile(extra, 0.95), p50 = Percentile(extra, 0.5), worst = Percentile(extra, 1.0);
    printf("{\"latency\":{\"inputs\":%lu,\"keys\":%lu,\"extra_p50_ms\":%.3f,\"extra_p95_ms\":%.3f,\"extra_max_ms\":%.3f}}\n",
           (unsigned long)inputs.count, (unsigned long)extra.count, p50, p95, worst);
    Check(p95 <= 3.0, [NSString stringWithFormat:@"Per-key extra time p95 %.3fms <= 3ms", p95]);
    api->destroy_session(session);
    printf("typo cost test passed\n");
    return 0;
}}
