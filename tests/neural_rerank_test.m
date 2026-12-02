// #59 本地神经重排：隔离目录真引擎（quiet_pinyin + 全部 lua 过滤器 + libquiet_neural.dylib）。
// 覆盖：上文起作用、只换整句、专名门控、不动 nihaom / 词库整词、#57 纠错记忆 / 最近选择 / 置顶 / 金刚区 /
// 用户词照旧优先、选中整段上屏、模型缺失 / 模块缺失降级、限时降级（前面已用超时、低性能），
// 以及每键额外耗时（同一会话开 / 关对照，p95 ≤ 3ms；首键冷启动、模型首次打分单独报）和内存增量。
// 用法：neural-rerank-test <engine/share> <临时 profile> <libquiet_neural.dylib> [耗时用的 jsonl（带 context、input）]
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
// 堆上正在用的字节（所有 malloc 区），模型权重、上文缓存都在堆上。
static double MallocInUseMB(void) {
    malloc_statistics_t stats = {0};
    malloc_zone_statistics(NULL, &stats);
    return stats.size_in_use / 1048576.0;
}
static void Set(const char *name, const char *value) { api->set_property(session, name, value); }
static NSString *Get(const char *name) {
    char buffer[256] = {0};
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
    RIME_STRUCT(RimeContext, context);
    BOOL composing = NO;
    if (api->get_context(session, &context)) { composing = context.composition.length > 0; api->free_context(&context); }
    api->clear_composition(session);
    return composing ? nil : text;
}
static void On(BOOL on) { Set("quiet_neural", on ? "on" : "off"); }
// 上文：设好后等后台缓存算完（输入法里是上屏后异步算，下一次打字前早就好了）。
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

