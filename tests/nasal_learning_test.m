#define QT_NO_LEARNING_TEST_MAIN
#import "controller_learning_test.m"
#include <rime_levers_api.h>

int main(int argc, const char **argv) {
    @autoreleasepool {
        NSCAssert(argc == 4, @"shared-dir disposable-profile train|verify");
        BOOL train = strcmp(argv[3], "train") == 0;
        QTRimeEngine *engine = QTRimeEngine.sharedEngine; NSError *error;
        NSCAssert([engine startWithSharedDirectory:@(argv[1]) userDirectory:@(argv[2]) error:&error], @"%@", error);
        QTClient *client = [QTClient new];
        QTInputController *controller = [[QTInputController alloc] initWithServer:nil delegate:nil client:client];
        [controller activateServer:client];
        NSArray *cases = @[@[@"pingyin", @"拼音", @"pin yin"], @[@"rengmin", @"人民", @"ren min"],
            @[@"beijin", @"北京", @"bei jing"], @[@"fengxi", @"分析", @"fen xi"], @[@"qin", @"情", @"qing"]];
        for (NSArray *item in cases) {
            QTTestTypeText(controller, client, item[0]);
            if (train) {
                NSArray *choices = [controller candidates:client];
                BOOL present = NO;
                for (NSAttributedString *c in choices) if ([QTOriginalCandidate(c) isEqualToString:item[1]]) present = YES;
                NSCAssert(present || [item[1] isEqualToString:@"情"], @"Word nasal target must be on first native page: %@", item[0]);
                NSUInteger length = client.committed.length, inserts = client.inserts;
                NSCAssert(selectWord(controller, client, item[1], NO), @"Selectable target");
                NSCAssert(client.inserts == inserts + 1 && !client.marked.length &&
                    [[client.committed substringFromIndex:length] isEqualToString:item[1]], @"Exactly one correct commit %@: got %@, inserts %lu, marked %@", item[0], [client.committed substringFromIndex:length], (unsigned long)(client.inserts-inserts), client.marked);
                // #48: a word chosen fewer than 3 times stays behind the input's common
                // static words (fengxi: 缝隙); pick it 3 times to have it first.
                for (int pick = 1; pick < 3; ++pick) {
                    QTTestTypeText(controller, client, item[0]);
                    NSCAssert(selectWord(controller, client, item[1], NO), @"Selectable target again");
                }
                QTTestTypeText(controller, client, item[0]);
            }
            NSCAssert([QTOriginalCandidate([controller candidates:client][0]) isEqualToString:item[1]],
                @"Selected nasal correction remembered first (%s): %@", argv[3], item[0]);
            QTTestCancel(controller, client);
        }
        [controller deactivateServer:client];
        // Free the private teaching session as well before Levers opens LevelDB.
        engine.api->cleanup_all_sessions();
        RimeModule *module = engine.api->find_module("levers"); NSCAssert(module && module->get_api, @"Levers module");
        RimeLeversApi *levers = (RimeLeversApi *)module->get_api();
        NSString *path = [@(argv[2]) stringByAppendingPathComponent:@"nasal-test-export.txt"];
        NSCAssert(levers->export_user_dict("quiet_pinyin", path.fileSystemRepresentation) == (int)cases.count, @"Only explicitly selected terms learned");
        NSString *export = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:&error];
        for (NSArray *item in cases) {
            NSString *expected = [NSString stringWithFormat:@"%@\t%@\t3\n", item[1], item[2]];
            NSCAssert([export containsString:expected], @"Native canonical code and exactly one learning update per pick: %@", item[1]);
        }
        [engine stop];
        printf("PASS: nasal correction first-page recall, exact single commit, canonical learning and remembered first (%s)\n", argv[3]);
    }
    return 0;
}
