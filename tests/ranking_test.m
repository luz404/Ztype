// #64 首屏来源配额、#66 按「输入串+切分」记选择（Lua 端）、#67 没打完的末音节补全、
// #68 首选覆盖整个输入：真引擎回归 + 每键额外耗时（同一引擎开 / 关对照，p95 ≤ 3ms）。
// 用法：ranking-test <engine/share 副本（带测试过滤器）> <临时 profile> [逐行拼音或 jsonl 文件（耗时用，可选）]
// run_ranking.sh 会把 engine/share 克隆一份，只多挂一个测试用的 quiet_test_partial 过滤器
// （属性 quiet_test_partial_first=1 时把一个只管前半截的候选挪到第一，模拟上游排错，验 #68 守门）。
#import <Foundation/Foundation.h>
#import "../src/QTRimeEngine.h"
#include <time.h>

static void Check(BOOL condition, NSString *message) {
    if (!condition) { fprintf(stderr, "FAIL: %s\n", message.UTF8String); exit(1); }
}
static RimeApi *api;
static RimeSessionId session;
static const char *AllOff = "64,66,67,68,en";

static double NowMs(void) {
    struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec * 1e3 + t.tv_nsec / 1e6;
}
static void Type(const char *input) {
    api->clear_composition(session);
    for (const char *p = input; *p; ++p) api->process_key(session, *p, 0);
}
static void Off(const char *issues) { api->set_property(session, "quiet_ranking_off", issues ?: ""); }

// 首屏候选文字、组合的 preedit；第一个候选是否覆盖整串（用 candidate_list 拿不到范围，用 preedit 看）。
static NSArray<NSString *> *Page(const char *input, NSString **preedit) {
    Type(input);
    NSMutableArray *page = [NSMutableArray array];
    RIME_STRUCT(RimeContext, context);
    if (api->get_context(session, &context)) {
        for (int i = 0; i < context.menu.num_candidates; ++i) [page addObject:@(context.menu.candidates[i].text)];
        if (preedit) *preedit = context.composition.preedit ? @(context.composition.preedit) : @"";
        api->free_context(&context);
    }
    api->clear_composition(session);
    return page;
}
static NSString *First(const char *input, NSString **preedit) {
    NSArray *page = Page(input, preedit);
    return page.count ? page[0] : nil;
}
static NSString *Commit(const char *input, int index) {
    Type(input);
    NSString *text = nil;
    if (api->select_candidate(session, (size_t)index)) {
        RIME_STRUCT(RimeCommit, commit);
        if (api->get_commit(session, &commit)) {
            text = commit.text ? @(commit.text) : nil;
            api->free_commit(&commit);
        }
    }
    RIME_STRUCT(RimeContext, context);
    BOOL composing = NO;
    if (api->get_context(session, &context)) {
        composing = context.composition.length > 0;
        api->free_context(&context);
    }
    api->clear_composition(session);
    return composing ? nil : text;
}
static NSString *Property(const char *name) {
    char buffer[512] = {0};
    api->get_property(session, name, buffer, sizeof buffer);
    return @(buffer);
}

