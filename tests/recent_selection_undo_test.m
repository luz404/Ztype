#import <Foundation/Foundation.h>
#import "../src/QTRimeEngine.h"

static NSDictionary *Entries(QTRimeEngine *engine) {
    NSString *path = [engine.userDataDirectory stringByAppendingPathComponent:@"quiettype_choices.json"];
    return [NSJSONSerialization JSONObjectWithData:[NSData dataWithContentsOfFile:path] options:0 error:NULL][@"entries"];
}
static void Check(BOOL condition, NSString *message) { NSCAssert(condition, @"%@", message); }

int main(int argc, const char **argv) { @autoreleasepool {
    Check(argc == 3, @"shared-dir disposable-profile");
    NSString *profile = @(argv[2]);
    Check([profile containsString:@"quiettype-recent-undo-test."], @"Only a disposable profile is allowed");
    QTRimeEngine *engine = QTRimeEngine.sharedEngine; NSError *error = nil;
    Check([engine startWithSharedDirectory:@(argv[1]) userDirectory:profile error:&error], error.description);
    RimeSessionId first = [engine createSession], second = [engine createSession];
    uint64_t generation = engine.sessionGeneration;
    [engine recordSelectedText:@"微博" input:@"weibo" session:first];
    [engine recordSelectedText:@"波" input:@"bo" session:first];
    [engine recordSelectedText:@"你" input:@"n" session:first];
    NSDictionary *before = Entries(engine);
    Check(![engine beginRecentSelectionForSession:0 generation:generation] &&
          ![engine beginRecentSelectionForSession:first generation:generation + 1], @"Invalid ownership cannot capture a transaction");
    QTRecentSelectionUndo *nothing = [engine beginRecentSelectionForSession:first generation:generation];
    Check(![engine finishRecentSelection:nothing] && ![engine undoRecentSelection:nothing session:first generation:generation], @"No-write transaction cannot be undone");

    QTRecentSelectionUndo *single = [engine beginRecentSelectionForSession:first generation:generation];
    [engine recordSelectedText:@"微波" input:@"weibo" session:first];
    Check([engine finishRecentSelection:single], @"Commit JSON write is captured");
    Check([engine undoRecentSelection:single session:first generation:generation] && [Entries(engine) isEqual:before], @"Single choice restores exact prior JSON snapshot");
    Check(![engine undoRecentSelection:single session:first generation:generation], @"Token is consumed once");
    char recent[65536] = {0};
    engine.api->get_property(first, "quiet_recent_choices", recent, sizeof recent);
    Check(strstr(recent,"weibo\t微博\n") != NULL && strstr(recent,"weibo\t微波\n") == NULL, @"Current native ranking property is refreshed after JSON restoration");

    QTRecentSelectionUndo *pair = [engine beginRecentSelectionForSession:first generation:generation];
    [engine recordSelectedText:@"驳" input:@"bo" session:first];
    Check([engine learnAdjacentText:@"微" input:@"wei" followingText:@"驳" followingInput:@"bo"], @"Real private teaching replay succeeds");
    Check([engine finishRecentSelection:pair], @"Main and adjacent JSON writes captured together");
    Check([Entries(engine)[@"bo"][@"text"] isEqual:@"驳"] && [Entries(engine)[@"weibo"][@"text"] isEqual:@"微驳"], @"Both new preferences are present before undo");
    Check([engine undoRecentSelection:pair session:first generation:generation] && [Entries(engine) isEqual:before], @"One token restores both prior preferences and timestamps");

    QTRecentSelectionUndo *intervening = [engine beginRecentSelectionForSession:first generation:generation];
    [engine recordSelectedText:@"微波" input:@"weibo" session:first]; Check([engine finishRecentSelection:intervening], @"Intervening fixture sealed");
    [engine recordSelectedText:@"怒" input:@"n" session:second];
    NSDictionary *later = Entries(engine);
    Check(![engine undoRecentSelection:intervening session:first generation:generation] && [Entries(engine) isEqual:later], @"Another session's newer valid write cannot be erased");

    QTRecentSelectionUndo *wrong = [engine beginRecentSelectionForSession:first generation:generation];
    [engine recordSelectedText:@"微薄" input:@"weibo" session:first]; Check([engine finishRecentSelection:wrong], @"Wrong-session fixture sealed");
    later = Entries(engine);
    Check(![engine undoRecentSelection:wrong session:second generation:generation] &&
          ![engine undoRecentSelection:wrong session:first generation:generation] && [Entries(engine) isEqual:later], @"Wrong session consumes token without changing legitimate memory");

    QTRecentSelectionUndo *pending = [engine beginRecentSelectionForSession:first generation:generation];
    [engine recordSelectedText:@"围脖" input:@"weibo" session:first]; Check([engine finishRecentSelection:pending], @"Pending-composition fixture sealed");
    engine.api->set_input(first, "ni"); later = Entries(engine);
    Check(![engine undoRecentSelection:pending session:first generation:generation] && [Entries(engine) isEqual:later], @"New composition prevents rollback");
    engine.api->clear_composition(first);

    QTRecentSelectionUndo *forgotten = [engine beginRecentSelectionForSession:first generation:generation];
    [engine recordSelectedText:@"韦伯" input:@"weibo" session:first]; Check([engine finishRecentSelection:forgotten], @"Forget fixture sealed");
    [engine forgetRecentText:@"韦伯" input:@"weibo"]; later = Entries(engine);
    Check(![engine undoRecentSelection:forgotten session:first generation:generation] && [Entries(engine) isEqual:later], @"Explicit forgetting is not reversed");

    QTRecentSelectionUndo *old = [engine beginRecentSelectionForSession:first generation:generation];
    [engine recordSelectedText:@"微博" input:@"weibo" session:first]; Check([engine finishRecentSelection:old], @"Epoch fixture sealed");
    later = Entries(engine);
    NSURL *export = [NSURL fileURLWithPath:[profile stringByAppendingPathComponent:@"native-after-json-undo.tsv"]];
    Check([engine performDictionaryOperation:@"export" URL:export backupURL:nil error:&error] >= 0, error.description);
    RimeSessionId current = [engine createSession];
    Check(![engine undoRecentSelection:old session:current generation:engine.sessionGeneration] && [Entries(engine) isEqual:later], @"Cleanup epoch prevents rollback from an old client");
    NSString *native = [NSString stringWithContentsOfURL:export encoding:NSUTF8StringEncoding error:NULL];
    Check([native containsString:@"微驳\twei bo\t"], @"JSON undo makes no false claim to revert private native teaching transaction");
    [engine stop];
    puts("PASS: one-use JSON undo; exact prior state; real adjacent replay grouping; session/epoch/empty-composition/revision guards; native teaching limitation verified");
    return 0;
}}
