// #66 记住同一串输入选过的词（键 = 输入串 + 音节切分长度）：真控制器 + 真引擎，跨进程持久化。
// train：选 3 次「反感」（fangan 的第 2 个，切分 fan'gan；#48 金刚区要 3 次）→ 排第一；
//        暂停学习、安全输入时选的不写。
// verify（另起进程）：文件里是 fangan|3,3 → 反感，打 fangan 仍是反感第一；改选「方案」后反感退回，
// 记录换成 fangan|4,2 → 方案（同一串输入只留一条）。
#define QT_NO_LEARNING_TEST_MAIN
#import "controller_learning_test.m"
#undef QT_NO_LEARNING_TEST_MAIN

static Boolean QTTestSecureInput;
static Boolean QTTestSecureInputEnabled(void) { return QTTestSecureInput; }

static NSString *firstOf(QTInputController *controller, QTClient *client, NSString *pinyin) {
    QTTestTypeText(controller, client, pinyin);
    NSArray *candidates = [controller candidates:client];
    NSString *first = candidates.count ? QTOriginalCandidate(candidates[0]) : @"";
    QTTestCancel(controller, client);
    return first;
}

static NSDictionary *savedEntries(NSString *profile) {
    NSData *data = [NSData dataWithContentsOfFile:[profile stringByAppendingPathComponent:@"quiettype_choices.json"]];
    NSDictionary *json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
    return [json[@"entries"] isKindOfClass:NSDictionary.class] ? json[@"entries"] : @{};
}

static NSArray *keysWithPrefix(NSDictionary *entries, NSString *letters) {
    NSMutableArray *keys = [NSMutableArray array];
    for (NSString *key in entries)
        if ([key isEqualToString:letters] || [key hasPrefix:[letters stringByAppendingString:@"|"]]) [keys addObject:key];
    return keys;
}

static void setLearning(BOOL on) {
    NSError *error;
    NSCAssert([QTPreferences.sharedPreferences applyValues:@{QTPreferenceLearningEnabled: on ? @YES : @NO} error:&error], @"%@", error);
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        NSCAssert(argc == 4, @"shared disposable-profile train|verify");
        NSString *profile = @(argv[2]);
        NSCAssert([profile containsString:@"quiettype-ranking."], @"Only a disposable profile is allowed");
        NSError *error;
        QTRimeEngine *engine = QTRimeEngine.sharedEngine;
        NSCAssert([engine startWithSharedDirectory:@(argv[1]) userDirectory:profile error:&error], @"%@", error);
        [QTGlossary setSharedGlossary:[[QTGlossary alloc] initWithEntries:@{}]];
        QTSecureInputEnabled = QTTestSecureInputEnabled;
        QTClient *client = [QTClient new];
        QTInputController *controller = [[QTInputController alloc] initWithServer:nil delegate:nil client:client];
        [controller activateServer:client];
        if (strcmp(argv[3], "train") == 0) {
            setLearning(YES);
            NSCAssert([firstOf(controller, client, @"fangan") isEqualToString:@"方案"], @"Fixture: 方案 first initially");
            // 方案是高频词：按 #48 金刚区规则，学到的词选够 3 次才排进前 4。
            for (int pick = 0; pick < 3; ++pick) {
                QTTestTypeText(controller, client, @"fangan");
                NSCAssert(selectWord(controller, client, @"反感", NO), @"反感 selectable");
            }
            NSString *first = firstOf(controller, client, @"fangan");
            NSCAssert([first isEqualToString:@"反感"], @"反感 first after three picks, got %@", first);
            NSDictionary *entries = savedEntries(profile);
            NSCAssert([keysWithPrefix(entries, @"fangan") isEqual:@[@"fangan|3,3"]] &&
                      [entries[@"fangan|3,3"][@"text"] isEqualToString:@"反感"], @"Keyed by input + segmentation: %@", entries);

            // 学习暂停：选了也不写。
            NSCAssert([firstOf(controller, client, @"zhegejingdia") isEqualToString:@"这个景点"], @"Fixture: #67 first");
            setLearning(NO);
            QTTestTypeText(controller, client, @"zhegejingdia");
            NSCAssert(selectWord(controller, client, @"这个境地啊", NO), @"这个境地啊 selectable (paused)");
            setLearning(YES);
            NSCAssert(!keysWithPrefix(savedEntries(profile), @"zhegejingdia").count, @"Paused learning writes nothing");
            // 安全输入：选了也不写。
            QTTestSecureInput = YES;
            QTTestTypeText(controller, client, @"tonghuaho");
            NSCAssert(selectWord(controller, client, @"通话和哦", NO), @"通话和哦 selectable (secure input)");
            QTTestSecureInput = NO;
            NSCAssert(!keysWithPrefix(savedEntries(profile), @"tonghuaho").count, @"Secure input writes nothing");
        } else {
            setLearning(YES);
            NSDictionary *entries = savedEntries(profile);
            NSCAssert([entries[@"fangan|3,3"][@"text"] isEqualToString:@"反感"], @"Persisted pattern record: %@", entries);
            NSString *first = firstOf(controller, client, @"fangan");
            NSCAssert([first isEqualToString:@"反感"], @"反感 still first in a new process, got %@", first);
            // 被推翻就降级：改选方案，反感退回；同一串输入只留一条记录。
            QTTestTypeText(controller, client, @"fangan");
            NSCAssert(selectWord(controller, client, @"方案", YES), @"方案 selectable");
            first = firstOf(controller, client, @"fangan");
            NSCAssert([first isEqualToString:@"方案"], @"方案 first after overriding, got %@", first);
            entries = savedEntries(profile);
            NSCAssert([keysWithPrefix(entries, @"fangan") isEqual:@[@"fangan|4,2"]] &&
                      [entries[@"fangan|4,2"][@"text"] isEqualToString:@"方案"], @"Override replaces the record: %@", entries);
            // 「移除这个词的学习记录」照旧能删带切分的记录。
            [engine forgetRecentText:@"方案" input:@"fangan"];
            NSCAssert(!keysWithPrefix(savedEntries(profile), @"fangan").count, @"Forget removes the pattern record");
        }
        [controller deactivateServer:client];
        [engine stop];
        printf("PASS: #66 recent choice keyed by input + segmentation, paused / secure input not written, persistence and override (%s)\n", argv[3]);
    }
    return 0;
}
