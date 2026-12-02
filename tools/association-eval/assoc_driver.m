// #65 联想评测驱动：真 librime + 真 lua（quiet_association），隔离的用户目录。
// 用法：
//   assoc_driver <share> <profile> hit       < 句子（每行一句，词之间 \t）   命中率 / 误弹
//   assoc_driver <share> <profile> latency   < 每行一段拼音                   每次上屏额外耗时（开 / 关对照）
//   assoc_driver <share> <profile> stress N  < 词流（每行一句，词之间 \t）     N 次上屏后的文件大小
//   assoc_driver <share> <profile> load                                       冷加载耗时、内存
// 输出一行 JSON。
#import <Foundation/Foundation.h>
#import <mach/mach.h>
#import "../../src/QTRimeEngine.h"
#include <time.h>

static RimeApi *api;
static RimeSessionId session;

static double NowMs(void) {
    struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec * 1e3 + t.tv_nsec / 1e6;
}
static double ResidentMB(void) {
    mach_task_basic_info_data_t info; mach_msg_type_number_t count = MACH_TASK_BASIC_INFO_COUNT;
    if (task_info(mach_task_self(), MACH_TASK_BASIC_INFO, (task_info_t)&info, &count) != KERN_SUCCESS) return -1;
    return info.resident_size / 1048576.0;
}
static double Percentile(NSMutableArray<NSNumber *> *values, double p) {
    if (!values.count) return 0;
    [values sortUsingSelector:@selector(compare:)];
    NSUInteger index = MIN(values.count - 1, (NSUInteger)ceil(p * values.count) - 1);
    return values[index].doubleValue;
}
static NSArray<NSString *> *Candidates(void) {
    char buffer[2048] = {0};
    if (!api->get_property(session, "quiet_association_candidates", buffer, sizeof(buffer)) || !buffer[0]) return @[];
    return [@(buffer) componentsSeparatedByString:@"\t"];
}
static void Event(NSString *value) { api->set_property(session, "quiet_association_event", value.UTF8String); }
static void Pick(NSString *word) { Event([@"pick\t" stringByAppendingString:word]); }
static BOOL IsHan(NSString *text) {
    if (!text.length) return NO;
    for (NSUInteger i = 0; i < text.length; ++i) {
        unichar c = [text characterAtIndex:i];
        if (!((c >= 0x4E00 && c <= 0x9FFF) || c == 0x3007)) return NO;
    }
    return YES;
}
static NSArray<NSArray<NSString *> *> *ReadSentences(void) {
    NSData *data = [[NSFileHandle fileHandleWithStandardInput] readDataToEndOfFile];
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    NSMutableArray *out = [NSMutableArray array];
    for (NSString *line in [text componentsSeparatedByString:@"\n"]) if (line.length) [out addObject:[line componentsSeparatedByString:@"\t"]];
    return out;
}

// 一遍：每句开头断开；第 i 个词上屏前看联想里有没有它。
static NSDictionary *HitPass(NSArray<NSArray<NSString *> *> *sentences, NSInteger topK) {
    NSUInteger samples = 0, shown = 0, top1 = 0, firstScreen = 0, filterCases = 0, filterShown = 0;
    for (NSArray<NSString *> *words in sentences) {
        Event(@"break");
        for (NSUInteger i = 0; i < words.count; ++i) {
            if (i) {
                NSArray<NSString *> *list = Candidates();
                if (IsHan(words[i - 1]) && IsHan(words[i])) {
                    ++samples;
                    if (list.count) {
                        ++shown;
                        if ([list[0] isEqualToString:words[i]]) ++top1;
                        NSUInteger at = [list indexOfObject:words[i]];
                        if (at != NSNotFound && (NSInteger)at < topK) ++firstScreen;
                    }
                } else if (!IsHan(words[i - 1])) {
                    ++filterCases;
                    if (list.count) ++filterShown;
                }
            }
            Pick(words[i]);
        }
    }
    return @{@"samples": @(samples), @"shown": @(shown), @"top1": @(top1), @"first_screen": @(firstScreen),
             @"first_screen_rate": @(samples ? (double)firstScreen / samples : 0),
             @"shown_rate": @(samples ? (double)shown / samples : 0),
             @"precision": @(shown ? (double)firstScreen / shown : 0),
             @"false_popup_rate": @(shown ? 1 - (double)firstScreen / shown : 0),
             @"filter_cases": @(filterCases), @"filter_shown": @(filterShown)};
}

