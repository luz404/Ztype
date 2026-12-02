// #71 坏例调试：用真引擎（QTRimeEngine，和 seg-probe 一样）重放一串拼音，输出 JSON：
// 最终候选（带来源标记）+ 每个过滤器之后的排序快照 + quiet_neural 的决定。
// 一般不直接用，由 tools/debug/trace.py 编译、准备临时 share 副本（插好快照过滤器）后调用。
// 用法：candidate_trace <share> <user-dir> <步骤名,逗号分隔> <depth> <show> [--prop k=v]... -- 拼音...
#import <Foundation/Foundation.h>
#import "../../src/QTRimeEngine.h"

static RimeApi *api;
static RimeSessionId session;

static NSString *Property(const char *name) {
    static char buffer[1 << 16];
    buffer[0] = 0;
    if (!api->get_property(session, name, buffer, sizeof buffer)) return @"";
    return @(buffer) ?: @"";
}

static NSArray *ParseSnapshot(NSString *raw) {
    NSMutableArray *rows = [NSMutableArray array];
    NSArray *keys = @[@"index", @"text", @"type", @"genuine_type", @"dynamic", @"quality", @"weight", @"source",
        @"preedit", @"start", @"end", @"comment"];
    for (NSString *line in [raw componentsSeparatedByString:@"\n"]) {
        if (!line.length) continue;
        NSArray *fields = [line componentsSeparatedByString:@"\t"];
        NSMutableDictionary *row = [NSMutableDictionary dictionary];
        for (NSUInteger i = 0; i < keys.count && i < fields.count; ++i) row[keys[i]] = fields[i];
        [rows addObject:row];
    }
    return rows;
}

// 宿主专用标记：纠错 \x1EQTP1…\x1F、表情 \x1EQTE1\x1F、来源 \x1EQTD1\t代码\t中文\x1F。
static NSString *StripMarkers(NSString *comment, NSString **source) {
    NSMutableString *out = [NSMutableString string];
    NSUInteger i = 0;
    while (i < comment.length) {
        unichar c = [comment characterAtIndex:i];
        if (c == 0x1e) {
            NSRange end = [comment rangeOfString:@"\x1f" options:0 range:NSMakeRange(i, comment.length - i)];
            if (end.location == NSNotFound) break;
            NSString *marker = [comment substringWithRange:NSMakeRange(i + 1, end.location - i - 1)];
            if ([marker hasPrefix:@"QTD1\t"] && source) {
                NSArray *parts = [marker componentsSeparatedByString:@"\t"];
                if (parts.count >= 2) *source = parts[1];
            }
            i = NSMaxRange(end);
            continue;
        }
        [out appendFormat:@"%C", c];
        ++i;
    }
    return out;
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        if (argc < 7) {
            fprintf(stderr, "usage: candidate_trace <share> <user-dir> <steps> <depth> <show> [--prop k=v]... -- pinyin...\n");
            return 2;
        }
        NSString *share = @(argv[1]), *user = @(argv[2]);
        NSArray<NSString *> *steps = [@(argv[3]) componentsSeparatedByString:@","];
        int show = atoi(argv[5]);
        NSMutableArray<NSArray<NSString *> *> *properties = [NSMutableArray array];
        NSMutableArray<NSString *> *inputs = [NSMutableArray array];
        BOOL rest = NO;
        for (int i = 6; i < argc; ++i) {
            NSString *arg = @(argv[i]);
            if (!rest && [arg isEqualToString:@"--"]) { rest = YES; continue; }
            if (!rest && [arg isEqualToString:@"--prop"] && i + 1 < argc) {
                NSString *pair = @(argv[++i]);
                NSRange eq = [pair rangeOfString:@"="];
                if (eq.location == NSNotFound) { fprintf(stderr, "bad --prop %s\n", pair.UTF8String); return 2; }
                [properties addObject:@[[pair substringToIndex:eq.location], [pair substringFromIndex:NSMaxRange(eq)]]];
                continue;
            }
            [inputs addObject:arg];
        }
        NSError *error;
        QTRimeEngine *engine = QTRimeEngine.sharedEngine;
        if (![engine startWithSharedDirectory:share userDirectory:user error:&error]) {
            fprintf(stderr, "engine start failed: %s\n", error.description.UTF8String);
            return 3;
        }
        api = engine.api;
        session = [engine createSession];
        if (!session) { fprintf(stderr, "no session\n"); return 3; }
        api->set_property(session, "quiet_debug", "on");
        api->set_property(session, "quiet_debug_trace", "1");
        api->set_property(session, "quiet_debug_depth", argv[4]);
        api->set_property(session, "quiet_neural_debug", "1");
        for (NSArray *pair in properties) api->set_property(session, [pair[0] UTF8String], [pair[1] UTF8String]);
        NSMutableArray *results = [NSMutableArray array];
        for (NSString *input in inputs) {
            api->clear_composition(session);
            for (NSString *name in steps) api->set_property(session, [@"quiet_debug_step_" stringByAppendingString:name].UTF8String, "");
            api->set_property(session, "quiet_neural_last", "");
            // 像打字一样一个键一个键地按（quiet_neural_clock 按键时记时刻）。
            const char *keys = input.UTF8String;
            for (const char *p = keys; *p; ++p) api->process_key(session, (unsigned char)*p, 0);
            NSMutableDictionary *result = [NSMutableDictionary dictionary];
            result[@"input"] = input;
            RIME_STRUCT(RimeContext, context);
            if (api->get_context(session, &context)) {
                result[@"preedit"] = context.composition.preedit ? @(context.composition.preedit) : @"";
                api->free_context(&context);
            }
            NSMutableArray *menu = [NSMutableArray array];
            RimeCandidateListIterator iterator = {0};
            if (api->candidate_list_begin(session, &iterator)) {
                while (api->candidate_list_next(&iterator) && iterator.index < show) {
                    NSString *source = @"";
                    NSString *comment = iterator.candidate.comment ? StripMarkers(@(iterator.candidate.comment), &source) : @"";
                    [menu addObject:@{@"text": @(iterator.candidate.text ?: ""), @"comment": comment, @"source": source}];
                }
                api->candidate_list_end(&iterator);
            }
            result[@"menu"] = menu;
            NSMutableArray *snapshots = [NSMutableArray array];
            for (NSString *name in steps)
                [snapshots addObject:@{@"step": name, @"candidates":
                    ParseSnapshot(Property([@"quiet_debug_step_" stringByAppendingString:name].UTF8String))}];
            result[@"steps"] = snapshots;
            result[@"neural"] = Property("quiet_neural_last");
            [results addObject:result];
            api->clear_composition(session);
        }
        NSData *json = [NSJSONSerialization dataWithJSONObject:results options:NSJSONWritingPrettyPrinted error:&error];
        fwrite(json.bytes, 1, json.length, stdout);
        fputc('\n', stdout);
        [engine stop];
    }
    return 0;
}
