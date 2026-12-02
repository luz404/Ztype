// #94 学过的词按热度排：真引擎场景驱动（replay.py 回放评测用）。隔离 profile，宿主「最近选择 + 热度账本」用可拨的时钟。
// 用法：heat_driver <engine/share> <临时 profile>，stdin 每行一条命令：
//   s PY 词      打 PY、在前 200 个候选里选「词」上屏（librime 学习 + 宿主记录，和输入法里一样），输出「pick PY 词 原名次」
//   T 天数       宿主时钟往后拨（可以是小数；librime 用户词库按 tick，不受影响）
//   q PY [上文]  打 PY（可带光标前上文），输出「PY\t前 N 个候选」
//   o 属性 值    设宿主属性（例如 quiet_ranking_off 94 = 退回 #48）
#import <Foundation/Foundation.h>
#import "QTRimeEngine.h"
#import "QTSelectionMemory.h"

static double offset = 0;

int main(int argc, const char **argv) { @autoreleasepool {
    if (argc < 3) { fprintf(stderr, "usage: heat_driver share profile [topn]\n"); return 2; }
    int topn = argc > 3 ? atoi(argv[3]) : 10;
    QTRimeEngine *engine = QTRimeEngine.sharedEngine; NSError *error = nil;
    if (![engine startWithSharedDirectory:@(argv[1]) userDirectory:@(argv[2]) error:&error]) {
        fprintf(stderr, "start failed: %s\n", error.description.UTF8String); return 3;
    }
    // 换成可拨时钟的同一个文件（引擎里的 _selectionMemory 是私有的，用 KVC 换；只在这个评测驱动里这么做）。
    QTSelectionMemory *memory = [[QTSelectionMemory alloc]
        initWithPath:[@(argv[2]) stringByAppendingPathComponent:@"quiettype_choices.json"]
               clock:^NSTimeInterval { return NSDate.date.timeIntervalSince1970 + offset; }];
    [engine setValue:memory forKey:@"selectionMemory"];
    RimeApi *api = engine.api;
    RimeSessionId session = [engine createSession];
    NSMutableDictionary *props = [NSMutableDictionary dictionary];
    char line[1024];
    while (fgets(line, sizeof line, stdin)) {
        line[strcspn(line, "\r\n")] = 0;
        NSArray<NSString *> *parts = [@(line) componentsSeparatedByString:@" "];
        if (!parts.count || !parts[0].length) continue;
        NSString *cmd = parts[0];
        if ([cmd isEqualToString:@"T"] && parts.count > 1) { offset += parts[1].doubleValue * 86400; continue; }
        if ([cmd isEqualToString:@"o"] && parts.count > 2) { props[parts[1]] = parts[2]; continue; }
        if (parts.count < 2) continue;
        const char *input = parts[1].UTF8String;
        api->clear_composition(session);
        // 开始打字前宿主做的事（QTInputController handleEvent）：交最近选择 / 热度 / 现在的时间。
        api->set_property(session, "quiet_recent_revision", "");
        [engine prepareRankingForSession:session];
        for (NSString *name in props) api->set_property(session, name.UTF8String, [props[name] UTF8String]);
        NSString *context = [cmd isEqualToString:@"q"] && parts.count > 2 ? parts[2] : @"";
        api->set_property(session, "quiet_neural_context", context.UTF8String);
        for (const char *p = input; *p; ++p) api->process_key(session, *p, 0);
        NSMutableArray *list = [NSMutableArray array];
        RimeCandidateListIterator it = {0};
        int limit = [cmd isEqualToString:@"s"] ? 200 : topn;
        if (api->candidate_list_begin(session, &it)) {
            while (api->candidate_list_next(&it) && (int)list.count < limit) [list addObject:@(it.candidate.text)];
            api->candidate_list_end(&it);
        }
        if ([cmd isEqualToString:@"q"]) {
            printf("%s\t%s\n", input, [list componentsJoinedByString:@" "].UTF8String);
        } else if ([cmd isEqualToString:@"s"] && parts.count > 2) {
            NSUInteger index = [list indexOfObject:parts[2]];
            if (index == NSNotFound) { printf("pick %s %s 0\n", input, parts[2].UTF8String); api->clear_composition(session); fflush(stdout); continue; }
            api->select_candidate(session, index);
            RIME_STRUCT(RimeCommit, commit);
            if (api->get_commit(session, &commit)) api->free_commit(&commit);
            char pattern[512] = {0};
            NSString *patternText = nil;
            if (api->get_property(session, "quiet_commit_pattern", pattern, sizeof pattern) && pattern[0]) {
                NSArray *p = [@(pattern) componentsSeparatedByString:@"\t"];
                if (p.count == 2 && [p[1] isEqualToString:parts[2]]) patternText = p[0];
            }
            [engine recordSelectedText:parts[2] input:parts[1] pattern:patternText session:session];
            printf("pick %s %s %lu\n", input, parts[2].UTF8String, (unsigned long)index + 1);
        }
        api->clear_composition(session);
        fflush(stdout);
    }
    api->destroy_session(session);
    return 0;
}}
