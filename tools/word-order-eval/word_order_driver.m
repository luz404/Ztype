// #76 个人词序评测驱动：在隔离目录启动真引擎（quiet_pinyin 全链路，可开神经重排），按行读命令：
//   L\t上文\t拼音\t金标准   学习：打拼音，像用户一样逐段选出金标准上屏（整句在候选里就直接选，不在就选最长的前缀词），
//                           上屏走引擎原生学习（用户词库、#65 / #76 词序）。输出 L\t上屏的字\t选了几次
//   T\t上文\t拼音           测试：整串 set_input 取首选（神经上文缓存等算好）。输出 T\t首选\t决定\t耗时ms
//   K\t上文\t拼音           逐键：process_key + 取候选窗，输出 K\t首选\t每键耗时（逗号分隔）
//   B                       断开（换输入框 / 段落）
// 用法：word_order_driver <share> <profile> <word_order on|off> <neural on|off> <libquiet_neural.dylib|""> [模型目录]
#import <Foundation/Foundation.h>
#import "QTRimeEngine.h"
#include <time.h>

static double now_ms(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec * 1e3 + t.tv_nsec / 1e6; }
static RimeApi *api;
static RimeSessionId s;

static void first_candidate(char *out, size_t size) {
    out[0] = 0;
    RIME_STRUCT(RimeContext, ctx);
    if (api->get_context(s, &ctx)) {
        if (ctx.menu.num_candidates > 0 && ctx.menu.candidates[0].text) snprintf(out, size, "%s", ctx.menu.candidates[0].text);
        api->free_context(&ctx);
    }
}

// 在当前候选里找：等于 rest 的第一个；否则是 rest 前缀的最长一个（同长取靠前的）。返回下标，没有返回 -1。
static long pick_index(NSString *rest, NSString **picked) {
    RimeCandidateListIterator it = {0};
    long exact = -1, best = -1; NSUInteger bestLength = 0; NSString *bestText = nil;
    if (!api->candidate_list_begin(s, &it)) return -1;
    while (api->candidate_list_next(&it) && it.index < 300) {
        NSString *text = it.candidate.text ? @(it.candidate.text) : @"";
        if (!text.length) continue;
        if ([text isEqualToString:rest]) { exact = it.index; bestText = text; break; }
        if ([rest hasPrefix:text] && text.length > bestLength) { best = it.index; bestLength = text.length; bestText = text; }
    }
    api->candidate_list_end(&it);
    *picked = bestText;
    return exact >= 0 ? exact : best;
}

static NSString *take_commit(void) {
    RIME_STRUCT(RimeCommit, commit);
    NSString *text = nil;
    if (api->get_commit(s, &commit)) { text = commit.text ? @(commit.text) : nil; api->free_commit(&commit); }
    return text;
}

int main(int argc, const char **argv) { @autoreleasepool {
    if (argc < 6) { fprintf(stderr, "usage: word_order_driver share profile on|off neural-on|off module [model]\n"); return 2; }
    QTRimeEngine *engine = QTRimeEngine.sharedEngine; NSError *error;
    if (![engine startWithSharedDirectory:@(argv[1]) userDirectory:@(argv[2]) error:&error]) {
        fprintf(stderr, "start failed: %s\n", error.description.UTF8String); return 3;
    }
    api = engine.api; s = [engine createSession];
    api->set_property(s, "quiet_association", "learn");
    api->set_property(s, "quiet_pause_learning", "0");
    api->set_property(s, "quiet_word_order", argv[3]);
    api->set_property(s, "quiet_word_order_debug", getenv("QT_WORD_ORDER_DEBUG") ?: "1");
    if (getenv("QT_WORD_ORDER_MIN")) api->set_property(s, "quiet_word_order_min", getenv("QT_WORD_ORDER_MIN"));
    if (getenv("QT_WORD_ORDER_MARGIN")) api->set_property(s, "quiet_word_order_margin", getenv("QT_WORD_ORDER_MARGIN"));
    api->set_property(s, "quiet_neural", argv[4]);
    if (*argv[5]) api->set_property(s, "quiet_neural_module", argv[5]);
    if (argc > 6 && *argv[6]) api->set_property(s, "quiet_neural_model", argv[6]);
    static char line[65536], text[4096], reason[256];
    while (fgets(line, sizeof line, stdin)) {
        line[strcspn(line, "\r\n")] = 0;
        NSArray<NSString *> *f = [@(line) componentsSeparatedByString:@"\t"];
        NSString *cmd = f.firstObject;
        api->clear_composition(s);
        if ([cmd isEqualToString:@"B"]) {
            api->set_property(s, "quiet_association_event", "break");
            api->set_property(s, "quiet_neural_context", "");
            printf("B\n"); fflush(stdout); continue;
        }
        if (f.count < 3) { printf("?\n"); fflush(stdout); continue; }
        api->set_property(s, "quiet_neural_context", f[1].UTF8String);
        api->set_property(s, "quiet_word_order_last", "");
        const char *input = f[2].UTF8String;
        if ([cmd isEqualToString:@"L"] && f.count >= 4) {
            api->set_property(s, "quiet_neural_wait", "");
            api->set_input(s, input);
            NSString *rest = f[3]; NSMutableString *done = [NSMutableString string]; int picks = 0;
            while (rest.length && picks < 20) {
                NSString *picked = nil;
                long index = pick_index(rest, &picked);
                if (index < 0) break;
                api->select_candidate(s, (size_t)index); ++picks;
                NSString *committed = take_commit();
                if (committed) { [done appendString:committed]; break; }
                rest = [rest substringFromIndex:picked.length];
            }
            if (!done.length) { NSString *late = take_commit(); if (late) [done appendString:late]; }
            api->clear_composition(s);
            printf("L\t%s\t%d\n", done.UTF8String, picks);
        } else if ([cmd isEqualToString:@"T"]) {
            api->set_property(s, "quiet_neural_wait", "1");
            double t0 = now_ms();
            api->set_input(s, input);
            first_candidate(text, sizeof text);
            double ms = now_ms() - t0;
            api->get_property(s, "quiet_word_order_last", reason, sizeof reason);
            printf("T\t%s\t%s\t%.3f\n", text, reason, ms);
        } else if ([cmd isEqualToString:@"K"]) {
            api->set_property(s, "quiet_neural_wait", "");
            printf("K\t");
            NSMutableString *times = [NSMutableString string];
            for (const char *p = input; *p; ++p) {
                double t0 = now_ms();
                api->process_key(s, *p, 0);
                first_candidate(text, sizeof text);
                [times appendFormat:@"%s%.3f", p == input ? "" : ",", now_ms() - t0];
            }
            printf("%s\t%s\n", text, times.UTF8String);
        } else printf("?\n");
        api->clear_composition(s);
        fflush(stdout);
    }
    return 0;
}}
