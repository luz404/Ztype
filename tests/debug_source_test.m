// #71 候选来源标记（lua/quiet_debug.lua）：真引擎回归 + 调试关时每键额外耗时。
// 用法：debug-source-test <share 副本（带 quiet_pinyin_nodebug 方案）> <临时 profile> [耗时用的输入文件]
// share 副本由 tests/run_debug_trace.sh 准备：quiet_pinyin_nodebug = quiet_pinyin 去掉 lua_filter@*quiet_debug 这一行。
// 耗时：两个会话（正式方案 / 去掉过滤器的方案）同一串拼音交替打、每键取 3 次最好，
// 额外耗时 = 正式 - 去掉；调试关时要求 ≈ 0（p95 不超过 A/A 噪声底 + 0.1ms、p50 ≤ 0.05ms），调试开时 p95 ≤ 3ms。
#import <Foundation/Foundation.h>
#import "../src/QTRimeEngine.h"
#include <time.h>

static void Check(BOOL condition, NSString *message) {
    if (!condition) { fprintf(stderr, "FAIL: %s\n", message.UTF8String); exit(1); }
}
static RimeApi *api;
static double NowMs(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec * 1e3 + t.tv_nsec / 1e6; }

static void Type(RimeSessionId session, const char *input) {
    api->clear_composition(session);
    for (const char *p = input; *p; ++p) api->process_key(session, *p, 0);
}

// 前 limit 个候选：@[文字, 来源代码（没标记 = @""）, 去掉标记后的 comment]
static NSArray<NSArray<NSString *> *> *Menu(RimeSessionId session, const char *input, int limit) {
    Type(session, input);
    NSMutableArray *list = [NSMutableArray array];
    RimeCandidateListIterator iterator = {0};
    if (api->candidate_list_begin(session, &iterator)) {
        while (api->candidate_list_next(&iterator) && iterator.index < limit) {
            NSString *comment = iterator.candidate.comment ? @(iterator.candidate.comment) : @"";
            NSString *source = @"";
            NSRange mark = [comment rangeOfString:@"\x1eQTD1\t"];
            if (mark.location != NSNotFound) {
                NSString *rest = [comment substringFromIndex:NSMaxRange(mark)];
                source = [rest componentsSeparatedByString:@"\t"].firstObject;
                Check([comment hasSuffix:@"\x1f"], @"source marker is the last thing in the comment");
            }
            [list addObject:@[@(iterator.candidate.text ?: ""), source, comment]];
        }
        api->candidate_list_end(&iterator);
    }
    api->clear_composition(session);
    return list;
}

static NSString *SourceOf(RimeSessionId session, const char *input, NSString *text, int limit) {
    for (NSArray *item in Menu(session, input, limit)) if ([item[0] isEqualToString:text]) return item[1];
    return nil;
}

static double Percentile(NSMutableArray<NSNumber *> *values, double p) {
    if (!values.count) return 0;
    [values sortUsingSelector:@selector(compare:)];
    return values[(NSUInteger)(p * (values.count - 1) + 0.5)].doubleValue;
}

