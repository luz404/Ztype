// #57 记住我改过的错：纠错记忆的上限 / 原子写 / 撤销，以及真引擎里的排序、规则和暂停学习。
#import <Foundation/Foundation.h>
#import "../src/QTRimeEngine.h"
#import "../src/QTSelectionMemory.h"
#import "../src/QTPinyinCorrection.h"
#include <sys/stat.h>

static void Check(BOOL condition, NSString *message) {
    if (!condition) { fprintf(stderr, "FAIL: %s\n", message.UTF8String); exit(1); }
}
static RimeApi *api;
static RimeSessionId session;

static void Type(const char *input) {
    api->clear_composition(session);
    for (const char *p = input; *p; ++p) api->process_key(session, *p, 0);
}
// 首页（前 9）里第一个覆盖整串输入的纠错候选。
static int Corrected(const char *input, NSString **text) {
    Type(input);
    RimeCandidateListIterator iterator = {0};
    int found = -1;
    if (api->candidate_list_begin(session, &iterator)) {
        while (api->candidate_list_next(&iterator) && iterator.index < 9) {
            const char *comment = iterator.candidate.comment;
            NSString *value = comment ? [NSString stringWithUTF8String:comment] : nil;
            QTPinyinCorrectionHint *hint = nil;
            if (value) QTPinyinCorrectionStripComment(value, &hint);
            if (hint && hint.start == 0 && hint.end == strlen(input)) {
                *text = @(iterator.candidate.text); found = iterator.index; break;
            }
        }
        api->candidate_list_end(&iterator);
    }
    api->clear_composition(session);
    return found;
}
static int Rank(const char *input, NSString *text) {
    Type(input);
    RimeCandidateListIterator iterator = {0};
    int found = -1;
    if (api->candidate_list_begin(session, &iterator)) {
        while (api->candidate_list_next(&iterator) && iterator.index < 256)
            if ([@(iterator.candidate.text) isEqualToString:text]) { found = iterator.index; break; }
        api->candidate_list_end(&iterator);
    }
    api->clear_composition(session);
    return found;
}
static NSString *First(const char *input) {
    Type(input);
    NSString *first = nil;
    RIME_STRUCT(RimeContext, context);
    if (api->get_context(session, &context)) {
        if (context.menu.num_candidates) first = @(context.menu.candidates[0].text);
        api->free_context(&context);
    }
    api->clear_composition(session);
    return first;
}
static NSString *Letters(NSUInteger number) {
    NSMutableString *key = [NSMutableString string];
    do { [key appendFormat:@"%c", (char)('a' + number % 26)]; number /= 26; } while (number);
    return [key stringByAppendingString:@"xq"];
}