static NSArray<NSString *> *LatencyInputs(NSString *projectShare, NSString *extra) {
    NSMutableArray<NSString *> *inputs = [NSMutableArray arrayWithArray:@[
        @"zhegejingdia", @"zhegejingdian", @"tonghuaho", @"qidinenglia", @"butongdejinzitabeidia",
        @"bixudea", @"zhebudianyingkanqilaihenbucuoa", @"nihaom", @"hello", @"fangan"]];
    // run_ranking.sh 把 engine/sentence_cases*.json 链到 share 副本的上一级。
    NSString *engineDir = [projectShare stringByDeletingLastPathComponent];
    for (NSString *name in @[@"sentence_cases.json", @"sentence_holdout_cases.json"]) {
        NSData *data = [NSData dataWithContentsOfFile:[engineDir stringByAppendingPathComponent:name]];
        NSDictionary *json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
        for (NSDictionary *item in json[@"cases"]) if ([item[@"input"] isKindOfClass:NSString.class]) [inputs addObject:item[@"input"]];
    }
    if (extra) {
        NSString *raw = [NSString stringWithContentsOfFile:extra encoding:NSUTF8StringEncoding error:NULL];
        Check(raw != nil, @"Latency input file readable");
        [inputs removeAllObjects];
        for (NSString *line in [raw componentsSeparatedByString:@"\n"]) {
            if (!line.length) continue;
            if ([line hasPrefix:@"{"]) {
                NSDictionary *row = [NSJSONSerialization JSONObjectWithData:[line dataUsingEncoding:NSUTF8StringEncoding] options:0 error:NULL];
                if ([row[@"input"] isKindOfClass:NSString.class]) [inputs addObject:row[@"input"]];
            } else {
                [inputs addObject:line];
            }
        }
    }
    return inputs;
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

static double Percentile(NSMutableArray<NSNumber *> *values, double p) {
    if (!values.count) return 0;
    [values sortUsingSelector:@selector(compare:)];
    NSUInteger index = (NSUInteger)(p * (values.count - 1) + 0.5);
    return values[index].doubleValue;
}

int main(int argc, const char **argv) { @autoreleasepool {
    Check(argc == 3 || argc == 4, @"usage: ranking-test share-copy disposable-profile [latency-inputs]");
    NSString *profile = @(argv[2]);
    Check([profile containsString:@"quiettype-ranking."], @"Only a disposable profile is allowed");
    QTRimeEngine *engine = QTRimeEngine.sharedEngine; NSError *error = nil;
    Check([engine startWithSharedDirectory:@(argv[1]) userDirectory:profile error:&error], error.description ?: @"start");
    api = engine.api;
    session = [engine createSession];
    Check(session != 0, @"Session");
    [engine prepareRankingForSession:session];
    Off(NULL);

    // ---- #67 没打完的末音节：补全成完整音节出词，输入框不显示没打的字母 ----
    struct { const char *input, *first, *preedit; } complete[] = {
        {"zhegejingdia", "这个景点", "zhe'ge'jing'dia"},   // 原来「这个境地啊」
        {"tonghuaho", "通话后", "tong'hua'ho"},             // 原来「通话和哦」
        {"qidinenglia", "启迪能量", "qi'di'neng'lia"},       // 原来「起底能力啊」
        {"buto", "不同", "bu'to"},                           // 原来「不同哦」
    };
    for (size_t i = 0; i < sizeof complete / sizeof *complete; ++i) {
        NSString *preedit = nil;
        NSString *first = First(complete[i].input, &preedit);
        Off("67");
        NSString *old = First(complete[i].input, NULL);
        Off(NULL);
        printf("{\"issue\":67,\"input\":\"%s\",\"first\":\"%s\",\"preedit\":\"%s\",\"off\":\"%s\"}\n",
               complete[i].input, first.UTF8String, preedit.UTF8String, old.UTF8String);
        Check([first isEqualToString:@(complete[i].first)], [NSString stringWithFormat:@"#67 %s first %s, got %@", complete[i].input, complete[i].first, first]);
        Check([preedit isEqualToString:@(complete[i].preedit)], [NSString stringWithFormat:@"#67 %s preedit %s, got %@", complete[i].input, complete[i].preedit, preedit]);
        Check(![old isEqualToString:first], [NSString stringWithFormat:@"#67 %s changed by #67 (off %@)", complete[i].input, old]);
        NSArray *page = Page(complete[i].input, NULL);
        // 原首选不丢：不是简拼拼凑句的要在首屏；拼凑句（tong'hua'h'o 通话和哦）照微信挪到首屏后面，翻页能选到。
        BOOL kept = [page containsObject:old];
        if (!kept) {
            Type(complete[i].input);
            RimeCandidateListIterator iterator = {0};
            BOOL spliced = NO;
            if (api->candidate_list_begin(session, &iterator)) {
                while (api->candidate_list_next(&iterator) && iterator.index < 64)
                    if (!strcmp(iterator.candidate.text, old.UTF8String)) { kept = YES; spliced = iterator.index >= 9; break; }
                api->candidate_list_end(&iterator);
            }
            api->clear_composition(session);
            NSString *oldPreedit = nil;
            Off("64,67");
            First(complete[i].input, &oldPreedit);
            Off(NULL);
            BOOL abbreviation = NO;
            NSArray *pieces = [oldPreedit componentsSeparatedByString:@"'"];
            for (NSUInteger k = 0; k + 1 < pieces.count; ++k)
                if ([pieces[k] length] == 1 && ![@"aeo" containsString:pieces[k]]) abbreviation = YES;
            kept = kept && spliced && abbreviation;
        }
        Check(kept, [NSString stringWithFormat:@"#67 %s old first %@ still on page 1 (or a spliced abbreviation sentence after page 1)", complete[i].input, old]);
        NSString *committed = Commit(complete[i].input, 0);
        Check([committed isEqualToString:first], [NSString stringWithFormat:@"#67 %s commits whole %@, got %@", complete[i].input, first, committed]);
    }
    // 照微信（buto → 不同 不通 不投 不痛 不透…）：补全再多出几条同切分的整词，挤掉「不同哦」这类拼凑句；
    // 分数差太多的不出（qidinenglia 不出「其低能量」）。
    {
        NSArray<NSString *> *page = Page("buto", NULL);
        printf("{\"issue\":67,\"page\":\"buto\",\"candidates\":\"%s\"}\n", [page componentsJoinedByString:@" "].UTF8String);
        Check(page.count > 3 && [page[1] isEqualToString:@"不通"] && [page containsObject:@"不痛"],
              [NSString stringWithFormat:@"#67 buto: completions fill page 1 like WeChat (%@)", page]);
        NSUInteger junk = [page indexOfObject:@"不同哦"];
        Check(junk == NSNotFound || junk >= 4, [NSString stringWithFormat:@"#67 buto: 不同哦 behind completions (%@)", page]);
        Check(![Page("qidinenglia", NULL) containsObject:@"其低能量"], @"#67 qidinenglia: low-score completion 其低能量 not shown");
    }
    // 真的语气词、打完的音节、末尾简拼不动。
    struct { const char *input, *first; } keep[] = {
        {"bixudea", "必须的啊"}, {"zhebudianyingkanqilaihenbucuoa", "这部电影看起来很不错啊"}, {"nihaom", "你好吗"},
        {"zhegejingdian", NULL}, {"xian", NULL}, {"zhuajing", NULL},
    };
    for (size_t i = 0; i < sizeof keep / sizeof *keep; ++i) {
        NSString *first = First(keep[i].input, NULL);
        Off(AllOff);
        NSString *old = First(keep[i].input, NULL);
        Off(NULL);
        printf("{\"keep\":\"%s\",\"first\":\"%s\",\"off\":\"%s\"}\n", keep[i].input, first.UTF8String, old.UTF8String);
        Check([first isEqualToString:old], [NSString stringWithFormat:@"%s unchanged (%@ vs %@)", keep[i].input, first, old]);
        if (keep[i].first) Check([first isEqualToString:@(keep[i].first)], [NSString stringWithFormat:@"%s first %s", keep[i].input, keep[i].first]);
    }
    // 最近选择、#57 纠错记忆、置顶仍然优先于 #67。
    api->set_property(session, "quiet_recent_choices", "zhegejingdia\t这个境地啊\n");
    Check([First("zhegejingdia", NULL) isEqualToString:@"这个境地啊"], @"#67: recent choice still first");
    api->set_property(session, "quiet_recent_choices", "");
    api->set_property(session, "quiet_learned_corrections", "zhegejingdia\t这个境地啊\n");
    Check([First("zhegejingdia", NULL) isEqualToString:@"这个境地啊"], @"#67: #57 remembered correction still first");
    api->set_property(session, "quiet_learned_corrections", "");
    api->set_property(session, "quiet_candidate_rules", "zhegejingdia\t这个境地啊\tpin\n");
    Check([First("zhegejingdia", NULL) isEqualToString:@"这个境地啊"], @"#67: pin rule still first");
    api->set_property(session, "quiet_candidate_rules", "");

    // ---- #68 首选必须覆盖整个输入 ----
    // 测试过滤器把一个只管前半截的候选（这个井）挪到第一，模拟上游排错；守门把覆盖整串的放回第一。
    api->set_property(session, "quiet_test_partial_first", "1");
    Off("68");
    NSString *broken = First("zhegejingdi", NULL);
    Off(NULL);
    NSString *guarded = First("zhegejingdi", NULL);
    api->set_property(session, "quiet_test_partial_first", "");
    NSString *normal = First("zhegejingdi", NULL);
    printf("{\"issue\":68,\"partial_first_without_guard\":\"%s\",\"with_guard\":\"%s\",\"normal\":\"%s\"}\n",
           broken.UTF8String, guarded.UTF8String, normal.UTF8String);
    Check(broken.length && ![broken isEqualToString:normal], @"#68 fixture puts a partial candidate first");
    Check([guarded isEqualToString:normal], [NSString stringWithFormat:@"#68 first covers the whole input (%@ vs %@)", guarded, normal]);

    // ---- #64 首屏按来源限配额：超额的英文 / 简拼派生让位给整句 / 精确候选 ----
    // lon：原来首屏 9 个全是英文补全（lone long London …），龙 不在首屏；
    // 配额后英文只留 1 个（只关 #64 对照；英文抢首选另外测），龙 进首屏、long 换到首屏后面。
    // tasho：首屏里有 4 条中间夹简拼的（他是哦 他说哦 他说话哦 她是哦），整词「他受」排在它们后面；
    // 配额后只留 1 条在它前面：他受 挪到第 3，超额的往后挪（首屏里还在）。#63 删掉 shi→sho 错拼以前，
    // 首屏后面有「他是」「他说」这种覆盖整段的纠错候选可换上来；现在首屏后面只剩半截候选，
    // 所以要能让位给首屏里排在后面的整词。首选从不挪，候选不丢。
    // promoted 的位置要变靠前（或新进首屏），demoted 的位置要变靠后（或离开首屏）。
    NSCharacterSet *latin = [NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ"];
    struct { const char *input, *promoted, *demoted; } quotas[] = {
        {"lon", "龙", "long"},
        {"tasho", "他受", "他说哦"},
    };
    for (size_t i = 0; i < sizeof quotas / sizeof *quotas; ++i) {
        Off("en");
        NSArray<NSString *> *on = Page(quotas[i].input, NULL);
        Off("64,en");
        NSArray<NSString *> *off = Page(quotas[i].input, NULL);
        Off(NULL);
        printf("{\"issue\":64,\"input\":\"%s\",\"on\":\"%s\",\"off\":\"%s\"}\n", quotas[i].input,
               [on componentsJoinedByString:@" "].UTF8String, [off componentsJoinedByString:@" "].UTF8String);
        Check([on.firstObject isEqualToString:off.firstObject], @"#64 never moves the first candidate");
        Check(on.count == off.count, @"#64 keeps the page size");
        NSUInteger promotedOn = [on indexOfObject:@(quotas[i].promoted)], promotedOff = [off indexOfObject:@(quotas[i].promoted)];
        NSUInteger demotedOn = [on indexOfObject:@(quotas[i].demoted)], demotedOff = [off indexOfObject:@(quotas[i].demoted)];
        Check(promotedOn != NSNotFound && (promotedOff == NSNotFound || promotedOn < promotedOff),
              [NSString stringWithFormat:@"#64 %s: %s moves up on page 1", quotas[i].input, quotas[i].promoted]);
        Check(demotedOff != NSNotFound && (demotedOn == NSNotFound || demotedOn > demotedOff) &&
              (demotedOn == NSNotFound || promotedOn < demotedOn),
              [NSString stringWithFormat:@"#64 %s: %s moves down behind %s", quotas[i].input, quotas[i].demoted, quotas[i].promoted]);
        // 被换下来的还在后面（第 2 页能选到）。
        Off("en");
        Type(quotas[i].input);
        RimeCandidateListIterator iterator = {0};
        BOOL found = NO;
        if (api->candidate_list_begin(session, &iterator)) {
            while (api->candidate_list_next(&iterator) && iterator.index < 64)
                if (!strcmp(iterator.candidate.text, quotas[i].demoted)) { found = YES; break; }
            api->candidate_list_end(&iterator);
        }
        api->clear_composition(session);
        Off(NULL);
        Check(found, [NSString stringWithFormat:@"#64 %s: %s still selectable later", quotas[i].input, quotas[i].demoted]);
    }
    {
        NSArray *page = Page("lon", NULL);
        NSUInteger english = 0;
        for (NSString *text in page) if ([text rangeOfCharacterFromSet:latin].location == 0) english++;
        Check(english <= 1, [NSString stringWithFormat:@"#64 at most one English word on page 1 (%@)", page]);
    }

    // ---- 英文抢首选（主控 11-30）：输入是拼音时中文整词排第一；真的英文输入不动 ----
    struct { const char *input, *first, *old; } chinese[] = {
        {"lon", "龙", "lone"}, {"ton", "同", "ton"}, {"con", "从", "con"}, {"zon", "总", "zone"},
    };
    for (size_t i = 0; i < sizeof chinese / sizeof *chinese; ++i) {
        NSArray<NSString *> *page = Page(chinese[i].input, NULL);
        Off("en");
        NSString *old = First(chinese[i].input, NULL);
        Off(NULL);
        printf("{\"english_first\":\"%s\",\"page\":\"%s\",\"off\":\"%s\"}\n", chinese[i].input,
               [page componentsJoinedByString:@" "].UTF8String, old.UTF8String);
        Check([page.firstObject isEqualToString:@(chinese[i].first)], [NSString stringWithFormat:@"%s first %s, got %@", chinese[i].input, chinese[i].first, page.firstObject]);
        Check([old isEqualToString:@(chinese[i].old)], [NSString stringWithFormat:@"%s was %s before (got %@)", chinese[i].input, chinese[i].old, old]);
        // 照微信：英文让出首选后首屏不留英文，翻页还能选到。
        NSUInteger english = 0;
        for (NSString *text in page) if ([text rangeOfCharacterFromSet:latin].location == 0) english++;
        Check(page.count == 9 && english == 0, [NSString stringWithFormat:@"%s: no English on page 1 (%@)", chinese[i].input, page]);
        Type(chinese[i].input);
        RimeCandidateListIterator iterator = {0};
        BOOL later = NO;
        if (api->candidate_list_begin(session, &iterator)) {
            while (api->candidate_list_next(&iterator) && iterator.index < 64)
                if (!strcmp(iterator.candidate.text, chinese[i].old)) { later = iterator.index >= 9; break; }
            api->candidate_list_end(&iterator);
        }
        api->clear_composition(session);
        Check(later, [NSString stringWithFormat:@"%s: English %s still selectable after page 1", chinese[i].input, chinese[i].old]);
    }
    {
        NSArray<NSString *> *page = Page("ton", NULL);
        Check(page.count > 1 && [page[1] isEqualToString:@"通"], [NSString stringWithFormat:@"ton: 通 second like WeChat (%@)", page]);
    }
    struct { const char *input, *first; } english[] = {
        {"hello", "hello"}, {"iphone", "iPhone"}, {"obsiadian", "Obsidian"}, {"github", "GitHub"},
        {"lemon", "lemon"}, {"amazon", "Amazon"}, {"salon", "salon"},
    };
    for (size_t i = 0; i < sizeof english / sizeof *english; ++i) {
        NSString *first = First(english[i].input, NULL);
        Check([first isEqualToString:@(english[i].first)], [NSString stringWithFormat:@"English %s first %s, got %@", english[i].input, english[i].first, first]);
    }
    // 用户学过的英文（#45 英文常用词、最近选择）照旧第一。
    api->set_property(session, "quiet_english_learned", "W\tton\tton\t3\t0\n");
    Check([First("ton", NULL) isEqualToString:@"ton"], @"Learned English word ton stays first");
    api->set_property(session, "quiet_english_learned", "");
    api->set_property(session, "quiet_recent_choices", "lon\tlone\t3\n");
    Check([First("lon", NULL) isEqualToString:@"lone"], @"Recent English choice lone stays first");
    api->set_property(session, "quiet_recent_choices", "");

    // ---- #66 按「输入串+切分」记选择（宿主属性 → quiet_rank） ----
    // fangan：方案 fang'an（4,2）、反感 fan'gan（3,3）。方案是高频词，按 #48 金刚区规则
    // 学到的词要选够 3 次才能排进前 4，所以记录带次数 3。
    struct { const char *record; BOOL first; } patterns[] = {
        {"fangan|3,3\t反感\t3\n", YES},   // 切分对得上：排第一
        {"fangan|4,2\t反感\t3\n", NO},    // 同一个词、切分对不上：不提
        {"fangan\t反感\t3\n", YES},       // #66 以前的旧记录（只有字母）：照旧
    };
    for (size_t i = 0; i < sizeof patterns / sizeof *patterns; ++i) {
        api->set_property(session, "quiet_recent_choices", patterns[i].record);
        NSString *first = First("fangan", NULL);
        Check([first isEqualToString:@"反感"] == patterns[i].first,
              [NSString stringWithFormat:@"#66 record %s → first %@", patterns[i].record, first]);
    }
    api->set_property(session, "quiet_recent_choices", "");
    // 上屏时 quiet_rank 把选中候选的切分交给宿主（quiet_commit_pattern = 长度\t文字）。
    int index = (int)[Page("fangan", NULL) indexOfObject:@"反感"];
    Check(index > 0 && index < 9, @"反感 on page 1");
    Check([Commit("fangan", index) isEqualToString:@"反感"], @"Commit 反感");
    Check([Property("quiet_commit_pattern") isEqualToString:@"3,3\t反感"],
          [NSString stringWithFormat:@"#66 commit pattern 3,3, got %@", Property("quiet_commit_pattern")]);
    Check([Commit("zhegejingdia", 0) isEqualToString:@"这个景点"], @"Commit 这个景点");
    Check([Property("quiet_commit_pattern") isEqualToString:@"3,2,4,3\t这个景点"],
          [NSString stringWithFormat:@"#66 commit pattern of a #67 candidate follows the typed letters, got %@", Property("quiet_commit_pattern")]);
    // 分段选：先选「你」再选「好」，长度按段拼起来。
    Type("nihao");
    {
        RIME_STRUCT(RimeContext, context);
        int partial = -1;
        if (api->get_context(session, &context)) {
            for (int i = 0; i < context.menu.num_candidates; ++i) if (!strcmp(context.menu.candidates[i].text, "你")) partial = i;
            api->free_context(&context);
        }
        Check(partial >= 0, @"你 on page 1");
        api->select_candidate(session, (size_t)partial);
        RIME_STRUCT(RimeContext, rest);
        int an = -1;
        if (api->get_context(session, &rest)) {
            for (int i = 0; i < rest.menu.num_candidates; ++i) if (!strcmp(rest.menu.candidates[i].text, "好")) an = i;
            api->free_context(&rest);
        }
        Check(an >= 0, @"好 for the rest");
        api->select_candidate(session, (size_t)an);
        RIME_STRUCT(RimeCommit, commit);
        if (api->get_commit(session, &commit)) api->free_commit(&commit);
        Check([Property("quiet_commit_pattern") isEqualToString:@"2,3\t你好"],
              [NSString stringWithFormat:@"#66 partial selections, got %@", Property("quiet_commit_pattern")]);
        api->clear_composition(session);
    }

    // ---- 每次按键的额外耗时（四项全开 vs 全关，#60 两边都开） ----
    NSArray<NSString *> *inputs = LatencyInputs(@(argv[1]), argc == 4 ? @(argv[3]) : nil);
    NSMutableArray<NSNumber *> *extra = [NSMutableArray array], *extraVowel = [NSMutableArray array];
    NSMutableArray<NSNumber *> *onTimes = [NSMutableArray array], *offTimes = [NSMutableArray array];
    const int reps = 3;
    for (NSString *item in inputs) {
        const char *input = item.UTF8String;
        size_t n = strlen(input);
        if (!n || n > 256) continue;
        double best[2][256];
        for (int m = 0; m < 2; ++m) for (size_t k = 0; k < n; ++k) best[m][k] = 1e9;
        for (int r = 0; r < reps; ++r) {
            for (int step = 0; step < 2; ++step) {
                int mode = (r + step) % 2;
                Off(mode == 0 ? NULL : AllOff);
                double times[256];
                TimeKeys(input, times);
                for (size_t k = 0; k < n; ++k) if (times[k] < best[mode][k]) best[mode][k] = times[k];
            }
        }
        Off(NULL);
        for (size_t k = 0; k < n; ++k) {
            double delta = best[0][k] - best[1][k];
            [extra addObject:@(delta)];
            [onTimes addObject:@(best[0][k])];
            [offTimes addObject:@(best[1][k])];
            if (input[k] == 'a' || input[k] == 'e' || input[k] == 'o') [extraVowel addObject:@(delta)];
        }
    }
    double p95 = Percentile(extra, 0.95), p50 = Percentile(extra, 0.5), worst = Percentile(extra, 1.0);
    double vowelP95 = Percentile(extraVowel, 0.95);
    printf("{\"latency\":{\"inputs\":%lu,\"keys\":%lu,\"extra_p50_ms\":%.3f,\"extra_p95_ms\":%.3f,\"extra_max_ms\":%.3f,"
           "\"aeo_keys\":%lu,\"aeo_extra_p95_ms\":%.3f,\"on_p95_ms\":%.3f,\"off_p95_ms\":%.3f}}\n",
           (unsigned long)inputs.count, (unsigned long)extra.count, p50, p95, worst,
           (unsigned long)extraVowel.count, vowelP95, Percentile(onTimes, 0.95), Percentile(offTimes, 0.95));
    Check(p95 <= 3.0, [NSString stringWithFormat:@"Per-key extra time p95 %.3fms <= 3ms", p95]);
    Check(vowelP95 <= 3.0, [NSString stringWithFormat:@"a/e/o key extra time p95 %.3fms <= 3ms", vowelP95]);
    printf("ranking test passed\n");
    return 0;
}}
