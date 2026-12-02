// #59 神经重排评测驱动：在隔离目录启动真引擎（quiet_pinyin + lua 过滤器链），按行读「上文\t拼音」，
// 输出「拼音\t首选\t决定\t耗时ms」。决定是 lua/quiet_neural.lua 写的 quiet_neural_last。
// 用法：neural_driver <engine/share> <临时 profile> <on|off> <libquiet_neural.dylib> [模型目录] [first|keys]
//   first：set_input 整串，取一次候选窗（上文缓存先等算好，评测用）。
//   keys ：逐键 process_key + 取候选窗，输出每键耗时（逗号分隔），上文缓存不等（和输入法里一样异步）。
#import <Foundation/Foundation.h>
#import "QTRimeEngine.h"
#include <time.h>

static double now_ms(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec * 1e3 + t.tv_nsec / 1e6; }
static void first_candidate(RimeApi *api, RimeSessionId s, char *out, size_t size) {
    out[0] = 0;
    RIME_STRUCT(RimeContext, ctx);
    if (api->get_context(s, &ctx)) {
        if (ctx.menu.num_candidates > 0 && ctx.menu.candidates[0].text) snprintf(out, size, "%s", ctx.menu.candidates[0].text);
        api->free_context(&ctx);
    }
}

int main(int argc, const char **argv) { @autoreleasepool {
    if (argc < 5) { fprintf(stderr, "usage: neural_driver share profile on|off module [model] [first|keys]\n"); return 2; }
    BOOL keys = argc > 6 && !strcmp(argv[6], "keys");
    QTRimeEngine *engine = QTRimeEngine.sharedEngine; NSError *error;
    if (![engine startWithSharedDirectory:@(argv[1]) userDirectory:@(argv[2]) error:&error]) {
        fprintf(stderr, "start failed: %s\n", error.description.UTF8String); return 3;
    }
    RimeApi *api = engine.api; RimeSessionId s = [engine createSession];
    api->set_property(s, "quiet_neural", argv[3]);
    api->set_property(s, "quiet_neural_module", argv[4]);
    if (argc > 5 && *argv[5]) api->set_property(s, "quiet_neural_model", argv[5]);
    api->set_property(s, "quiet_neural_debug", "1");
    api->set_property(s, "quiet_neural_wait", keys ? "" : "1");
    // 评测扫阈值：环境变量 QT_NEURAL_TAU / QT_NEURAL_TAU_NAME。
    if (getenv("QT_NEURAL_TAU")) api->set_property(s, "quiet_neural_tau", getenv("QT_NEURAL_TAU"));
    if (getenv("QT_NEURAL_TAU_NAME")) api->set_property(s, "quiet_neural_tau_name", getenv("QT_NEURAL_TAU_NAME"));
    if (getenv("QT_NEURAL_CAP")) api->set_property(s, "quiet_neural_cap", getenv("QT_NEURAL_CAP"));
    if (getenv("QT_NEURAL_NATIVE")) api->set_property(s, "quiet_neural_native", getenv("QT_NEURAL_NATIVE"));
    // #81：任意宿主属性「名=值;名=值」（quiet_decoder=off、quiet_decoder_tau=6 …），评测对照和扫参数用。
    if (getenv("QT_PROPS")) {
        for (NSString *pair in [@(getenv("QT_PROPS")) componentsSeparatedByString:@";"]) {
            NSRange eq = [pair rangeOfString:@"="];
            if (eq.location != NSNotFound)
                api->set_property(s, [pair substringToIndex:eq.location].UTF8String, [pair substringFromIndex:eq.location + 1].UTF8String);
        }
    }
    static char line[65536], text[4096], reason[256];
    while (fgets(line, sizeof line, stdin)) {
        line[strcspn(line, "\r\n")] = 0;
        char *tab = strchr(line, '\t');
        const char *context = tab ? line : "", *input = tab ? tab + 1 : line;
        if (tab) *tab = 0;
        if (!*input) continue;
        api->clear_composition(s);
        api->set_property(s, "quiet_neural_context", context);
        api->set_property(s, "quiet_neural_last", "");
        if (keys) {
            printf("%s\t", input);
            for (const char *p = input; *p; ++p) {
                double t0 = now_ms();
                api->process_key(s, *p, 0);
                first_candidate(api, s, text, sizeof text);
                printf("%s%.3f", p == input ? "" : ",", now_ms() - t0);
            }
            api->get_property(s, "quiet_neural_last", reason, sizeof reason);
            printf("\t%s\t%s\n", text, reason);
        } else {
            double t0 = now_ms();
            api->set_input(s, input);
            first_candidate(api, s, text, sizeof text);
            double ms = now_ms() - t0;
            api->get_property(s, "quiet_neural_last", reason, sizeof reason);
            printf("%s\t%s\t%s\t%.3f\n", input, text, reason, ms);
        }
        fflush(stdout);
    }
    api->clear_composition(s);
    return 0;
}}
