// #62 #63 纠错评测驱动：在隔离目录启动真引擎，按行读拼音，输出首屏候选和每个候选是不是纠错。
// 用法：corr_driver <engine/share> <临时 profile 目录>
// 每行输出：输入\t耗时ms\t候选1\x1f候选2…（首屏，最多 9 个）
// 候选 = 一个标记字符 + 文字：k = 键盘纠错（#44 标记 flags 是 a / ac），p = 读音纠偏（flags 是 -），
// - = 不是纠错。标记由 quiet_correction_hint 写在 comment 里（宿主专用，不显示）。
// 首选是键盘纠错时，行尾再加一列「打的分段>正确音节」（看是哪类错拼起的作用）。
#import <Foundation/Foundation.h>
#import "QTRimeEngine.h"
#include <time.h>

static double now_ms(void) {
    struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec * 1e3 + t.tv_nsec / 1e6;
}

static char flag_of(const char *comment) {
    if (!comment || strncmp(comment, "\x1eQTP1\t", 6) != 0) return '-';
    const char *end = strchr(comment, '\x1f');
    if (!end) return '-';
    const char *tab = end;
    while (tab > comment && *(tab - 1) != '\t') --tab;
    return (end - tab == 1 && *tab == '-') ? 'p' : 'k';
}

int main(int argc, const char **argv) { @autoreleasepool {
    if (argc < 3) { fprintf(stderr, "usage: corr_driver share profile\n"); return 2; }
    QTRimeEngine *engine = QTRimeEngine.sharedEngine; NSError *error;
    if (![engine startWithSharedDirectory:@(argv[1]) userDirectory:@(argv[2]) error:&error]) {
        fprintf(stderr, "start failed: %s\n", error.description.UTF8String); return 3;
    }
    RimeApi *api = engine.api; RimeSessionId s = [engine createSession];
    char line[4096];
    while (fgets(line, sizeof line, stdin)) {
        line[strcspn(line, "\r\n")] = 0;
        if (!*line) continue;
        api->clear_composition(s);
        double t0 = now_ms();
        api->set_input(s, line);
        RIME_STRUCT(RimeContext, ctx);
        BOOL got = api->get_context(s, &ctx);
        double ms = now_ms() - t0;
        printf("%s\t%.3f\t", line, ms);
        char detail[1024] = "";
        if (got) {
            const char *c0 = ctx.menu.num_candidates ? ctx.menu.candidates[0].comment : NULL;
            if (c0 && flag_of(c0) == 'k') {
                // \x1eQTP1\tstart\tend\ttyped\tdecoded\tflags\x1f
                char buf[1024]; snprintf(buf, sizeof buf, "%s", c0 + 6);
                char *f[6] = {0}; int n = 0;
                for (char *p = strtok(buf, "\t\x1f"); p && n < 6; p = strtok(NULL, "\t\x1f")) f[n++] = p;
                if (n >= 4) snprintf(detail, sizeof detail, "%s>%s", f[2], f[3]);
            }
            for (int i = 0; i < ctx.menu.num_candidates; ++i) {
                RimeCandidate *c = &ctx.menu.candidates[i];
                printf("%s%c%s", i ? "\x1f" : "", flag_of(c->comment), c->text ? c->text : "");
            }
            api->free_context(&ctx);
        }
        printf("\t%s\n", detail);
        fflush(stdout);
    }
    api->clear_composition(s);
    return 0;
}}
