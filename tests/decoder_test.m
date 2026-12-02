// #81 整句多路解码（第一阶段）+ 两三字词看上文：隔离目录真引擎（quiet_pinyin + 全部 lua 过滤器 + libquiet_neural.dylib）。
// 覆盖：用户坏例（woxianghetiandele 我想喝甜的了首选、woyanwanle 我验完了进候选、weili / zhidao 带上文、没上文不动）；
// 0.15–0.17 的老例子不变（很打工人、你好吗、必须的啊、抓紧、向经理您好、#59 改对的句子）；最近选择 / #57 / 置顶 / 隐藏照旧优先；
// 新整句上屏后进用户词库（暂停学习时不进）；只管全拼（简拼、带 '、太长的不解码）；降级（解码偏慢只停解码、整机慢原排序）；
// 长句压力（30+ 音节逐键）；每键额外耗时（同一会话三种模式交替：神经关 / 神经开解码关 / 都开，p95 ≤ 3ms）和内存增量。
// 用法：decoder-test <engine/share> <临时 profile> <libquiet_neural.dylib> [耗时用的 jsonl（带 context、input）] [latency-only]
#import <Foundation/Foundation.h>
#import "../src/QTRimeEngine.h"
#include <dlfcn.h>
#include <mach/mach.h>
#include <malloc/malloc.h>
#include <time.h>

