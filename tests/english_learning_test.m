// #45 英文联想：QTEnglishMemory 记录规则 + 真控制器 / 真 librime 端到端（模拟 IMK）。
#define QT_NO_LEARNING_TEST_MAIN
#import "controller_learning_test.m"
#undef QT_NO_LEARNING_TEST_MAIN

static NSString *candidateAt(QTInputController *controller, QTClient *client, NSUInteger index) {
    NSArray *candidates = [controller candidates:client];
    return index < candidates.count ? QTOriginalCandidate(candidates[index]) : @"";
}

static void memoryContract(NSString *directory) {
    NSString *path = [directory stringByAppendingPathComponent:@"english-memory.json"];
    QTEnglishMemory *memory = [[QTEnglishMemory alloc] initWithPath:path];
    NSCAssert([QTEnglishMemory isEnglishWord:@"agent"] && [QTEnglishMemory isEnglishWord:@"GitHub"] &&
              [QTEnglishMemory isEnglishWord:@"C++"] && [QTEnglishMemory isEnglishWord:@"Claude Code"], @"English words");
    NSCAssert(![QTEnglishMemory isEnglishWord:@"a"] && ![QTEnglishMemory isEnglishWord:@"爱国"] &&
              ![QTEnglishMemory isEnglishWord:@"1password"] && ![QTEnglishMemory isEnglishWord:@"a  b"] &&
              ![QTEnglishMemory isEnglishWord:@"我用Obsidian"], @"Not English words");
    NSCAssert([memory recordWord:@"agent" input:@"agent" raw:NO], @"Candidate word recorded");
    NSCAssert(![memory.serialized containsString:@"agent"], @"One choice is not enough: %@", memory.serialized);
    [memory recordWord:@"agent" input:@"agen" raw:NO];
    NSCAssert([memory.serialized containsString:@"W\tagent\tagent\t2\t0\n"], @"Two choices are eligible: %@", memory.serialized);
    // 前缀连选：2 次才进 S 行；选了别的清零。
    [memory recordWord:@"agent" input:@"ag" raw:NO];
    NSCAssert(![memory.serialized containsString:@"S\t"], @"Streak 1 is not a lead");
    [memory recordWord:@"agent" input:@"ag" raw:NO];
    NSCAssert([memory.serialized containsString:@"S\tag\tagent\t2\n"], @"Streak 2 leads: %@", memory.serialized);
    [memory clearStreakForInput:@"ag"];
    NSCAssert(![memory.serialized containsString:@"S\t"], @"Another choice resets the streak");
    [memory recordWord:@"agent" input:@"ag" raw:NO];
    [memory recordWord:@"agenda" input:@"ag" raw:NO];
    [memory recordWord:@"agent" input:@"ag" raw:NO];
    NSCAssert(![memory.serialized containsString:@"S\t"], @"Streak counts consecutive choices of the same word only");
    // 原样上屏：必须就是打的字母。
    NSCAssert(![memory recordWord:@"quiettype" input:@"quiet" raw:YES], @"Raw text must equal typed letters");
    NSCAssert([memory recordWord:@"quiettype" input:@"quiettype" raw:YES], @"Raw letters recorded");
    NSCAssert([memory recordWord:@"quiettype" input:@"quiettype" raw:YES], @"Raw letters recorded twice");
    NSCAssert([memory.serialized containsString:@"W\tquiettype\tquiettype\t2\t1\n"], @"Raw flag kept: %@", memory.serialized);
    // 大小写按原样，键用小写。
    [memory recordWord:@"GitHub" input:@"github" raw:NO]; [memory recordWord:@"GitHub" input:@"gith" raw:NO];
    NSCAssert([memory.serialized containsString:@"W\tgithub\tGitHub\t2\t0\n"], @"Case kept: %@", memory.serialized);
    // 持久化、权限 0600、不含 App 或前后文。
    QTEnglishMemory *reloaded = [[QTEnglishMemory alloc] initWithPath:path];
    NSCAssert([reloaded.serialized isEqualToString:memory.serialized], @"Persisted:\n%@\n%@", reloaded.serialized, memory.serialized);
    NSDictionary *attributes = [NSFileManager.defaultManager attributesOfItemAtPath:path error:NULL];
    NSCAssert([attributes[NSFilePosixPermissions] unsignedShortValue] == 0600, @"0600");
    // 180 天过期；最多 1000 个词。
    __block NSTimeInterval now = NSDate.date.timeIntervalSince1970 + 181 * 24 * 3600;
    reloaded.clock = ^NSTimeInterval { return now; };
    [reloaded recordWord:@"fresh" input:@"fresh" raw:NO];
    NSCAssert(![reloaded.serialized containsString:@"agent"], @"180-day expiry");
    for (NSUInteger i = 0; i < 1005; ++i) {
        now += 1;
        NSString *word = [NSString stringWithFormat:@"w%c%c%c", (char)('a' + i % 26), (char)('a' + i / 26 % 26), (char)('a' + i / 676)];
        [reloaded recordWord:word input:word raw:NO]; [reloaded recordWord:word input:word raw:NO];
    }
    NSUInteger lines = [reloaded.serialized componentsSeparatedByString:@"\nW\t"].count;
    NSCAssert(lines <= 1000, @"Capacity 1000, got %lu", (unsigned long)lines);
    [reloaded removeWord:@"wzzb"];
    puts("PASS: #45 English memory: eligibility after 2 choices, prefix streak 2 / reset, raw letters, case, persistence 0600, 180-day expiry, capacity");
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        NSCAssert(argc == 3, @"Usage shared-dir disposable-profile");
        NSError *error;
        QTRimeEngine *engine = QTRimeEngine.sharedEngine;
        NSCAssert([engine startWithSharedDirectory:@(argv[1]) userDirectory:@(argv[2]) error:&error], @"%@", error);
        memoryContract(@(argv[2]));
        [QTGlossary setSharedGlossary:[[QTGlossary alloc] initWithEntries:@{}]];
        QTClient *client = [QTClient new];
        QTInputController *controller = [[QTInputController alloc] initWithServer:nil delegate:nil client:client];
        [controller activateServer:client];

        QTTestTypeText(controller, client, @"ag");
        NSString *nativeFirst = candidateAt(controller, client, 0);
        NSCAssert(![candidateAt(controller, client, 1) isEqualToString:@"agent"], @"Fixture: agent is not second before learning");
        QTTestCancel(controller, client);
        // 选 agent 2 次（打全了选）。
        for (NSUInteger i = 0; i < 2; ++i) {
            QTTestTypeText(controller, client, @"agent");
            NSCAssert(selectWord(controller, client, @"agent", NO), @"agent selectable");
        }
        QTTestTypeText(controller, client, @"ag");
        // #48：选了 2 次还不够 3 次，排在 ag 的常用词（爱国、昂贵、阿哥）后面，仍在首屏前 5。
        NSUInteger twice = NSNotFound;
        for (NSUInteger i = 0; i < 5; ++i) if ([candidateAt(controller, client, i) isEqualToString:@"agent"]) twice = i;
        NSCAssert([candidateAt(controller, client, 0) isEqualToString:nativeFirst] && twice != NSNotFound && twice >= 2,
                  @"After 2 choices agent follows the common words under ag, got %@ / %@ at %lu",
                  candidateAt(controller, client, 0), candidateAt(controller, client, 1), (unsigned long)twice);
        // 在 ag 下选它（第 3 次）：不写最近选择，进第 2 位。
        NSUInteger start = client.committed.length;
        NSCAssert(selectWord(controller, client, @"agent", YES), @"agent selectable under ag");
        NSCAssert([[client.committed substringFromIndex:start] isEqualToString:@"agent"], @"Committed agent");
        QTTestTypeText(controller, client, @"ag");
        NSCAssert([candidateAt(controller, client, 1) isEqualToString:@"agent"], @"One prefix choice keeps it second, got %@ first",
                  candidateAt(controller, client, 0));
        // 同一前缀连选第 2 次：之后排第 1。
        NSCAssert(selectWord(controller, client, @"agent", YES), @"agent selectable under ag again");
        QTTestTypeText(controller, client, @"ag");
        NSCAssert([candidateAt(controller, client, 0) isEqualToString:@"agent"], @"Two prefix choices in a row lead, got %@",
                  candidateAt(controller, client, 0));
        // 选别的（第 2 位的中文）：退回第 2。
        NSString *other = candidateAt(controller, client, 1);
        NSCAssert(selectWord(controller, client, other, YES), @"Other candidate selectable");
        QTTestTypeText(controller, client, @"ag");
        NSCAssert([candidateAt(controller, client, 1) isEqualToString:@"agent"], @"A different choice returns agent to second, got %@ / %@",
                  candidateAt(controller, client, 0), candidateAt(controller, client, 1));
        QTTestCancel(controller, client);

        // GitHub：大小写保持。
        for (NSUInteger i = 0; i < 2; ++i) {
            QTTestTypeText(controller, client, @"github");
            NSCAssert(selectWord(controller, client, @"GitHub", NO), @"GitHub selectable");
        }
        QTTestTypeText(controller, client, @"gi");
        NSCAssert([candidateAt(controller, client, 1) isEqualToString:@"GitHub"], @"GitHub second with its case, got %@",
                  candidateAt(controller, client, 1));
        QTTestCancel(controller, client);

        // 回车原样上屏 2 次之后联想；终端类 App 里不记。
        for (NSUInteger i = 0; i < 2; ++i) {
            QTTestTypeText(controller, client, @"zqxtype");
            start = client.committed.length;
            sendKey(controller, client, @"\r", kVK_Return, 0);
            NSCAssert([[client.committed substringFromIndex:start] isEqualToString:@"zqxtype"], @"Return commits letters as typed");
        }
        QTTestTypeText(controller, client, @"zq");
        NSCAssert(hasWord(controller, client, @"zqxtype"), @"Raw letters suggested after 2 commits");
        QTTestCancel(controller, client);
        [controller setValue:@"com.apple.Terminal" forKey:@"applicationID"];
        for (NSUInteger i = 0; i < 2; ++i) {
            QTTestTypeText(controller, client, @"zqvword");
            sendKey(controller, client, @"\r", kVK_Return, 0);
        }
        QTTestTypeText(controller, client, @"zq");
        NSCAssert(!hasWord(controller, client, @"zqvword"), @"Terminal raw letters are not recorded");
        QTTestCancel(controller, client);
        [controller setValue:nil forKey:@"applicationID"];

        // Shift 英文模式下打的不经过输入法组词，不学（字母直接交给 App）。
        sendKey(controller, client, @" ", kVK_Space, NSEventModifierFlagShift);
        NSCAssert(!sendKey(controller, client, @"x", kVK_ANSI_X, 0), @"English mode passes letters to the app");
        sendKey(controller, client, @" ", kVK_Space, NSEventModifierFlagShift);

        // 暂停学习：不插、不记。
        QTPreferences *preferences = QTPreferences.sharedPreferences;
        NSMutableDictionary *values = [preferences.snapshot mutableCopy];
        values[QTPreferenceLearningEnabled] = @NO;
        NSCAssert([preferences applyValues:values error:&error], @"%@", error);
        [controller activateServer:client];
        QTTestTypeText(controller, client, @"ag");
        NSCAssert(![candidateAt(controller, client, 0) isEqualToString:@"agent"] && ![candidateAt(controller, client, 1) isEqualToString:@"agent"],
                  @"Paused learning hides English suggestions");
        QTTestCancel(controller, client);
        values[QTPreferenceLearningEnabled] = @YES;
        NSCAssert([preferences applyValues:values error:&error], @"%@", error);

        [controller deactivateServer:client];
        [engine stop];
        puts("PASS: #45 English suggestions end to end: agent after the common words after 2 choices (#48), second after 3, first after 2 prefix choices in a row, back to second after another choice; GitHub case kept; raw letters after 2 commits, not in terminals; paused learning");
    }
    return 0;
}