static void TimeKeys(RimeSessionId session, const char *input, double *out) {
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

static NSArray<NSString *> *LatencyInputs(NSString *share, NSString *extra) {
    NSMutableArray<NSString *> *inputs = [NSMutableArray arrayWithArray:@[
        @"hendagongren", @"xiangjinglininh", @"nihaom", @"wiexin", @"zhegejingdia", @"hello", @"lizhenglin", @"zhengji"]];
    NSString *engineDir = [share stringByDeletingLastPathComponent];
    for (NSString *name in @[@"sentence_cases.json", @"sentence_holdout_cases.json"]) {
        NSData *data = [NSData dataWithContentsOfFile:[engineDir stringByAppendingPathComponent:name]];
        NSDictionary *json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
        for (NSDictionary *item in json[@"cases"]) if ([item[@"input"] isKindOfClass:NSString.class]) [inputs addObject:item[@"input"]];
    }
    if (extra) {
        NSString *raw = [NSString stringWithContentsOfFile:extra encoding:NSUTF8StringEncoding error:NULL];
        Check(raw != nil, @"latency input file readable");
        [inputs removeAllObjects];
        for (NSString *line in [raw componentsSeparatedByString:@"\n"]) {
            if (!line.length) continue;
            if ([line hasPrefix:@"{"]) {
                NSDictionary *row = [NSJSONSerialization JSONObjectWithData:[line dataUsingEncoding:NSUTF8StringEncoding] options:0 error:NULL];
                if ([row[@"input"] isKindOfClass:NSString.class]) [inputs addObject:row[@"input"]];
            } else [inputs addObject:line];
        }
    }
    return inputs;
}

// 正式方案（mode 0）对去掉过滤器的方案（mode 1）的每键额外耗时。
static NSDictionary *Latency(RimeSessionId with, RimeSessionId without, NSArray<NSString *> *inputs) {
    NSMutableArray<NSNumber *> *extra = [NSMutableArray array], *onTimes = [NSMutableArray array], *offTimes = [NSMutableArray array];
    const int reps = 5;
    for (NSString *item in inputs) {
        const char *input = item.UTF8String;
        size_t n = strlen(input);
        if (!n || n > 256) continue;
        double best[2][256];
        for (int m = 0; m < 2; ++m) for (size_t k = 0; k < n; ++k) best[m][k] = 1e9;
        for (int r = 0; r < reps; ++r) {
            for (int step = 0; step < 2; ++step) {
                int mode = (r + step) % 2;
                double times[256];
                TimeKeys(mode == 0 ? with : without, input, times);
                for (size_t k = 0; k < n; ++k) if (times[k] < best[mode][k]) best[mode][k] = times[k];
            }
        }
        for (size_t k = 0; k < n; ++k) {
            [extra addObject:@(best[0][k] - best[1][k])];
            [onTimes addObject:@(best[0][k])];
            [offTimes addObject:@(best[1][k])];
        }
    }
    NSUInteger keys = extra.count;
    return @{@"keys": @(keys), @"p50": @(Percentile(extra, 0.5)), @"p95": @(Percentile(extra, 0.95)),
             @"max": @(Percentile(extra, 1.0)), @"with_p95": @(Percentile(onTimes, 0.95)), @"without_p95": @(Percentile(offTimes, 0.95))};
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        Check(argc == 3 || argc == 4, @"usage: debug-source-test share-copy profile [latency-inputs]");
        NSError *error;
        QTRimeEngine *engine = QTRimeEngine.sharedEngine;
        Check([engine startWithSharedDirectory:@(argv[1]) userDirectory:@(argv[2]) error:&error],
              [NSString stringWithFormat:@"engine start: %@", error]);
        api = engine.api;
        RimeSessionId with = [engine createSession], without = [engine createSession], control = [engine createSession];
        Check(with && without && control, @"three sessions");
        Check([engine selectScheme:@"quiet_pinyin_nodebug" session:without], @"test schema without quiet_debug deployed");
        Check([engine selectScheme:@"quiet_pinyin_nodebug" session:control], @"control session");
        api->set_property(control, "quiet_neural", "off");
        Check([[engine schemeForSession:with] isEqualToString:@"quiet_pinyin"], @"production schema");
        api->set_property(with, "quiet_neural", "off");
        api->set_property(without, "quiet_neural", "off");

        // ---- 调试关（默认）：没有任何标记，候选和去掉过滤器的方案一模一样 ----
        for (NSString *input in @[@"nihaom", @"wiexin", @"hendagongren", @"hello", @"zhengji"]) {
            NSArray *a = Menu(with, input.UTF8String, 18), *b = Menu(without, input.UTF8String, 18);
            Check(a.count == b.count && a.count > 0, [NSString stringWithFormat:@"%@ same menu size", input]);
            for (NSUInteger i = 0; i < a.count; ++i) {
                Check([a[i][0] isEqualToString:b[i][0]] && [a[i][2] isEqualToString:b[i][2]],
                      [NSString stringWithFormat:@"%@ #%lu identical when debug is off", input, (unsigned long)i + 1]);
                Check([a[i][1] length] == 0, [NSString stringWithFormat:@"%@ no marker when debug is off", input]);
            }
        }

        // ---- 调试开：每个候选都有来源，来源认得对 ----
        api->set_property(with, "quiet_debug", "on");
        NSArray *nihaom = Menu(with, "nihaom", 9);
        Check(nihaom.count > 0, @"nihaom menu");
        for (NSArray *item in nihaom) Check([item[1] length] > 0, [NSString stringWithFormat:@"nihaom %@ has a source", item[0]]);
        NSArray *plain = Menu(without, "nihaom", 9);
        for (NSUInteger i = 0; i < MIN(plain.count, nihaom.count); ++i)
            Check([plain[i][0] isEqualToString:nihaom[i][0]], @"debug on does not reorder candidates");
        struct { const char *input; NSString *text; NSString *source; } cases[] = {
            {"nihaom", @"你好吗", @"abbrev_tail"},
            {"wiexin", @"微信", @"typo"},
            {"hello", @"hello", @"english"},
            {"lizhenglin", @"李政霖", @"name"},
            {"zhengji", @"征集", @"phrase"},
            {"zhengji", @"真迹", @"phonetic"},
            {"hendagongren", @"很打工人", @"sentence"},
        };
        for (size_t i = 0; i < sizeof cases / sizeof cases[0]; ++i) {
            NSString *source = SourceOf(with, cases[i].input, cases[i].text, 18);
            Check([source isEqualToString:cases[i].source], [NSString stringWithFormat:@"%s %@ source %@, got %@",
                cases[i].input, cases[i].text, cases[i].source, source]);
        }
        // 简拼拼凑句（中间有只打了声母的段）：xiangjinglininh 的「喜爱那个经理您好」（0.16 #75 起让到首屏以后）。
        Check([SourceOf(with, "xiangjinglininh", @"喜爱那个经理您好", 18) isEqualToString:@"abbrev"],
              @"xiangjinglininh 喜爱那个经理您好 is an abbreviation-built sentence (abbrev)");
        // 选中照常上屏（标记只在 comment 里）。
        Type(with, "nihaom");
        Check(api->select_candidate(with, 0), @"select with debug on");
        RIME_STRUCT(RimeCommit, commit);
        Check(api->get_commit(with, &commit) && commit.text && strcmp(commit.text, "你好吗") == 0, @"commit text unchanged");
        api->free_commit(&commit);
        api->set_property(with, "quiet_debug", "");

        // ---- 每键额外耗时 ----
        NSArray *inputs = LatencyInputs(@(argv[1]), argc == 4 ? @(argv[3]) : nil);
        // 噪声底：两个都没有这个过滤器的会话互相比（A/A）。
        NSDictionary *noise = Latency(control, without, inputs);
        NSDictionary *off = Latency(with, without, inputs);
        api->set_property(with, "quiet_debug", "on");
        NSDictionary *on = Latency(with, without, inputs);
        api->set_property(with, "quiet_debug", "");
        printf("{\"latency\":{\"inputs\":%lu,\"keys\":%lu,\"debug_off_extra_p50_ms\":%.3f,\"debug_off_extra_p95_ms\":%.3f,"
               "\"debug_off_extra_max_ms\":%.3f,\"debug_on_extra_p50_ms\":%.3f,\"debug_on_extra_p95_ms\":%.3f,"
               "\"noise_extra_p50_ms\":%.3f,\"noise_extra_p95_ms\":%.3f,\"with_p95_ms\":%.3f,\"without_p95_ms\":%.3f}}\n",
               (unsigned long)inputs.count, [off[@"keys"] unsignedLongValue], [off[@"p50"] doubleValue], [off[@"p95"] doubleValue],
               [off[@"max"] doubleValue], [on[@"p50"] doubleValue], [on[@"p95"] doubleValue],
               [noise[@"p50"] doubleValue], [noise[@"p95"] doubleValue], [off[@"with_p95"] doubleValue], [off[@"without_p95"] doubleValue]);
        // 调试关 ≈ 0：额外耗时 p95 不超过 A/A 噪声底 + 0.1ms（至少放 0.3ms），p50 ≤ 0.05ms。
        double limit = MAX(0.3, [noise[@"p95"] doubleValue] + 0.1);
        Check([off[@"p95"] doubleValue] <= limit, [NSString stringWithFormat:@"debug off: per-key extra p95 %.3fms <= %.3fms (noise floor + 0.1)", [off[@"p95"] doubleValue], limit]);
        Check([off[@"p50"] doubleValue] <= 0.05, [NSString stringWithFormat:@"debug off: per-key extra p50 %.3fms <= 0.05ms", [off[@"p50"] doubleValue]]);
        Check([on[@"p95"] doubleValue] <= 3.0, [NSString stringWithFormat:@"debug on: per-key extra p95 %.3fms <= 3ms", [on[@"p95"] doubleValue]]);
        [engine stop];
        printf("PASS: #71 source markers (off = no marker, identical menu; on = every candidate tagged, no reordering, commit unchanged); per-key extra time\n");
    }
    return 0;
}