static void Check(BOOL condition, NSString *message) {
    if (!condition) { fprintf(stderr, "FAIL: %s\n", message.UTF8String); exit(1); }
}
static RimeApi *api;
static RimeSessionId session;
static double NowMs(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec * 1e3 + t.tv_nsec / 1e6; }
static double FootprintMB(void) {
    task_vm_info_data_t info; mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) != KERN_SUCCESS) return -1;
    return info.phys_footprint / 1048576.0;
}
static double MallocInUseMB(void) {
    malloc_statistics_t stats = {0};
    malloc_zone_statistics(NULL, &stats);
    return stats.size_in_use / 1048576.0;
}
static void Set(const char *name, const char *value) { api->set_property(session, name, value); }
static NSString *Get(const char *name) {
    char buffer[512] = {0};
    api->get_property(session, name, buffer, sizeof buffer);
    return @(buffer);
}
static void Type(const char *input) {
    api->clear_composition(session);
    for (const char *p = input; *p; ++p) api->process_key(session, *p, 0);
}
static NSArray<NSString *> *Menu(const char *input, int limit) {
    Type(input);
    NSMutableArray *list = [NSMutableArray array];
    RimeCandidateListIterator iterator = {0};
    if (api->candidate_list_begin(session, &iterator)) {
        while (api->candidate_list_next(&iterator) && iterator.index < limit) [list addObject:@(iterator.candidate.text)];
        api->candidate_list_end(&iterator);
    }
    api->clear_composition(session);
    return list;
}
static NSString *First(const char *input) { return Menu(input, 1).firstObject ?: @""; }
static NSString *Commit(const char *input, int index) {
    Type(input);
    NSString *text = nil;
    if (api->select_candidate(session, (size_t)index)) {
        RIME_STRUCT(RimeCommit, commit);
        if (api->get_commit(session, &commit)) { text = commit.text ? @(commit.text) : nil; api->free_commit(&commit); }
    }
    api->clear_composition(session);
    return text;
}
static void Neural(BOOL on) { Set("quiet_neural", on ? "on" : "off"); }
static void Decoder(BOOL on) { Set("quiet_decoder", on ? "" : "off"); Set("quiet_phrase_context", on ? "" : "off"); }
static void Context(const char *text) { Set("quiet_neural_context", text); Set("quiet_neural_wait", "1"); First("a"); Set("quiet_neural_wait", ""); }
static double Percentile(NSMutableArray<NSNumber *> *values, double p) {
    if (!values.count) return 0;
    [values sortUsingSelector:@selector(compare:)];
    return values[(NSUInteger)(p * (values.count - 1) + 0.5)].doubleValue;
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
// 关 / 开解码各取一次首选，返回 开 的首选；off 写进 *before。
static NSString *Compare(const char *context, const char *input, NSString **before, NSString **reason) {
    Context(context);
    Decoder(NO); *before = First(input);
    Decoder(YES); NSString *after = First(input);
    *reason = Get("quiet_neural_last");
    printf("{\"input\":\"%s\",\"context\":\"%s\",\"off\":\"%s\",\"on\":\"%s\",\"reason\":\"%s\"}\n", input, context, (*before).UTF8String,
           after.UTF8String, (*reason).UTF8String);
    return after;
}

static NSMutableArray<NSDictionary *> *LatencyInputs(int argc, const char **argv) {
    NSMutableArray<NSDictionary *> *inputs = [NSMutableArray array];
    if (argc >= 5 && strcmp(argv[4], "latency-only")) {
        NSString *raw = [NSString stringWithContentsOfFile:@(argv[4]) encoding:NSUTF8StringEncoding error:NULL];
        Check(raw != nil, @"Latency input file");
        for (NSString *line in [raw componentsSeparatedByString:@"\n"]) {
            if (!line.length) continue;
            NSDictionary *row = [NSJSONSerialization JSONObjectWithData:[line dataUsingEncoding:NSUTF8StringEncoding] options:0 error:NULL];
            NSString *input = row[@"input"];
            if ([input isKindOfClass:NSString.class] && input.length && [input rangeOfCharacterFromSet:NSCharacterSet.lowercaseLetterCharacterSet.invertedSet].location == NSNotFound)
                [inputs addObject:@{@"input": input, @"context": [row[@"context"] isKindOfClass:NSString.class] ? row[@"context"] : @""}];
        }
    } else {
        NSString *engineDir = [@(argv[1]) stringByDeletingLastPathComponent];
        for (NSString *name in @[@"sentence_cases.json", @"sentence_holdout_cases.json"]) {
            NSData *data = [NSData dataWithContentsOfFile:[engineDir stringByAppendingPathComponent:name]];
            NSDictionary *json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
            for (NSDictionary *item in json[@"cases"]) if ([item[@"input"] isKindOfClass:NSString.class]) [inputs addObject:@{@"input": item[@"input"], @"context": @""}];
        }
        [inputs addObject:@{@"input": @"woxianghetiandele", @"context": @""}];
        [inputs addObject:@{@"input": @"chuxizhetaiduole", @"context": @"对于在圣彼得广场举行的葬礼，"}];
        [inputs addObject:@{@"input": @"weili", @"context": @"就以这个"}];
    }
    return inputs;
}

int main(int argc, const char **argv) { @autoreleasepool {
    Check(argc >= 4 && argc <= 6, @"usage: decoder-test share disposable-profile libquiet_neural.dylib [latency.jsonl] [latency-only]");
    NSString *profile = @(argv[2]);
    Check([profile containsString:@"quiettype-decoder."], @"Only a disposable profile is allowed");
    BOOL latencyOnly = !strcmp(argv[argc - 1], "latency-only");
    QTRimeEngine *engine = QTRimeEngine.sharedEngine; NSError *error = nil;
    Check([engine startWithSharedDirectory:@(argv[1]) userDirectory:profile error:&error], error.description ?: @"start");
    api = engine.api;
    session = [engine createSession];
    Check(session != 0, @"Session");
    [engine prepareRankingForSession:session];
    Set("quiet_neural_module", argv[3]);
    Set("quiet_neural_debug", "1");
    void *handle = dlopen(argv[3], RTLD_NOW);
    void (*setScoreEwma)(double) = handle ? (void (*)(double))dlsym(handle, "quiet_neural_test_set_score_ewma") : NULL;
    void (*setDecodeEwma)(double) = handle ? (void (*)(double))dlsym(handle, "quiet_neural_test_set_decode_ewma") : NULL;
    void (*decodeStats)(double *, long *, long *) = handle ? (void (*)(double *, long *, long *))dlsym(handle, "quiet_neural_test_decode_stats") : NULL;
    Check(setScoreEwma && setDecodeEwma && decodeStats, @"Test hooks");
    NSMutableArray<NSDictionary *> *inputs = LatencyInputs(argc, argv);

    // 内存基线：神经开、解码关，把耗时用的句子打一遍（模型、上文缓存都在了）。
    Neural(YES); Decoder(NO);
    Context("");
    for (NSUInteger i = 0; i < MIN(inputs.count, 200); ++i) First([inputs[i][@"input"] UTF8String]);
    double heapDecoderOff = MallocInUseMB(), footprintDecoderOff = FootprintMB();
    Decoder(YES);
    Set("quiet_neural_wait", "1"); First("woxianghetiandele"); Set("quiet_neural_wait", "");
    // 解码开着把同样的句子再打一遍（词典映射、编码缓存、前缀缓存都用上了），和关着那次比。
    for (NSUInteger i = 0; i < MIN(inputs.count, 200); ++i) First([inputs[i][@"input"] UTF8String]);
    double heapDecoderOn = MallocInUseMB(), footprintDecoderOn = FootprintMB();

    if (!latencyOnly) {
        NSString *before = nil, *reason = nil, *after = nil;
        // ---- 用户坏例 ----
        after = Compare("", "woxianghetiandele", &before, &reason);
        Check([before isEqualToString:@"我想和提案的了"], @"woxianghetiandele baseline is 我想和提案的了");
        Check([after isEqualToString:@"我想喝甜的了"], [NSString stringWithFormat:@"woxianghetiandele → 我想喝甜的了, got %@ (%@)", after, reason]);
        Check([reason containsString:@"| dec moved"], @"woxianghetiandele moved by the decoder");
        NSArray *menu = Menu("woxianghetiandele", 9);
        Check([menu containsObject:@"我想和提案的了"], @"Old first still on page 1");
        Context("");
        NSArray *yan = Menu("woyanwanle", 40);
        printf("{\"woyanwanle\":\"%s\",\"index\":%ld}\n", [yan.firstObject UTF8String], (long)[yan indexOfObject:@"我验完了"]);
        Check([yan containsObject:@"我验完了"], @"woyanwanle: 我验完了 is a candidate");
        Check([yan.firstObject isEqualToString:@"我演完了"], @"woyanwanle first stays 我演完了 (needs learning / #83)");
        after = Compare("就以这个", "weili", &before, &reason);
        Check([before isEqualToString:@"威力"] && [after isEqualToString:@"为例"], [NSString stringWithFormat:@"weili after 就以这个 → 为例, got %@ (%@)", after, reason]);
        after = Compare("还有谁", "zhidao", &before, &reason);
        Check([after isEqualToString:@"知道"], @"zhidao after 还有谁 → 知道");
        after = Compare("", "touqian", &before, &reason);
        Check([after isEqualToString:before], @"touqian without context unchanged");
        after = Compare("", "weili", &before, &reason);
        Check([after isEqualToString:before] && [after isEqualToString:@"威力"], @"weili without context unchanged");

        // ---- 老例子不变 ----
        struct { const char *context, *input, *first; BOOL prefix; } keep[] = {
            {"", "hendagongren", "很打工人", NO},
            {"今天又加班了，", "hendagongren", "很打工人", NO},
            {"", "nihaom", "你好吗", NO},
            {"", "bixudea", "必须的啊", NO},
            {"", "zhuajing", "抓紧", YES},
            {"", "xiangjinglininh", "向经理您好", NO},
            {"", "gongwangfubucuo", "恭王府不错", NO},
            {"周边的餐馆有东来顺(前门大街店), ", "beijingquanjude", "北京全聚德", NO},
            {"对于在圣彼得广场举行的葬礼，", "chuxizhetaiduole", "出席者太多了", NO},
            {"植物在自然环境中状态最好。因此要抵住诱惑，", "buquzhaidiaozhiwu", "不去摘掉植物", NO},
            {"", "shiwuyizhongzhidaode", "是无意中知道的", NO},
            {"", "women", "我们", NO},
        };
        for (size_t i = 0; i < sizeof keep / sizeof *keep; ++i) {
            after = Compare(keep[i].context, keep[i].input, &before, &reason);
            BOOL ok = keep[i].prefix ? [after hasPrefix:@(keep[i].first)] : [after isEqualToString:@(keep[i].first)];
            Check(ok, [NSString stringWithFormat:@"%s keeps %s, got %@ (%@)", keep[i].input, keep[i].first, after, reason]);
        }

        // ---- 只管全拼 ----
        Context("");
        First("zhjg"); Check(![Get("quiet_neural_last") containsString:@"dec"], @"Abbreviation zhjg is not decoded");
        First("wo'xiang"); Check(![Get("quiet_neural_last") containsString:@"dec"], @"Explicit ' is not decoded");
        NSString *tooLong = @"zhonghuarenmingongheguoguowuyuanzongliliqiangzaibeijingrenmindahuitangzhaokai";
        Check(tooLong.length > 60, @"long input");
        NSString *longFirst = First(tooLong.UTF8String);
        Check(longFirst.length > 0 && ![Get("quiet_neural_last") containsString:@"dec moved"], @"Over 60 letters: not decoded, no crash");

        // ---- 后面的过滤器照旧优先 ----
        Context("");
        Set("quiet_learned_corrections", "woxianghetiandele\t我想和提案的了\n");
        Check([First("woxianghetiandele") isEqualToString:@"我想和提案的了"], @"#57 remembered correction still first");
        Set("quiet_learned_corrections", "");
        Set("quiet_recent_choices", "woxianghetiandele\t我想和田的了\t1\n");
        Check([First("woxianghetiandele") isEqualToString:@"我想和田的了"], @"Recent choice still first");
        Set("quiet_recent_choices", "");
        Set("quiet_candidate_rules", "woxianghetiandele\t我想和提案的了\tpin\n");
        Check([First("woxianghetiandele") isEqualToString:@"我想和提案的了"], @"Pin rule still first");
        Set("quiet_candidate_rules", "woxianghetiandele\t我想喝甜的了\thide\n");
        Check(![Menu("woxianghetiandele", 9) containsObject:@"我想喝甜的了"], @"Hide rule hides the decoder pick");
        Set("quiet_candidate_rules", "");
        Set("quiet_learned_corrections", "weili\t威力\n");
        Context("就以这个");
        Check([First("weili") isEqualToString:@"威力"], @"#57 still beats the context phrase pick");
        Set("quiet_learned_corrections", "");

        // ---- 降级 ----
        Context("植物在自然环境中状态最好。因此要抵住诱惑，");
        setDecodeEwma(50);
        NSString *slowFirst = First("buquzhaidiaozhiwu");
        NSString *slowReason = Get("quiet_neural_last");
        printf("{\"decode_slow\":\"%s\",\"reason\":\"%s\"}\n", slowFirst.UTF8String, slowReason.UTF8String);
        Check([slowFirst isEqualToString:@"不去摘掉植物"] && ![slowReason containsString:@"dec"], @"Decoder slow: #59 still works, no decoding");
        int probes = 0;
        for (; probes < 40 && ![Get("quiet_neural_last") containsString:@"dec"]; ++probes) First("buquzhaidiaozhiwu");
        printf("{\"decode_slow_recovery_inputs\":%d}\n", probes);
        Check([Get("quiet_neural_last") containsString:@"dec"], @"Decoder recovers after a fast probe");
        Context("");
        Decoder(NO); NSArray *plain = Menu("woxianghetiandele", 9); Decoder(YES);
        setScoreEwma(50);
        Check([Menu("woxianghetiandele", 9) isEqualToArray:plain] && [Get("quiet_neural_last") isEqualToString:@"slow"], @"Slow device: original order");
        setScoreEwma(0);
        Set("quiet_neural_budget_ms", "0");
        Check([Menu("woxianghetiandele", 9) isEqualToArray:plain] && [Get("quiet_neural_last") isEqualToString:@"budget"], @"Time budget: original order");
        Set("quiet_neural_budget_ms", "");

        // ---- 学习：选解码器造的整句上屏后进用户词库 ----
        Context("");
        Set("quiet_pause_learning", "1");
        Check([Commit("woxianghetiandele", 0) isEqualToString:@"我想喝甜的了"], @"Commit decoder sentence (paused)");
        Set("quiet_pause_learning", "");
        Decoder(NO);
        Check([First("woxianghetiandele") isEqualToString:@"我想和提案的了"], @"Paused learning: not written to the user dictionary");
        Decoder(YES);
        Check([Commit("woxianghetiandele", 0) isEqualToString:@"我想喝甜的了"], @"Commit decoder sentence");
        Decoder(NO);
        NSString *learned = First("woxianghetiandele");
        printf("{\"learned_first_with_decoder_off\":\"%s\"}\n", learned.UTF8String);
        Check([learned isEqualToString:@"我想喝甜的了"], @"Committed decoder sentence is learned (native path finds it)");
        Decoder(YES);
        Check([First("woxianghetiandele") isEqualToString:@"我想喝甜的了"], @"Learned sentence stays first");
        printf("decoder regression passed\n");
    }

    // ---- 长句压力：逐键打 30+ 音节（池子、前缀缓存满了重来），每键耗时、首选覆盖整串 ----
    Context("");
    const char *stress[] = {
        "zhonghuarenmingongheguoguowuyuanzonglizaibeijingzhaokaihuiyi",
        "womenyaojianchiyirenminweizhongxindefazhansixiangbuduantuijin",
        "jintiantianqihenhaowomenyiqiqugongyuansanburanhouchifan",
    };
    for (size_t i = 0; i < sizeof stress / sizeof *stress; ++i) {
        size_t n = strlen(stress[i]);
        double times[128], worst = 0;
        TimeKeys(stress[i], times);
        for (size_t k = 0; k < n; ++k) if (times[k] > worst) worst = times[k];
        double lastMs = 0; long fresh = 0, calls = 0; decodeStats(&lastMs, &fresh, &calls);
        NSString *first = First(stress[i]);
        printf("{\"stress\":\"%s\",\"letters\":%zu,\"first\":\"%s\",\"worst_key_ms\":%.2f,\"reason\":\"%s\"}\n", stress[i], n, first.UTF8String, worst,
               Get("quiet_neural_last").UTF8String);
        Check(first.length > 0, @"Stress: has a first candidate");
    }

    // ---- 每键额外耗时：同一会话三种模式交替（0 = 神经关，1 = 神经开解码关，2 = 都开），每种两遍取每键最小 ----
    NSMutableArray<NSNumber *> *extraAll = [NSMutableArray array], *extraDecoder = [NSMutableArray array], *extraNeural = [NSMutableArray array];
    NSMutableArray<NSNumber *> *onTimes = [NSMutableArray array], *offTimes = [NSMutableArray array];
    long keys = 0;
    for (NSDictionary *item in inputs) {
        const char *input = [item[@"input"] UTF8String];
        size_t n = strlen(input);
        if (!n || n > 120) continue;
        Context([item[@"context"] UTF8String]);
        double best[3][128];
        for (int m = 0; m < 3; ++m) for (size_t k = 0; k < n; ++k) best[m][k] = 1e9;
        for (int r = 0; r < 2; ++r) {
            for (int step = 0; step < 3; ++step) {
                int mode = (r + step) % 3;
                Neural(mode > 0); Decoder(mode == 2);
                double times[128];
                TimeKeys(input, times);
                for (size_t k = 0; k < n; ++k) if (times[k] < best[mode][k]) best[mode][k] = times[k];
            }
        }
        for (size_t k = 0; k < n; ++k) {
            [extraAll addObject:@(best[2][k] - best[0][k])];
            [extraDecoder addObject:@(best[2][k] - best[1][k])];
            [extraNeural addObject:@(best[1][k] - best[0][k])];
            [onTimes addObject:@(best[2][k])]; [offTimes addObject:@(best[0][k])];
        }
        keys += n;
    }
    Neural(YES); Decoder(YES);
    double heapEnd = MallocInUseMB();
    double p95 = Percentile(extraAll, 0.95);
    printf("{\"latency\":{\"sentences\":%lu,\"keys\":%ld,\"extra_all_p50_ms\":%.3f,\"extra_all_p95_ms\":%.3f,\"extra_all_max_ms\":%.3f,"
           "\"extra_decoder_p50_ms\":%.3f,\"extra_decoder_p95_ms\":%.3f,\"extra_decoder_max_ms\":%.3f,\"extra_neural59_p95_ms\":%.3f,"
           "\"on_p95_ms\":%.3f,\"off_p95_ms\":%.3f}}\n",
           (unsigned long)inputs.count, keys, Percentile(extraAll, 0.5), p95, Percentile(extraAll, 1.0),
           Percentile(extraDecoder, 0.5), Percentile(extraDecoder, 0.95), Percentile(extraDecoder, 1.0), Percentile(extraNeural, 0.95),
           Percentile(onTimes, 0.95), Percentile(offTimes, 0.95));
    printf("{\"memory\":{\"heap_decoder_off_mb\":%.1f,\"heap_decoder_on_mb\":%.1f,\"heap_increase_mb\":%.1f,"
           "\"footprint_decoder_off_mb\":%.1f,\"footprint_decoder_on_mb\":%.1f,\"footprint_increase_mb\":%.1f,\"heap_after_latency_mb\":%.1f}}\n",
           heapDecoderOff, heapDecoderOn, heapDecoderOn - heapDecoderOff, footprintDecoderOff, footprintDecoderOn, footprintDecoderOn - footprintDecoderOff, heapEnd);
    Check(p95 <= 3.0, [NSString stringWithFormat:@"Per-key extra time (neural + decoder vs off) p95 %.3fms <= 3ms", p95]);
    Check(heapDecoderOn - heapDecoderOff <= 30, [NSString stringWithFormat:@"Decoder memory increase %.1fMB <= 30MB", heapDecoderOn - heapDecoderOff]);
    printf("decoder test passed\n");
    return 0;
}}