int main(int argc, const char **argv) { @autoreleasepool {
    Check(argc == 4 || argc == 5, @"usage: neural-rerank-test share disposable-profile libquiet_neural.dylib [latency.jsonl]");
    NSString *profile = @(argv[2]);
    Check([profile containsString:@"quiettype-neural."], @"Only a disposable profile is allowed");
    QTRimeEngine *engine = QTRimeEngine.sharedEngine; NSError *error = nil;
    Check([engine startWithSharedDirectory:@(argv[1]) userDirectory:profile error:&error], error.description ?: @"start");
    api = engine.api;
    session = [engine createSession];
    Check(session != 0, @"Session");
    [engine prepareRankingForSession:session];
    Set("quiet_neural_module", argv[3]);
    Set("quiet_neural_debug", "1");

    // 耗时 / 内存用的句子（fixedCases 后面才定义，这里先用默认集合，最后补上）。
    const char *fixedContexts[][2] = {
        {"对于在圣彼得广场举行的葬礼，", "chuxizhetaiduole"},
        {"植物在自然环境中状态最好。因此要抵住诱惑，", "buquzhaidiaozhiwu"},
    };
    NSMutableArray<NSDictionary *> *inputs = [NSMutableArray array];
    if (argc == 5) {
        NSString *raw = [NSString stringWithContentsOfFile:@(argv[4]) encoding:NSUTF8StringEncoding error:NULL];
        Check(raw != nil, @"Latency input file");
        for (NSString *line in [raw componentsSeparatedByString:@"\n"]) {
            if (!line.length) continue;
            NSDictionary *row = [NSJSONSerialization JSONObjectWithData:[line dataUsingEncoding:NSUTF8StringEncoding] options:0 error:NULL];
            if ([row[@"input"] isKindOfClass:NSString.class]) [inputs addObject:@{@"input": row[@"input"], @"context": [row[@"context"] isKindOfClass:NSString.class] ? row[@"context"] : @""}];
        }
    } else {
        NSString *engineDir = [@(argv[1]) stringByDeletingLastPathComponent];
        for (NSString *name in @[@"sentence_cases.json", @"sentence_holdout_cases.json"]) {
            NSData *data = [NSData dataWithContentsOfFile:[engineDir stringByAppendingPathComponent:name]];
            NSDictionary *json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
            for (NSDictionary *item in json[@"cases"]) if ([item[@"input"] isKindOfClass:NSString.class]) [inputs addObject:@{@"input": item[@"input"], @"context": @""}];
        }
        for (size_t i = 0; i < sizeof fixedContexts / sizeof *fixedContexts; ++i)
            [inputs addObject:@{@"input": @(fixedContexts[i][1]), @"context": @(fixedContexts[i][0])}];
    }

    // ---- 关着时不加载模块、不动顺序；内存基线：关着把耗时用的句子全打一遍之后 ----
    On(NO);
    for (NSDictionary *item in inputs) { Set("quiet_neural_context", [item[@"context"] UTF8String]); First([item[@"input"] UTF8String]); }
    double memoryOff = FootprintMB(), heapOff = MallocInUseMB();
    First("chuxizhetaiduole");
    Check([Get("quiet_neural_last") isEqualToString:@""], @"Off: filter does nothing");

    // ---- 首键冷启动：第一次打开后第一键（dlopen + 发起后台加载，不等模型） ----
    // 先关着打一次同样的键，把引擎自己的冷路径（单个声母的字频排序等）排除掉。
    double t0 = NowMs();
    api->process_key(session, 'c', 0);
    RIME_STRUCT(RimeContext, warmContext);
    if (api->get_context(session, &warmContext)) api->free_context(&warmContext);
    double offKey = NowMs() - t0;
    api->clear_composition(session);
    // 环境变量 QT_NEURAL_PRELOAD=1：照宿主的做法，先在后台 dlopen + quiet_neural_preload，等它载完再按第一键
    // （输入法里引擎就绪、设置是开的时候就这么做）。不设：最坏情况，第一键才 dlopen（刚编出来的库第一次载入还要过系统校验）。
    BOOL preloadMode = getenv("QT_NEURAL_PRELOAD") && !strcmp(getenv("QT_NEURAL_PRELOAD"), "1");
    if (preloadMode) {
        NSString *modelDir = [@(argv[1]) stringByAppendingPathComponent:@"quiet_neural"];
        Set("quiet_neural_model", modelDir.UTF8String);
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        const char *module = argv[3];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            void *h = dlopen(module, RTLD_NOW | RTLD_LOCAL);
            void (*preload)(const char *) = h ? (void (*)(const char *))dlsym(h, "quiet_neural_preload") : NULL;
            if (preload) preload(modelDir.fileSystemRepresentation);
            dispatch_semaphore_signal(done);
        });
        dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
        [NSThread sleepForTimeInterval:0.5];
    }
    On(YES);
    Set("quiet_neural_context", "");
    t0 = NowMs();
    api->process_key(session, 'c', 0);
    RIME_STRUCT(RimeContext, coldContext);
    if (api->get_context(session, &coldContext)) api->free_context(&coldContext);
    double coldKey = NowMs() - t0;
    api->clear_composition(session);
    // 模型加载完要多久（后台）。
    t0 = NowMs();
    Set("quiet_neural_wait", "1"); First("chuxizhetaiduole"); Set("quiet_neural_wait", "");
    double readyMs = NowMs() - t0;
    // 第一次真的打分的那一键（权重页第一次被碰到）。
    Context("对于在圣彼得广场举行的葬礼，");
    Type("chuxizhetaiduol");
    t0 = NowMs();
    api->process_key(session, 'e', 0);
    RIME_STRUCT(RimeContext, firstScored);
    if (api->get_context(session, &firstScored)) api->free_context(&firstScored);
    double firstScoredKey = NowMs() - t0;
    api->clear_composition(session);
    double heapLoaded = MallocInUseMB(), footprintLoaded = FootprintMB();
    printf("{\"cold_start\":{\"preloaded\":%s,\"same_key_off_ms\":%.3f,\"first_key_on_ms\":%.3f,\"model_ready_ms\":%.1f,\"first_scored_key_ms\":%.3f}}\n",
           preloadMode ? "true" : "false", offKey, coldKey, readyMs, firstScoredKey);
    if (preloadMode) { printf("neural rerank cold start (preloaded) measured\n"); return 0; }

    // ---- 上文起作用：离线评测里改对的句子（分差都 > 0.7） ----
    struct { const char *context, *input, *gold; } fixedCases[] = {
        {"对于在圣彼得广场举行的葬礼，", "chuxizhetaiduole", "出席者太多了"},
        {"植物在自然环境中状态最好。因此要抵住诱惑，", "buquzhaidiaozhiwu", "不去摘掉植物"},
        {"巴塞罗那的官方语言为加泰罗尼亚语和西班牙语。大约一半的当地人更愿意说加泰罗尼亚语，绝大多数人都听懂加泰罗尼亚语，", "zhiyuxibanyayu", "至于西班牙语"},
        {"", "shiwuyizhongzhidaode", "是无意中知道的"},
    };
    for (size_t i = 0; i < sizeof fixedCases / sizeof *fixedCases; ++i) {
        Context(fixedCases[i].context);
        On(NO);
        NSString *before = First(fixedCases[i].input);
        On(YES);
        NSArray *menu = Menu(fixedCases[i].input, 9);
        NSString *reason = Get("quiet_neural_last");
        printf("{\"input\":\"%s\",\"off\":\"%s\",\"on\":\"%s\",\"reason\":\"%s\"}\n", fixedCases[i].input, before.UTF8String,
               [menu.firstObject UTF8String], reason.UTF8String);
        Check(![before isEqualToString:@(fixedCases[i].gold)], [NSString stringWithFormat:@"%s: baseline is wrong (%@)", fixedCases[i].input, before]);
        Check([menu.firstObject isEqualToString:@(fixedCases[i].gold)], [NSString stringWithFormat:@"%s → %s, got %@ (%@)", fixedCases[i].input, fixedCases[i].gold, menu.firstObject, reason]);
        // 原首选还在第一页；选中新首选整段上屏。
        Check([menu indexOfObject:before] != NSNotFound && [menu indexOfObject:before] > 0, @"Old first still on page 1");
        // 只拿最后一句试上屏（上屏会学进用户词库，后面的用例还要用前几句）。
        if (i + 1 == sizeof fixedCases / sizeof *fixedCases)
            Check([Commit(fixedCases[i].input, 0) isEqualToString:@(fixedCases[i].gold)], @"Moved sentence commits whole input");
    }
    // 上文真的被用到：同一个输入，换个上文分数就变（打分结果写在 quiet_neural_last 里）。
    Context("对于在圣彼得广场举行的葬礼，");
    First("chuxizhetaiduole"); NSString *withContext = Get("quiet_neural_last");
    Context("");
    First("chuxizhetaiduole"); NSString *withoutContext = Get("quiet_neural_last");
    printf("{\"context_effect\":{\"with\":\"%s\",\"without\":\"%s\"}}\n", withContext.UTF8String, withoutContext.UTF8String);
    Check(![withContext isEqualToString:withoutContext], @"Context changes the model score");

    // ---- 门控：专名、词库整词、末尾简拼、单字 ----
    struct { const char *context, *input, *first, *reason; } gated[] = {
        {"", "gongwangfubucuo", "恭王府不错", "name"},           // 模型想换成「工往复不错」
        {"周边的餐馆有东来顺(前门大街店), ", "beijingquanjude", "北京全聚德", "name"},
        // 原首选是「很 + 打工 + 人」拼的，组成的词里没有 3 字词；按读音再查词库才认出「打工人」（用户 12-01 截图）。
        {"", "hendagongren", "很打工人", "name"},
        {"今天又加班了，", "hendagongren", "很打工人", "name"},
        {"", "nihaom", "你好吗", NULL},
        {"", "zhuajing", NULL, "gate"},
        {"", "women", "我们", "gate"},
        {"", "shi", NULL, NULL},
    };
    for (size_t i = 0; i < sizeof gated / sizeof *gated; ++i) {
        Context(gated[i].context);
        On(NO);
        NSString *before = First(gated[i].input);
        On(YES);
        NSString *after = First(gated[i].input);
        NSString *reason = Get("quiet_neural_last");
        printf("{\"input\":\"%s\",\"off\":\"%s\",\"on\":\"%s\",\"reason\":\"%s\"}\n", gated[i].input, before.UTF8String, after.UTF8String, reason.UTF8String);
        Check([after isEqualToString:before], [NSString stringWithFormat:@"%s unchanged (%@ → %@, %@)", gated[i].input, before, after, reason]);
        if (gated[i].first) Check([after isEqualToString:@(gated[i].first)], [NSString stringWithFormat:@"%s first %s", gated[i].input, gated[i].first]);
        if (gated[i].reason) Check([reason hasPrefix:@(gated[i].reason)], [NSString stringWithFormat:@"%s gated by %s, got %@", gated[i].input, gated[i].reason, reason]);
    }

    // ---- 学过的、记住的、置顶的照旧优先（都在 quiet_neural 后面的过滤器里） ----
    Context("对于在圣彼得广场举行的葬礼，");
    Check([First("chuxizhetaiduole") isEqualToString:@"出席者太多了"], @"Neural pick before overrides");
    Set("quiet_learned_corrections", "chuxizhetaiduole\t出席着太多了\n");
    Check([First("chuxizhetaiduole") isEqualToString:@"出席着太多了"], @"#57 remembered correction still first");
    Set("quiet_learned_corrections", "");
    Set("quiet_recent_choices", "chuxizhetaiduole\t出席着太多了\t1\n");
    Check([First("chuxizhetaiduole") isEqualToString:@"出席着太多了"], @"Recent choice still first");
    Set("quiet_recent_choices", "");
    Set("quiet_candidate_rules", "chuxizhetaiduole\t出席着太多了\tpin\n");
    Check([First("chuxizhetaiduole") isEqualToString:@"出席着太多了"], @"Pin rule still first");
    Set("quiet_candidate_rules", "chuxizhetaiduole\t出席者太多了\thide\n");
    Check(![Menu("chuxizhetaiduole", 9) containsObject:@"出席者太多了"], @"Hide rule still hides the neural pick");
    Set("quiet_candidate_rules", "");
    Check([First("chuxizhetaiduole") isEqualToString:@"出席者太多了"], @"Neural pick back after overrides removed");
    // 用户词：选过 3 次「出席着太多了」以后原生首选是学过的词（不是整句），不再换。
    for (int i = 0; i < 3; ++i) {
        NSInteger index = [Menu("chuxizhetaiduole", 9) indexOfObject:@"出席着太多了"];
        Check(index != NSNotFound, @"出席着太多了 on page 1");
        Check([Commit("chuxizhetaiduole", (int)index) isEqualToString:@"出席着太多了"], @"Commit learned sentence");
    }
    NSString *learned = First("chuxizhetaiduole");
    printf("{\"learned\":\"出席着太多了\",\"first_after\":\"%s\",\"reason\":\"%s\"}\n", learned.UTF8String, Get("quiet_neural_last").UTF8String);
    Check([learned isEqualToString:@"出席着太多了"], @"A sentence the user chose is not pushed down by the model");

    // ---- 降级：限时（前面已用超时）、低性能、模型缺失、模块缺失 ----
    Context("植物在自然环境中状态最好。因此要抵住诱惑，");
    On(NO); NSArray *baseline = Menu("buquzhaidiaozhiwu", 9); On(YES);
    Check(![Menu("buquzhaidiaozhiwu", 9) isEqualToArray:baseline], @"Model reorders before fallback checks");
    Set("quiet_neural_budget_ms", "0");
    Check([Menu("buquzhaidiaozhiwu", 9) isEqualToArray:baseline] && [Get("quiet_neural_last") isEqualToString:@"budget"], @"Time budget exceeded: original order");
    Set("quiet_neural_budget_ms", "");
    void *handle = dlopen(argv[3], RTLD_NOW);
    void (*setEwma)(double) = handle ? (void (*)(double))dlsym(handle, "quiet_neural_test_set_score_ewma") : NULL;
    Check(setEwma != NULL, @"Test hook");
    setEwma(50);
    Check([Menu("buquzhaidiaozhiwu", 9) isEqualToArray:baseline] && [Get("quiet_neural_last") isEqualToString:@"slow"], @"Slow device: original order");
    int probes = 0;
    for (; probes < 40 && [Get("quiet_neural_last") isEqualToString:@"slow"]; ++probes) First("buquzhaidiaozhiwu");
    printf("{\"slow_recovery_inputs\":%d}\n", probes);
    Check(![Get("quiet_neural_last") isEqualToString:@"slow"], @"Recovers after a fast probe");
    Set("quiet_neural_model", [profile stringByAppendingPathComponent:@"no-such-model"].UTF8String);
    Set("quiet_neural_wait", "1");
    NSArray *missing = Menu("buquzhaidiaozhiwu", 9);
    Set("quiet_neural_wait", "");
    printf("{\"missing_model\":\"%s\"}\n", Get("quiet_neural_last").UTF8String);
    Check([missing isEqualToArray:baseline] && [Get("quiet_neural_last") isEqualToString:@"missing"], @"Missing model: original order");
    // 坏模型文件（截断的 lm_step.ort）：加载失败，退回原排序。
    NSString *broken = [profile stringByAppendingPathComponent:@"broken-model"];
    [NSFileManager.defaultManager createDirectoryAtPath:broken withIntermediateDirectories:YES attributes:nil error:NULL];
    NSString *modelDir = [@(argv[1]) stringByAppendingPathComponent:@"quiet_neural"];
    for (NSString *name in @[@"model.json", @"vocab.json"])
        [NSFileManager.defaultManager copyItemAtPath:[modelDir stringByAppendingPathComponent:name] toPath:[broken stringByAppendingPathComponent:name] error:NULL];
    NSData *ort = [NSData dataWithContentsOfFile:[modelDir stringByAppendingPathComponent:@"lm_step.ort"]];
    [[ort subdataWithRange:NSMakeRange(0, ort.length / 3)] writeToFile:[broken stringByAppendingPathComponent:@"lm_step.ort"] atomically:YES];
    Set("quiet_neural_model", broken.UTF8String);
    Set("quiet_neural_wait", "1");
    NSArray *corrupt = Menu("buquzhaidiaozhiwu", 9);
    Set("quiet_neural_wait", "");
    printf("{\"broken_model\":\"%s\"}\n", Get("quiet_neural_last").UTF8String);
    Check([corrupt isEqualToArray:baseline] && [Get("quiet_neural_last") isEqualToString:@"failed"], @"Broken model: original order");
    Set("quiet_neural_model", "");
    Set("quiet_neural_wait", "1"); First("buquzhaidiaozhiwu"); Set("quiet_neural_wait", "");
    Check([First("buquzhaidiaozhiwu") isEqualToString:@"不去摘掉植物"], @"Back to the bundled model");
    Set("quiet_neural_module", [profile stringByAppendingPathComponent:@"no-such-module.dylib"].UTF8String);
    Check([Menu("buquzhaidiaozhiwu", 9) isEqualToArray:baseline] && [Get("quiet_neural_last") isEqualToString:@"module"], @"Missing module: original order");
    Set("quiet_neural_module", argv[3]);

    NSMutableArray<NSNumber *> *extra = [NSMutableArray array], *onTimes = [NSMutableArray array], *offTimes = [NSMutableArray array];
    NSMutableArray<NSNumber *> *rawOn = [NSMutableArray array], *rawOff = [NSMutableArray array];
    long scored = 0;
    for (NSDictionary *item in inputs) {
        const char *input = [item[@"input"] UTF8String];
        size_t n = strlen(input);
        if (!n || n > 256) continue;
        Context([item[@"context"] UTF8String]);
        double best[2][256];
        for (int m = 0; m < 2; ++m) for (size_t k = 0; k < n; ++k) best[m][k] = 1e9;
        for (int r = 0; r < 3; ++r) {
            for (int step = 0; step < 2; ++step) {
                int mode = (r + step) % 2;
                On(mode == 0);
                double times[256];
                TimeKeys(input, times);
                for (size_t k = 0; k < n; ++k) {
                    if (times[k] < best[mode][k]) best[mode][k] = times[k];
                    if (r == 0) [(mode == 0 ? rawOn : rawOff) addObject:@(times[k])];
                }
                if (mode == 0 && [Get("quiet_neural_last") hasPrefix:@"m"]) scored++;
            }
        }
        for (size_t k = 0; k < n; ++k) {
            [extra addObject:@(best[0][k] - best[1][k])];
            [onTimes addObject:@(best[0][k])]; [offTimes addObject:@(best[1][k])];
        }
    }
    // 内存：开着把同样的句子再打一遍（模型已载入、上文缓存在），和关着那次比。
    On(NO);
    for (NSDictionary *item in inputs) { Set("quiet_neural_context", [item[@"context"] UTF8String]); First([item[@"input"] UTF8String]); }
    double heapOffPass = MallocInUseMB();
    On(YES);
    for (NSDictionary *item in inputs) { Set("quiet_neural_context", [item[@"context"] UTF8String]); First([item[@"input"] UTF8String]); }
    double memoryOn = FootprintMB();
    double p95 = Percentile(extra, 0.95);
    printf("{\"latency\":{\"sentences\":%lu,\"keys\":%lu,\"extra_p50_ms\":%.3f,\"extra_p95_ms\":%.3f,\"extra_max_ms\":%.3f,"
           "\"scored_sentences\":%ld,\"on_p95_ms\":%.3f,\"off_p95_ms\":%.3f,\"single_pass_on_p95_ms\":%.3f,\"single_pass_off_p95_ms\":%.3f,\"single_pass_on_max_ms\":%.3f}}\n",
           (unsigned long)inputs.count, (unsigned long)extra.count, Percentile(extra, 0.5), p95, Percentile(extra, 1.0),
           scored, Percentile(onTimes, 0.95), Percentile(offTimes, 0.95), Percentile(rawOn, 0.95), Percentile(rawOff, 0.95), Percentile(rawOn, 1.0));
    double heapOn = MallocInUseMB();
    printf("{\"heap_growth\":{\"off_pass_end_mb\":%.1f,\"on_pass_end_mb\":%.1f}}\n", heapOffPass, heapOn);
    printf("{\"memory\":{\"heap_off_mb\":%.1f,\"heap_after_load_mb\":%.1f,\"heap_after_typing_on_mb\":%.1f,\"heap_increase_mb\":%.1f,"
           "\"footprint_off_mb\":%.1f,\"footprint_after_load_mb\":%.1f,\"footprint_after_typing_on_mb\":%.1f}}\n",
           heapOff, heapLoaded, heapOn, heapLoaded - heapOff, memoryOff, footprintLoaded, memoryOn);
    Check(p95 <= 3.0, [NSString stringWithFormat:@"Per-key extra time p95 %.3fms <= 3ms", p95]);
    Check(heapLoaded - heapOff <= 60, [NSString stringWithFormat:@"Memory increase %.1fMB <= 60MB", heapLoaded - heapOff]);
    printf("neural rerank test passed\n");
    return 0;
}}