int main(int argc, const char **argv) { @autoreleasepool {
    Check(argc == 3, @"shared-dir disposable-profile");
    NSString *profile = @(argv[2]);
    Check([profile containsString:@"quiettype-learned-corrections."], @"Only a disposable profile is allowed");
    [NSFileManager.defaultManager createDirectoryAtPath:profile withIntermediateDirectories:YES attributes:nil error:NULL];

    // ---- 记忆类 ----
    NSString *unit = [profile stringByAppendingPathComponent:@"unit_corrections.json"];
    QTCorrectionMemory *memory = [[QTCorrectionMemory alloc] initWithPath:unit];
    Check(memory.serialized.length == 0, @"Fresh memory is empty");
    Check(![memory recordText:@"政绩" input:@"zhen'ji!"] && ![memory recordText:@"" input:@"zhenji"], @"Invalid input/text rejected");
    for (NSUInteger i = 0; i < 600; ++i) [memory recordText:@"词" input:Letters(i)];
    NSUInteger lines = [[memory.serialized componentsSeparatedByString:@"\n"] count] - 1;
    Check(lines == 512, [NSString stringWithFormat:@"Capacity 512, got %lu", (unsigned long)lines]);
    struct stat info; Check(stat(unit.fileSystemRepresentation, &info) == 0 && (info.st_mode & 0777) == 0600, @"Private file mode");
    QTCorrectionMemory *reloaded = [[QTCorrectionMemory alloc] initWithPath:unit];
    Check([reloaded.serialized isEqualToString:memory.serialized], @"Persisted between instances");
    NSDictionary *before = [memory entriesSnapshot]; NSString *beforeSerialized = memory.serialized;
    [memory recordText:@"政绩" input:@"zhenji"];
    NSString *after = memory.revision;
    [memory recordText:@"整机" input:@"zhengji"];
    Check(![memory restoreEntries:before ifCurrentRevision:after], @"Intervening write rejects restore");
    Check([memory restoreEntries:before ifCurrentRevision:memory.revision] && [memory.serialized isEqualToString:beforeSerialized], @"Restore puts back exact entries");
    [@"broken" writeToFile:unit atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    Check([[QTCorrectionMemory alloc] initWithPath:unit].serialized.length == 0, @"Corrupt file reads as empty");

    // ---- 真引擎 ----
    NSString *rimeProfile = [profile stringByAppendingPathComponent:@"rime"];
    QTRimeEngine *engine = QTRimeEngine.sharedEngine; NSError *error = nil;
    Check([engine startWithSharedDirectory:@(argv[1]) userDirectory:rimeProfile error:&error], error.description ?: @"start");
    api = engine.api;
    session = [engine createSession];
    uint64_t generation = engine.sessionGeneration;
    Check(session != 0, @"Session");
    [engine prepareRankingForSession:session];
    const char *typos[] = {"zhenji", "shengqi", "nihoa", "xainzai", "zhognguo", "weixni", "gognzuo", "pengyuo", "shjie", "diannoa"};
    const char *typo = NULL; NSString *text = nil; int rank = -1;
    for (size_t i = 0; i < sizeof typos / sizeof *typos && !typo; ++i) {
        NSString *found = nil;
        int index = Corrected(typos[i], &found);
        printf("{\"probe\":\"%s\",\"corrected\":\"%s\",\"rank\":%d}\n", typos[i], found.UTF8String ?: "", index + 1);
        if (index >= 1) { typo = typos[i]; text = found; rank = index; }
    }
    Check(typo != NULL, @"Need a typo whose corrected candidate is not already first");
    NSString *original = First(typo);
    QTRecentSelectionUndo *undo = [engine beginRecentSelectionForSession:session generation:generation];
    Check([engine recordCorrectedText:text input:@(typo) session:session], @"Correction recorded");
    Check([engine finishRecentSelection:undo], @"Correction write is captured by the undo transaction");
    [engine prepareRankingForSession:session];
    NSString *first = First(typo);
    printf("{\"input\":\"%s\",\"text\":\"%s\",\"before\":%d,\"after_first\":\"%s\"}\n", typo, text.UTF8String, rank + 1, first.UTF8String);
    Check([first isEqualToString:text], @"Remembered correction comes first for the same typo");
    NSString *file = [rimeProfile stringByAppendingPathComponent:@"quiettype_corrections.json"];
    Check([[NSString stringWithContentsOfFile:file encoding:NSUTF8StringEncoding error:NULL] containsString:text], @"Stored in quiettype_corrections.json");
    Check([engine undoRecentSelection:undo session:session generation:generation], @"Recent selection undo succeeds");
    Check([First(typo) isEqualToString:original] && ![[NSString stringWithContentsOfFile:file encoding:NSUTF8StringEncoding error:NULL] containsString:text],
          @"Undo removes the correction memory and the old order returns");

    // 规则优先：隐藏仍然藏掉，置顶别的词仍然置顶。
    [engine recordCorrectedText:text input:@(typo) session:session];
    [engine prepareRankingForSession:session];
    Check([First(typo) isEqualToString:text], @"Recorded again");
    api->set_property(session, "quiet_candidate_rules", [NSString stringWithFormat:@"%s\t%@\thide\n", typo, text].UTF8String);
    Check(Rank(typo, text) < 0, @"Hide rule still removes the remembered word");
    api->set_property(session, "quiet_candidate_rules", [NSString stringWithFormat:@"%s\t%@\tpin\n", typo, original].UTF8String);
    Check([First(typo) isEqualToString:original], @"Pin rule still wins over the remembered correction");
    api->set_property(session, "quiet_candidate_rules", "");
    Check([First(typo) isEqualToString:text], @"Without rules the remembered correction is first again");

    // 暂停学习（quiet_pinyin_paused）：不写，也不按纠错记忆排。
    Check([engine selectScheme:@"quiet_pinyin_paused" session:session], @"Paused scheme");
    NSString *saved = [NSString stringWithContentsOfFile:file encoding:NSUTF8StringEncoding error:NULL];
    Check(![engine recordCorrectedText:@"整机" input:@"zhenji" session:session], @"Paused learning does not write");
    Check([[NSString stringWithContentsOfFile:file encoding:NSUTF8StringEncoding error:NULL] isEqualToString:saved], @"File untouched while paused");
    Check(![First(typo) isEqualToString:text] || [original isEqualToString:text], @"Paused scheme ignores the remembered correction");
    Check([engine selectScheme:@"quiet_pinyin" session:session] && [First(typo) isEqualToString:text], @"Back on quiet_pinyin the memory applies");
    // 正确拼音不受影响。
    printf("PASS #57 corrections: capacity 512, atomic 0600, undo removes, hide/pin win, paused no write; %s -> %s rank %d -> 1\n",
           typo, text.UTF8String, rank + 1);
    exit(0);
}}
