// #69 合法音节换位纠错：真引擎回归测试（隔离目录）。
//   1. 打错的换位本身也是合法音节时也能纠：zhegejingdia → 这个惊呆（dia 是 dai 的换位），在前 2 名；
//      宿主属性 quiet_legal_typo=first 照微信排第一（这个惊呆 这个景点），second / open 排第二；
//   2. 正确输入不被抢：单个音节（mie 灭、gou 够、shuo 说…）首屏不出这类纠错，
//      正确的句子（tadouzou 他都走、woshuole 我说了…）首选照旧；
//   3. 0.15 的例子不变坏：qizhon 其中、zho、yuzho、wiexin 微信、nihaom 你好吗、zhuajing 抓紧…；
//   4. 学过的、记住的、置顶的照旧优先：#57 纠错记忆、最近选择、置顶 / 隐藏规则；
//   5. 每次按键耗时：和「不做合法音节纠错」的同一份资源（run_legal_typo.sh 用生成脚本 --legal none 造）
//      逐键对照，额外耗时 p95 ≤ 3ms。
// 用法：legal-typo-test <engine/share> <临时 profile> times <输出文件> [耗时输入]   只测耗时
//       legal-typo-test <engine/share> <临时 profile> check <对照耗时文件> [耗时输入]  全部检查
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
static NSString *Describe(const char *input) {
    NSMutableArray<NSNumber *> *typo = [NSMutableArray array];
    NSArray<NSString *> *page = Page(input, typo);
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    for (NSUInteger i = 0; i < page.count; ++i) [parts addObject:[NSString stringWithFormat:@"%@%@", typo[i].boolValue ? @"*" : @"", page[i]]];
    return [parts componentsJoinedByString:@" "];
}

