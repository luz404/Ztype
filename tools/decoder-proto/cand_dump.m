// #81 评估：真引擎（quiet_pinyin + 全部 lua 过滤器，神经重排可开关）整串输入后，列出全部候选（最多 N 个）。
// 读「上文\t拼音」，输出「拼音\t耗时ms\t候选1\x1f候选2\x1f…」。只给评测用，不进产品。
// 用法：cand_dump <engine/share> <临时 profile> <on|off> <libquiet_neural.dylib> [最多候选数=300]
#import <Foundation/Foundation.h>
#import "QTRimeEngine.h"
#include <time.h>
static double now_ms(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec * 1e3 + t.tv_nsec / 1e6; }
int main(int argc, const char **argv) { @autoreleasepool {
    if (argc < 5) { fprintf(stderr, "usage: cand_dump share profile on|off module [max]\n"); return 2; }
    int maxc = argc > 5 ? atoi(argv[5]) : 300;
    QTRimeEngine *engine = QTRimeEngine.sharedEngine; NSError *error;
    if (![engine startWithSharedDirectory:@(argv[1]) userDirectory:@(argv[2]) error:&error]) {
        fprintf(stderr, "start failed: %s\n", error.description.UTF8String); return 3;
    }
    RimeApi *api = engine.api; RimeSessionId s = [engine createSession];
    api->set_property(s, "quiet_neural", argv[3]);
    api->set_property(s, "quiet_neural_module", argv[4]);
    api->set_property(s, "quiet_neural_wait", "1");
    static char line[65536];
    while (fgets(line, sizeof line, stdin)) {
        line[strcspn(line, "\r\n")] = 0;
        char *tab = strchr(line, '\t');
        const char *context = tab ? line : "", *input = tab ? tab + 1 : line;
        if (tab) *tab = 0;
        if (!*input) continue;
        api->clear_composition(s);
        api->set_property(s, "quiet_neural_context", context);
        double t0 = now_ms();
        api->set_input(s, input);
        RimeCandidateListIterator it = {0};
        printf("%s\t", input);
        int n = 0;
        if (api->candidate_list_begin(s, &it)) {
            while (n < maxc && api->candidate_list_next(&it)) {
                printf("%s%s", n ? "\x1f" : "", it.candidate.text ? it.candidate.text : "");
                ++n;
            }
            api->candidate_list_end(&it);
        }
        printf("\t%.3f\n", now_ms() - t0);
        fflush(stdout);
    }
    api->clear_composition(s);
    return 0;
}}
