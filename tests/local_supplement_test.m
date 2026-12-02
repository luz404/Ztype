// #86 本机补充词表（translator/packs: quiet_local）：用户目录里有 quiet_local.dict.yaml 才加载，没有就什么都不加载。
// 用法：local-supplement-test <engine/share> <临时 profile> <absent|present|removed> <每键耗时输出文件>
//   absent  ：profile 里没有补充表 → 测试词打不出来、没有编好的 pack；
//   present ：run 脚本放进一张小测试表（鲸码 jing ma、拟号 ni hao）→ 重新部署后鲸码能打出来、能进整句，
//             低权重的拟号不挤掉你好；老首选、最近选择 / #57 / 置顶照旧；
//   removed ：表删掉 → 重新部署后又打不出来，编好的 pack 也删了。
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
static NSArray<NSString *> *Page(const char *input) {
    Type(input);
    NSMutableArray *page = [NSMutableArray array];
    RIME_STRUCT(RimeContext, context);
    if (api->get_context(session, &context)) {
        for (int i = 0; i < context.menu.num_candidates; ++i) [page addObject:@(context.menu.candidates[i].text)];
        api->free_context(&context);
    }
    api->clear_composition(session);
    return page;
}
static NSString *First(const char *input) { NSArray *page = Page(input); return page.count ? page[0] : nil; }
static BOOL AnyStartsWith(NSArray<NSString *> *page, NSString *prefix) {
    for (NSString *text in page) if ([text hasPrefix:prefix]) return YES;
    return NO;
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
static NSArray<NSString *> *LatencyInputs(NSString *share) {
    NSMutableArray<NSString *> *inputs = [NSMutableArray arrayWithArray:@[
        @"jingma", @"jingmahenhao", @"nihao", @"woyanwanle", @"woxianghetiandele", @"nihaom", @"xiangjinglininh"]];
    NSString *engineDir = [share stringByDeletingLastPathComponent];
    for (NSString *name in @[@"sentence_cases.json", @"sentence_holdout_cases.json"]) {
        NSData *data = [NSData dataWithContentsOfFile:[engineDir stringByAppendingPathComponent:name]];
        NSDictionary *json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
        for (NSDictionary *item in json[@"cases"]) if ([item[@"input"] isKindOfClass:NSString.class]) [inputs addObject:item[@"input"]];
    }
    return inputs;
}

int main(int argc, const char **argv) { @autoreleasepool {
    Check(argc == 5, @"usage: local-supplement-test share disposable-profile absent|present|removed times-out");
    NSString *profile = @(argv[2]);
    Check([profile containsString:@"quiettype-local-supplement."], @"Only a disposable profile is allowed");
    NSString *mode = @(argv[3]);
    BOOL present = [mode isEqualToString:@"present"];
    NSFileManager *files = NSFileManager.defaultManager;
    BOOL source = [files fileExistsAtPath:[profile stringByAppendingPathComponent:@"quiet_local.dict.yaml"]];
    Check(source == present, [NSString stringWithFormat:@"%@: quiet_local.dict.yaml %s", mode, source ? "should not exist" : "should exist"]);

    QTRimeEngine *engine = QTRimeEngine.sharedEngine; NSError *error = nil;
    double t0 = NowMs();
    Check([engine startWithSharedDirectory:@(argv[1]) userDirectory:profile error:&error], error.description ?: @"start");
    api = engine.api;
    session = [engine createSession];
    Check(session != 0, @"Session");
    [engine prepareRankingForSession:session];
    NSString *warm = First("nihao");
    double startMs = NowMs() - t0;
    Check(warm.length > 0, @"engine answers after start");

    BOOL table = [files fileExistsAtPath:[profile stringByAppendingPathComponent:@"build/quiet_local.table.bin"]];
    NSArray<NSString *> *word = Page("jingma");
    NSArray<NSString *> *sentence = Page("jingmahenhao");
    printf("{\"mode\":\"%s\",\"pack_table\":%s,\"jingma\":\"%s\",\"jingmahenhao\":\"%s\"}\n", mode.UTF8String, table ? "true" : "false",
           [word componentsJoinedByString:@" "].UTF8String, [sentence componentsJoinedByString:@" "].UTF8String);
    if (present) {
        Check(table, @"present: the pack is compiled into build/quiet_local.table.bin");
        Check([word.firstObject isEqualToString:@"鲸码"], [NSString stringWithFormat:@"present: jingma first 鲸码 (%@)", word]);
        Check(AnyStartsWith(sentence, @"鲸码"), [NSString stringWithFormat:@"present: pack words take part in sentences (jingmahenhao %@)", sentence]);
        Check([First("nihao") isEqualToString:@"你好"], @"present: low-weight 拟号 does not push 你好 off first place");
    } else {
        Check(!table, [NSString stringWithFormat:@"%@: no compiled pack left in build/", mode]);
        Check(![word containsObject:@"鲸码"] && !AnyStartsWith(sentence, @"鲸码"),
              [NSString stringWithFormat:@"%@: 鲸码 must not be typeable without the table (%@ / %@)", mode, word, sentence]);
    }
    // ---- 不动：老首选、用户坏例、最近选择 / #57 纠错记忆 / 置顶照旧优先（有没有补充表都一样）----
    struct { const char *input, *first; } keep[] = {
        {"nihaom", "你好吗"}, {"woyanwanle", "我演完了"}, {"xiangjinglininh", "向经理您好"}, {"enen", "嗯嗯"},
        {"shuodedui", "说得对"}, {"ni", "你"}, {"de", "的"},
    };
    for (size_t i = 0; i < sizeof keep / sizeof *keep; ++i) {
        NSString *first = First(keep[i].input);
        Check([first isEqualToString:@(keep[i].first)], [NSString stringWithFormat:@"%@: %s first %s, got %@", mode, keep[i].input, keep[i].first, first]);
    }
    api->set_property(session, "quiet_recent_choices", "shuodedui\t说的对\t3\n");
    Check([First("shuodedui") isEqualToString:@"说的对"], @"recent choice still first");
    api->set_property(session, "quiet_recent_choices", "");
    api->set_property(session, "quiet_learned_corrections", "enen\t恩恩\n");
    Check([First("enen") isEqualToString:@"恩恩"], @"#57 remembered correction still first");
    api->set_property(session, "quiet_learned_corrections", "");
    api->set_property(session, "quiet_candidate_rules", "shuodedui\t说的对\tpin\n");
    Check([First("shuodedui") isEqualToString:@"说的对"], @"pin rule still first");
    api->set_property(session, "quiet_candidate_rules", "");

    // ---- 每键耗时（每句 3 遍取每键最小），由 run 脚本和 absent 比 ----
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
    printf("{\"mode\":\"%s\",\"start_ms\":%.1f}\n", mode.UTF8String, startMs);
    printf("local supplement %s passed\n", mode.UTF8String);
    return 0;
}}
