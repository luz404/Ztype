// #62 纠错守门 + #63 错拼分类型：真引擎回归测试（隔离目录）。
//   1. 打字中途的正确拼音不再被纠错抢首选（zho 周、qizhon 其中、yuzho 宇宙…），关掉守门是原来的样子；
//   2. 打错的照样能纠（wiexin 微信 第 1，换位例外；pinyim / zhnogguo 等在首屏）；
//   3. 首屏纠错候选个数有上限（有精确候选时最多 2 个），被挪走的纠错候选不丢（还在候选里）；
//   4. 学过的、记住的、置顶的照旧优先：#57 纠错记忆、最近选择、置顶规则、#60 切分、nihaom；
//   5. 每次按键的额外耗时（同一引擎同一会话守门开 / 关对照）p95 ≤ 3ms。
// 用法：correction-guard-test <engine/share> <临时 profile> [逐行拼音或 jsonl 文件（耗时用，可选）]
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
static void SetGuard(BOOL on) { api->set_property(session, "quiet_correction_guard", on ? "" : "off"); }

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
static NSString *First(const char *input) { return Page(input, nil).firstObject; }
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

static NSArray<NSString *> *LatencyInputs(NSString *projectShare, NSString *extra) {
    NSMutableArray<NSString *> *inputs = [NSMutableArray arrayWithArray:@[
        @"zhongguo", @"zhonguo", @"qizhong", @"yuzhou", @"wiexin", @"pinyim", @"zhnogguo", @"meiyoufenxiwna",
        @"jiaqianggongzuo", @"natadoushuo", @"woxianzaiyongweixin", @"nihaom"]];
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
    Check(argc == 3 || argc == 4, @"usage: correction-guard-test share disposable-profile [latency-inputs]");
    NSString *profile = @(argv[2]);
    Check([profile containsString:@"quiettype-correction-guard."], @"Only a disposable profile is allowed");
    QTRimeEngine *engine = QTRimeEngine.sharedEngine; NSError *error = nil;
    Check([engine startWithSharedDirectory:@(argv[1]) userDirectory:profile error:&error], error.description ?: @"start");
    api = engine.api;
    session = [engine createSession];
    Check(session != 0, @"Session");
    [engine prepareRankingForSession:session];

    // ---- 1. 打字中途的正确拼音：首选不是纠错 ----
    // 前一列是打到一半的正确拼音，后一列是标准答案的开头（评测集里的真实例子）。
    // 0.14 的首选分别是「只」「气质那」「与之」「完善指南」「那他只」「将会是」：纠错抢了首选。
    struct { const char *input, *expected; BOOL guardOnly; } midway[] = {
        {"zho", NULL, NO},          // #63：zho 是 zhou / zhong 的开头，不再派生 zhi→zho（原来首选「只」）
        {"qizhon", "其中", NO},
        {"yuzho", "宇宙", NO},
        {"wanshanzhon", "完善中", NO},
        {"jianghuisho", NULL, NO},  // 原来首选「将会是」（shi→sho 纠错）
        {"yanjiugaijib", "研究该疾病", YES}, // #62：末尾的 jib 也可能是 ji + 下一个字的 b，原来首选纠成「研究改进」
    };
    for (size_t i = 0; i < sizeof midway / sizeof *midway; ++i) {
        NSMutableArray<NSNumber *> *typo = [NSMutableArray array];
        NSArray<NSString *> *page = Page(midway[i].input, typo);
        printf("{\"input\":\"%s\",\"first\":\"%s\",\"first_is_typo\":%d}\n", midway[i].input,
               page.firstObject.UTF8String, typo.firstObject.intValue);
        if (midway[i].expected)
            Check([page.firstObject hasPrefix:@(midway[i].expected)],
                  [NSString stringWithFormat:@"%@ first starts with %@, got %@", @(midway[i].input), @(midway[i].expected), page.firstObject]);
        Check(!typo.firstObject.boolValue, [NSString stringWithFormat:@"%s first is not a keyboard correction", midway[i].input]);
        if (midway[i].guardOnly) {
            SetGuard(NO);
            NSMutableArray<NSNumber *> *offTypo = [NSMutableArray array];
            NSArray<NSString *> *off = Page(midway[i].input, offTypo);
            SetGuard(YES);
            Check(offTypo.firstObject.boolValue, [NSString stringWithFormat:@"%s: without the guard a correction is first (%@)", midway[i].input, off.firstObject]);
            // 原来的纠错首选还在首屏。
            Check([page containsObject:off.firstObject], [NSString stringWithFormat:@"%s old first %@ still on page 1", midway[i].input, off.firstObject]);
        }
    }

    // ---- 2. 真打错的照样能纠 ----
    Check([First("wiexin") isEqualToString:@"微信"], @"wiexin (swap) still 微信 first");
    struct { const char *input, *text; int within; } typos[] = {
        {"pinyim", "拼音", 9}, {"pinyn", "拼音", 9}, {"piniyn", "拼音", 9}, {"pinyiin", "拼音", 9},
        {"hsurufa", "输入法", 9}, {"shurufs", "输入法", 9}, {"weixni", "微信", 9}, {"weixib", "微信", 9},
        {"womne", "我们", 9}, {"womem", "我们", 9}, {"woemn", "我们", 9}, {"zhnogguo", "中国", 1},
        {"zhongugo", "中国", 9}, {"zhonngguo", "中国", 9}, {"meiyoufenxiwna", "没有分析完", 9},
        {"meiyoufenxiwam", "没有分析完", 9},
    };
    for (size_t i = 0; i < sizeof typos / sizeof *typos; ++i) {
        int rank = Rank(typos[i].input, @(typos[i].text));
        printf("{\"typo\":\"%s\",\"expected\":\"%s\",\"rank\":%d}\n", typos[i].input, typos[i].text, rank + 1);
        Check(rank >= 0 && rank < typos[i].within, [NSString stringWithFormat:@"%@: %@ within %d (rank %d)", @(typos[i].input), @(typos[i].text), typos[i].within, rank + 1]);
    }

    // ---- 3. 首屏纠错候选个数：有精确候选时最多 2 个；挪走的不丢 ----
    struct { const char *input; } capped[] = {{"xiong"}, {"shuru"}, {"zhongguo"}, {"weixin"}, {"women"}};
    for (size_t i = 0; i < sizeof capped / sizeof *capped; ++i) {
        NSMutableArray<NSNumber *> *typo = [NSMutableArray array];
        Page(capped[i].input, typo);
        int count = 0;
        for (NSNumber *k in typo) count += k.intValue;
        Check(count <= 2, [NSString stringWithFormat:@"%s: at most 2 corrections on page 1, got %d", capped[i].input, count]);
    }
    // 守门关掉时的首屏，打开后都还在候选里（只挪位置，不删）。
    {
        const char *input = "yanjiugaijib";
        SetGuard(NO);
        NSArray<NSString *> *off = Page(input, nil);
        SetGuard(YES);
        for (NSString *text in off)
            Check(Rank(input, text) >= 0, [NSString stringWithFormat:@"%s: %@ is still a candidate", input, text]);
    }

    // ---- 4. 不动坏的 ----
    Check([First("nihaom") isEqualToString:@"你好吗"], @"nihaom 你好吗");
    Check([First("zhuajing") hasPrefix:@"抓紧"], @"#60 zhuajing 抓紧…");
    Check([First("woxianghuang") hasPrefix:@"我想换"], @"#60 woxianghuang 我想换…");
    Check([First("weixin") isEqualToString:@"微信"], @"weixin 微信");
    // #57 纠错记忆：记住的纠错候选照旧第一（被守门挪走的也能找回来）。
    api->set_property(session, "quiet_learned_corrections", "yanjiugaijib\t研究改进\n");
    Check([First("yanjiugaijib") isEqualToString:@"研究改进"], @"#57 remembered 研究改进 first (moved by the guard)");
    api->set_property(session, "quiet_learned_corrections", "");
    api->set_property(session, "quiet_learned_corrections", "wiexin\t唯心\n");
    Check([First("wiexin") isEqualToString:@"唯心"], @"#57 remembered 唯心 first");
    api->set_property(session, "quiet_learned_corrections", "");
    // 最近选择。
    api->set_property(session, "quiet_recent_choices", "yanjiugaijib\t研究改进\t1\n");
    Check([First("yanjiugaijib") isEqualToString:@"研究改进"], @"Recent choice 研究改进 still first");
    api->set_property(session, "quiet_recent_choices", "");
    // 置顶规则。
    api->set_property(session, "quiet_candidate_rules", "yanjiugaijib\t研究改进\tpin\n");
    Check([First("yanjiugaijib") isEqualToString:@"研究改进"], @"Pin rule still first");
    api->set_property(session, "quiet_candidate_rules", "");

    // ---- 5. 每次按键的额外耗时 ----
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
                SetGuard(mode == 0);
                double times[256];
                TimeKeys(input, times);
                for (size_t k = 0; k < n; ++k) if (times[k] < best[mode][k]) best[mode][k] = times[k];
            }
        }
        SetGuard(YES);
        for (size_t k = 0; k < n; ++k) {
            [extra addObject:@(best[0][k] - best[1][k])];
            [onTimes addObject:@(best[0][k])];
            [offTimes addObject:@(best[1][k])];
        }
    }
    double p95 = Percentile(extra, 0.95), p50 = Percentile(extra, 0.5), worst = Percentile(extra, 1.0);
    printf("{\"latency\":{\"inputs\":%lu,\"keys\":%lu,\"extra_p50_ms\":%.3f,\"extra_p95_ms\":%.3f,\"extra_max_ms\":%.3f,"
           "\"on_p95_ms\":%.3f,\"off_p95_ms\":%.3f}}\n",
           (unsigned long)inputs.count, (unsigned long)extra.count, p50, p95, worst,
           Percentile(onTimes, 0.95), Percentile(offTimes, 0.95));
    Check(p95 <= 3.0, [NSString stringWithFormat:@"Per-key extra time p95 %.3fms <= 3ms", p95]);
    printf("correction guard test passed\n");
    return 0;
}}
