// #60 分词评测驱动：在隔离目录启动真引擎，按行读拼音，输出首选（制表符分隔）。
// 用法：seg_driver <engine/share> <临时 profile 目录> [first|keys] [属性=值;属性=值]
//   first：每行 set_input 整串，输出「输入\t首选\t耗时ms\t首屏候选（\x1f 分隔）」。
//   第 4 个参数给会话设宿主属性，例：quiet_ranking_off=64,67（#64–#68 逐项对照）。
//   keys ：每行逐键 process_key 打进去，输出每一键的耗时（毫秒，逗号分隔），用于按键耗时测试。
#import <Foundation/Foundation.h>
#import "QTRimeEngine.h"
#include <time.h>

static double now_ms(void) {
    struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec * 1e3 + t.tv_nsec / 1e6;
}

static void first_candidate(RimeApi *api, RimeSessionId s, char *out, size_t size, char *page, size_t page_size) {
    out[0] = 0;
    if (page) page[0] = 0;
    RIME_STRUCT(RimeContext, ctx);
    if (api->get_context(s, &ctx)) {
        if (ctx.menu.num_candidates > 0 && ctx.menu.candidates[0].text)
            snprintf(out, size, "%s", ctx.menu.candidates[0].text);
        for (int i = 0; page && i < ctx.menu.num_candidates; ++i) {
            size_t used = strlen(page);
            snprintf(page + used, page_size - used, "%s%s", i ? "\x1f" : "", ctx.menu.candidates[i].text ?: "");
        }
        api->free_context(&ctx);
    }
}

int main(int argc, const char **argv) { @autoreleasepool {
    if (argc < 3) { fprintf(stderr, "usage: seg_driver share profile [first|keys]\n"); return 2; }
    BOOL keys = argc > 3 && !strcmp(argv[3], "keys");
    QTRimeEngine *engine = QTRimeEngine.sharedEngine; NSError *error;
    if (![engine startWithSharedDirectory:@(argv[1]) userDirectory:@(argv[2]) error:&error]) {
        fprintf(stderr, "start failed: %s\n", error.description.UTF8String); return 3;
    }
    RimeApi *api = engine.api; RimeSessionId s = [engine createSession];
    if (argc > 4) for (NSString *pair in [@(argv[4]) componentsSeparatedByString:@";"]) {
        NSRange eq = [pair rangeOfString:@"="];
        if (eq.location != NSNotFound)
            api->set_property(s, [pair substringToIndex:eq.location].UTF8String, [pair substringFromIndex:eq.location + 1].UTF8String);
    }
    char line[4096], text[4096], page[16384];
    while (fgets(line, sizeof line, stdin)) {
        line[strcspn(line, "\r\n")] = 0;
        if (!*line) continue;
        api->clear_composition(s);
        if (keys) {
            printf("%s\t", line);
            for (const char *p = line; *p; ++p) {
                double t0 = now_ms();
                api->process_key(s, *p, 0);
                // 宿主每键都要取一次上下文（候选窗），算进耗时。
                first_candidate(api, s, text, sizeof text, NULL, 0);
                printf("%s%.3f", p == line ? "" : ",", now_ms() - t0);
            }
            printf("\t%s\n", text);
        } else {
            double t0 = now_ms();
            api->set_input(s, line);
            first_candidate(api, s, text, sizeof text, page, sizeof page);
            double ms = now_ms() - t0;
            printf("%s\t%s\t%.3f\t%s\n", line, text, ms, page);
        }
        fflush(stdout);
    }
    api->clear_composition(s);
    return 0;
}}