static NSArray<NSString *> *LatencyInputs(NSString *projectShare, NSString *extra) {
    NSMutableArray<NSString *> *inputs = [NSMutableArray arrayWithArray:@[
        @"zhegejingdia", @"jingdia", @"wojingdiale", @"tadouzou", @"woshuole", @"zhegeshuofa", @"guojia",
        @"qizhon", @"wiexin", @"nihaom", @"zhuajing", @"mie", @"gou", @"shuo"]];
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
// 每键耗时 = process_key + 取一次候选窗；每句打 3 遍取每键最小值。一行一句，空格分隔。
static NSString *Times(NSArray<NSString *> *inputs) {
    NSMutableString *out = [NSMutableString string];
    for (NSString *item in inputs) {
        const char *input = item.UTF8String;
        size_t n = strlen(input);
        if (!n || n > 256) continue;
        double best[256];
        for (size_t k = 0; k < n; ++k) best[k] = 1e9;
        for (int r = 0; r < 3; ++r) {
            api->clear_composition(session);
            for (size_t i = 0; i < n; ++i) {
                double t0 = NowMs();
                api->process_key(session, input[i], 0);
                RIME_STRUCT(RimeContext, context);
                if (api->get_context(session, &context)) api->free_context(&context);
                double t = NowMs() - t0;
                if (t < best[i]) best[i] = t;
            }
            api->clear_composition(session);
        }
        [out appendString:item];
        for (size_t k = 0; k < n; ++k) [out appendFormat:@" %.4f", best[k]];
        [out appendString:@"\n"];
    }
    return out;
}
static double Percentile(NSMutableArray<NSNumber *> *values, double p) {
    if (!values.count) return 0;
    [values sortUsingSelector:@selector(compare:)];
    NSUInteger index = (NSUInteger)(p * (values.count - 1) + 0.5);
    return values[index].doubleValue;
}

int main(int argc, const char **argv) { @autoreleasepool {
    Check(argc == 5 || argc == 6, @"usage: legal-typo-test share disposable-profile times|check file [latency-inputs]");
    NSString *profile = @(argv[2]);
    Check([profile containsString:@"quiettype-legal-typo."], @"Only a disposable profile is allowed");
    QTRimeEngine *engine = QTRimeEngine.sharedEngine; NSError *error = nil;
    Check([engine startWithSharedDirectory:@(argv[1]) userDirectory:profile error:&error], error.description ?: @"start");
    api = engine.api;
    session = [engine createSession];
    Check(session != 0, @"Session");
    [engine prepareRankingForSession:session];
    NSArray<NSString *> *inputs = LatencyInputs(@(argv[1]), argc == 6 ? @(argv[5]) : nil);
    if (!strcmp(argv[3], "times")) {
        Check([Times(inputs) writeToFile:@(argv[4]) atomically:YES encoding:NSUTF8StringEncoding error:NULL], @"write times");
        return 0;
    }
    Check(!strcmp(argv[3], "check"), @"mode is times or check");

    // ---- 1. 合法音节换位纠错 ----
    // 缺省（quiet_correction_guard.lua 的 LEGAL_MODE）：「这个惊呆」在前 2 名。
    printf("{\"zhegejingdia\":\"%s\"}\n", Describe("zhegejingdia").UTF8String);
    {
        NSArray<NSString *> *page = Page("zhegejingdia", nil);
        NSUInteger at = [page indexOfObject:@"这个惊呆"];
        Check(at != NSNotFound && at < 2, [NSString stringWithFormat:@"zhegejingdia: 这个惊呆 in the top 2, got %@", Describe("zhegejingdia")]);
    }
    // 照微信（截图 12-01，quiet_legal_typo=first）：1 这个惊呆 2 这个景点（#67 补全照样出）。
    api->set_property(session, "quiet_legal_typo", "first");
    {
        NSMutableArray<NSNumber *> *typo = [NSMutableArray array];
        NSArray<NSString *> *page = Page("zhegejingdia", typo);
        Check(page.count > 1 && [page[0] isEqualToString:@"这个惊呆"] && typo[0].boolValue && [page[1] isEqualToString:@"这个景点"],
              [NSString stringWithFormat:@"first: 这个惊呆 这个景点 (WeType), got %@", Describe("zhegejingdia")]);
        struct { const char *input, *text; } fixes[] = {
            {"jingdia", "惊呆"}, {"wojingdiale", "我惊呆了"}, {"nagejingdia", "那个惊呆"},
        };
        for (size_t i = 0; i < sizeof fixes / sizeof *fixes; ++i)
            Check([First(fixes[i].input) isEqualToString:@(fixes[i].text)],
                  [NSString stringWithFormat:@"first: %s first %@, got %@", fixes[i].input, @(fixes[i].text), Describe(fixes[i].input)]);
        Check([Page("jiudia", nil) containsObject:@"酒店"], @"first: jiudia #67 completion 酒店 still on page 1");
    }
    // 另一种做法：纠错排第二（second 全部；open 只有末段是 dia / lia 这种更长音节的开头时）。
    const char *modes[] = {"second", "open"};
    for (size_t m = 0; m < 2; ++m) {
        api->set_property(session, "quiet_legal_typo", modes[m]);
        NSArray<NSString *> *page = Page("zhegejingdia", nil);
        Check(page.count > 1 && [page[0] isEqualToString:@"这个景点"] && [page[1] isEqualToString:@"这个惊呆"],
              [NSString stringWithFormat:@"%s: 这个景点 这个惊呆, got %@", modes[m], Describe("zhegejingdia")]);
        Check([First("jiudia") isEqualToString:@"酒店"], [NSString stringWithFormat:@"%s: jiudia 酒店 first, got %@", modes[m], Describe("jiudia")]);
        Check([Page("jingdia", nil) containsObject:@"惊呆"], [NSString stringWithFormat:@"%s: jingdia 惊呆 on page 1", modes[m]]);
    }
    api->set_property(session, "quiet_legal_typo", "open");
    Check([First("wojingdiale") isEqualToString:@"我惊呆了"], [NSString stringWithFormat:@"open: wojingdiale 我惊呆了 first, got %@", Describe("wojingdiale")]);
    api->set_property(session, "quiet_legal_typo", "");

    // ---- 2. 正确输入不被抢 ----
    // 单个音节：首屏不出合法音节纠错（mie 不出「没」，gou 不出「过」）。
    struct { const char *input, *first; } single[] = {
        {"mie", "灭"}, {"bie", "别"}, {"gou", "够"}, {"guo", "过"}, {"shuo", "说"}, {"shou", "手"},
        {"dou", "都"}, {"duo", "多"}, {"zuo", "做"}, {"zou", "走"}, {"lei", "雷"}, {"lie", "列"},
    };
    for (size_t i = 0; i < sizeof single / sizeof *single; ++i) {
        NSMutableArray<NSNumber *> *typo = [NSMutableArray array];
        NSArray<NSString *> *page = Page(single[i].input, typo);
        Check([page.firstObject isEqualToString:@(single[i].first)],
              [NSString stringWithFormat:@"%s first %@, got %@", single[i].input, @(single[i].first), Describe(single[i].input)]);
        for (NSUInteger k = 0; k < MIN((NSUInteger)2, typo.count); ++k)
            Check(!typo[k].boolValue, [NSString stringWithFormat:@"%s: no correction in the top 2, got %@", single[i].input, Describe(single[i].input)]);
    }
    // 正确的句子：首选照旧。
    struct { const char *input, *first; } clean[] = {
        {"tadouzou", "他都走"}, {"woshuole", "我说了"}, {"zhegeshuofa", "这个说法"}, {"wohuishuo", "我会说"},
        {"guojia", "国家"}, {"zhongguo", "中国"}, {"meiyou", "没有"}, {"zhegejingdian", "这个景点"},
        {"nimendouzou", "你们都走"}, {"tamenshuo", "他们说"},
    };
    for (size_t i = 0; i < sizeof clean / sizeof *clean; ++i)
        Check([First(clean[i].input) isEqualToString:@(clean[i].first)],
              [NSString stringWithFormat:@"%s first %@, got %@", clean[i].input, @(clean[i].first), Describe(clean[i].input)]);

    // ---- 3. 0.15 的例子不变坏 ----
    struct { const char *input, *prefix; } old[] = {
        {"qizhon", "其中"}, {"yuzho", "宇宙"}, {"wanshanzhon", "完善中"}, {"wiexin", "微信"}, {"nihaom", "你好吗"},
        {"zhuajing", "抓紧"}, {"woxianghuang", "我想换"}, {"weixin", "微信"}, {"zhnogguo", "中国"},
    };
    for (size_t i = 0; i < sizeof old / sizeof *old; ++i)
        Check([First(old[i].input) hasPrefix:@(old[i].prefix)],
              [NSString stringWithFormat:@"%s first starts with %@, got %@", old[i].input, @(old[i].prefix), Describe(old[i].input)]);
    const char *midway[] = {"zho", "jianghuisho", "qizhon", "yuzho"};
    for (size_t i = 0; i < sizeof midway / sizeof *midway; ++i) {
        const char *input = midway[i];
        NSMutableArray<NSNumber *> *typo = [NSMutableArray array];
        Page(input, typo);
        Check(!typo.firstObject.boolValue, [NSString stringWithFormat:@"%s first is not a keyboard correction (%@)", input, Describe(input)]);
    }

    // ---- 4. 用户自己的选择照旧优先 ----
    api->set_property(session, "quiet_learned_corrections", "zhegejingdia\t这个境地啊\n");
    Check([First("zhegejingdia") isEqualToString:@"这个境地啊"], @"#57 remembered 这个境地啊 first");
    api->set_property(session, "quiet_learned_corrections", "");
    api->set_property(session, "quiet_recent_choices", "zhegejingdia\t这个境地啊\t1\n");
    Check([First("zhegejingdia") isEqualToString:@"这个境地啊"], @"Recent choice 这个境地啊 first");
    api->set_property(session, "quiet_recent_choices", "");
    api->set_property(session, "quiet_candidate_rules", "zhegejingdia\t这个境地啊\tpin\n");
    Check([First("zhegejingdia") isEqualToString:@"这个境地啊"], @"Pin rule first");
    api->set_property(session, "quiet_candidate_rules", "zhegejingdia\t这个惊呆\thide\n");
    Check(![Page("zhegejingdia", nil) containsObject:@"这个惊呆"], @"Hide rule hides 这个惊呆");
    api->set_property(session, "quiet_candidate_rules", "");
    Check([Page("zhegejingdia", nil) containsObject:@"这个惊呆"], @"rules cleared: 这个惊呆 back on page 1");
    // 排第二时，选过一次（#57 纠错记忆 / 最近选择）就排第一。
    api->set_property(session, "quiet_legal_typo", "second");
    api->set_property(session, "quiet_learned_corrections", "zhegejingdia\t这个惊呆\n");
    Check([First("zhegejingdia") isEqualToString:@"这个惊呆"], @"second: #57 remembered 这个惊呆 first");
    api->set_property(session, "quiet_learned_corrections", "");
    api->set_property(session, "quiet_recent_choices", "zhegejingdia\t这个惊呆\t1\n");
    Check([First("zhegejingdia") isEqualToString:@"这个惊呆"], @"second: recent choice 这个惊呆 first");
    api->set_property(session, "quiet_recent_choices", "");
    api->set_property(session, "quiet_legal_typo", "");

    // ---- 5. 每次按键的额外耗时（和不做合法音节纠错的资源逐键对照） ----
    NSString *offRaw = [NSString stringWithContentsOfFile:@(argv[4]) encoding:NSUTF8StringEncoding error:NULL];
    Check(offRaw.length > 0, @"Baseline times readable");
    NSMutableDictionary<NSString *, NSArray<NSString *> *> *off = [NSMutableDictionary dictionary];
    for (NSString *line in [offRaw componentsSeparatedByString:@"\n"]) {
        NSArray<NSString *> *f = [line componentsSeparatedByString:@" "];
        if (f.count > 1) off[f[0]] = [f subarrayWithRange:NSMakeRange(1, f.count - 1)];
    }
    NSMutableArray<NSNumber *> *extra = [NSMutableArray array], *onTimes = [NSMutableArray array];
    for (NSString *line in [Times(inputs) componentsSeparatedByString:@"\n"]) {
        NSArray<NSString *> *f = [line componentsSeparatedByString:@" "];
        if (f.count < 2) continue;
        NSArray<NSString *> *base = off[f[0]];
        Check(base.count == f.count - 1, [NSString stringWithFormat:@"same inputs in both runs (%@)", f[0]]);
        for (NSUInteger k = 1; k < f.count; ++k) {
            [extra addObject:@(f[k].doubleValue - base[k - 1].doubleValue)];
            [onTimes addObject:@(f[k].doubleValue)];
        }
    }
    double p95 = Percentile(extra, 0.95);
    printf("{\"latency\":{\"inputs\":%lu,\"keys\":%lu,\"extra_p50_ms\":%.3f,\"extra_p95_ms\":%.3f,\"extra_max_ms\":%.3f,\"on_p95_ms\":%.3f}}\n",
           (unsigned long)inputs.count, (unsigned long)extra.count, Percentile(extra, 0.5), p95, Percentile(extra, 1.0),
           Percentile(onTimes, 0.95));
    Check(p95 <= 3.0, [NSString stringWithFormat:@"Per-key extra time p95 %.3fms <= 3ms", p95]);
    printf("legal typo test passed\n");
    return 0;
}}