static NSString *LastCommit;
static double CommitOnce(NSString *pinyin) {
    api->clear_composition(session);
    for (NSUInteger i = 0; i < pinyin.length; ++i) api->process_key(session, [pinyin characterAtIndex:i], 0);
    double begin = NowMs();
    api->select_candidate(session, 0);
    RIME_STRUCT(RimeCommit, commit);
    if (api->get_commit(session, &commit)) { LastCommit = commit.text ? @(commit.text) : nil; api->free_commit(&commit); }
    (void)Candidates();
    double elapsed = NowMs() - begin;
    api->clear_composition(session);
    return elapsed;
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        if (argc < 4) { fprintf(stderr, "usage: assoc_driver share profile mode [n]\n"); return 2; }
        NSString *mode = @(argv[3]);
        double rssBefore = ResidentMB();
        double startBegin = NowMs();
        NSError *error;
        QTRimeEngine *engine = QTRimeEngine.sharedEngine;
        if (![engine startWithSharedDirectory:@(argv[1]) userDirectory:@(argv[2]) error:&error]) { fprintf(stderr, "%s\n", error.description.UTF8String); return 1; }
        double startMs = NowMs() - startBegin;
        api = engine.api;
        session = [engine createSession];
        if (!session) { fprintf(stderr, "no session\n"); return 1; }
        api->set_property(session, "quiet_association", "on");
        NSDictionary *result = nil;
        if ([mode isEqualToString:@"hit"]) {
            NSArray *sentences = ReadSentences();
            NSDictionary *first = HitPass(sentences, 5);
            NSDictionary *second = HitPass(sentences, 5);
            result = @{@"pass1_prequential": first, @"pass2_retype": second};
        } else if ([mode isEqualToString:@"latency"]) {
            NSData *data = [[NSFileHandle fileHandleWithStandardInput] readDataToEndOfFile];
            NSArray *lines = [[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] componentsSeparatedByString:@"\n"];
            NSMutableArray *extra = [NSMutableArray array], *on = [NSMutableArray array], *picks = [NSMutableArray array];
            NSMutableArray<NSString *> *texts = [NSMutableArray array];
            NSUInteger withList = 0;
            // 先学两遍（每段上屏后跟着上一段），让数据、上文和联想都真实存在。
            for (int pass = 0; pass < 2; ++pass) {
                Event(@"break");
                for (NSString *line in lines) if (line.length) CommitOnce(line);
            }
            NSString *previous = nil;
            for (NSString *line in lines) {
                if (!line.length) continue;
                // 关：属性 off，引擎不学不出。开：先用上一段当上文（不计时），再计时上屏这一段——
                // 计到的是真实的「学一对 + 追加一行 + 算联想」。
                double best[2] = {1e9, 1e9};
                for (int round = 0; round < 3; ++round) {
                    api->set_property(session, "quiet_association", "off");
                    double t = CommitOnce(line);
                    if (t < best[0]) best[0] = t;
                    api->set_property(session, "quiet_association", "on");
                    Event(@"break");
                    if (previous) Pick(previous);
                    t = CommitOnce(line);
                    if (t < best[1]) best[1] = t;
                    if (round == 0 && Candidates().count) ++withList;
                }
                [extra addObject:@(MAX(0, best[1] - best[0]))];
                [on addObject:@(best[1])];
                NSArray *list = Candidates();
                if (list.count) { double b = NowMs(); Pick(list[0]); (void)Candidates(); [picks addObject:@(NowMs() - b)]; }
                previous = LastCommit;
                (void)texts;
            }
            NSUInteger n = extra.count;
            double maxExtra = 0; for (NSNumber *v in extra) maxExtra = MAX(maxExtra, v.doubleValue);
            result = @{@"commits": @(n), @"extra_p50_ms": @(Percentile(extra, 0.5)), @"extra_p95_ms": @(Percentile(extra, 0.95)),
                       @"extra_max_ms": @(maxExtra), @"commit_on_p95_ms": @(Percentile(on, 0.95)),
                       @"pick_count": @(picks.count), @"pick_p95_ms": @(Percentile(picks, 0.95)), @"commits_with_association": @(withList)};
        } else if ([mode isEqualToString:@"stress"]) {
            NSUInteger target = argc > 4 ? strtoul(argv[4], NULL, 10) : 100000;
            NSArray *sentences = ReadSentences();
            NSMutableArray *times = [NSMutableArray array];
            NSUInteger done = 0; double maxMs = 0;
            uint32_t seed = 65;
            while (done < target) {
                // 句子随机抽（固定种子），模拟长期打字里常用说法反复出现、新说法不断进来。
                seed = seed * 1103515245 + 12345;
                NSArray<NSString *> *words = sentences[(seed >> 8) % sentences.count];
                Event(@"break");
                for (NSString *word in words) {
                    double b = NowMs(); Pick(word); double t = NowMs() - b;
                    [times addObject:@(t)]; maxMs = MAX(maxMs, t);
                    if (++done >= target) break;
                }
            }
            NSString *path = [@(argv[2]) stringByAppendingPathComponent:@"quiet_association.txt"];
            unsigned long long bytes = [[NSFileManager.defaultManager attributesOfItemAtPath:path error:NULL][NSFileSize] unsignedLongLongValue];
            result = @{@"commits": @(done), @"file_bytes": @(bytes), @"pick_p50_ms": @(Percentile(times, 0.5)),
                       @"pick_p95_ms": @(Percentile(times, 0.95)), @"pick_p99_ms": @(Percentile(times, 0.99)), @"pick_max_ms": @(maxMs)};
        } else if ([mode isEqualToString:@"load"]) {
            double rssReady = ResidentMB();
            // 第一次上屏触发读数据文件。
            Event(@"break");
            double b = NowMs(); Pick(@"测试"); double firstMs = NowMs() - b;
            double b2 = NowMs(); Pick(@"一下"); double secondMs = NowMs() - b2;
            result = @{@"engine_start_ms": @(startMs), @"first_commit_with_load_ms": @(firstMs), @"next_commit_ms": @(secondMs),
                       @"rss_before_engine_mb": @(rssBefore), @"rss_engine_ready_mb": @(rssReady), @"rss_after_load_mb": @(ResidentMB()),
                       @"load_rss_delta_mb": @(ResidentMB() - rssReady)};
        }
        NSData *json = [NSJSONSerialization dataWithJSONObject:result ?: @{} options:NSJSONWritingSortedKeys error:NULL];
        printf("%s\n", [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding].UTF8String);
        fflush(stdout);
        _exit(0);
    }
}
