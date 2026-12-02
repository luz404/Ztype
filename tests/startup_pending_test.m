// #35 引擎准备期间的按键缓冲：真实控制器 + 真实 librime，模拟 IMK。
// 用测试钩子让后台准备停在信号量上，逐键断言「引擎没好时」的行为，再放行引擎看重放结果。
// 不碰真实系统、不装输入法；不是图形验收测试。
#define main QTUnusedGeneralControllerTestMain
#import "controller_test.m"
#undef main

static NSString *QTShared;
static NSString *QTProfile;
static dispatch_semaphore_t QTGate;
static NSTimeInterval QTFakeNow = 1000;
static NSTimeInterval QTFakeClock(void) { return QTFakeNow; }

// 停掉引擎，重新开始后台准备，并让准备停在信号量上。
static void QTBeginPreparing(NSString *shared) {
    QTRimeEngine *engine = QTRimeEngine.sharedEngine;
    [engine stop];
    dispatch_semaphore_t gate = dispatch_semaphore_create(0);
    QTGate = gate;
    [QTRimeEngine setPreparationTestHook:^{ dispatch_semaphore_wait(gate, DISPATCH_TIME_FOREVER); }];
    [engine prepareWithSharedDirectory:shared userDirectory:QTProfile completion:nil];
    NSCAssert(engine.isPreparing && !engine.isReady, @"Engine is held in the preparing state");
}

// 放行后台准备，转主线程 runloop 直到引擎就绪或失败。
static void QTReleaseEngine(QTRimeEngineState expected) {
    dispatch_semaphore_signal(QTGate);
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:180];
    while (QTRimeEngine.sharedEngine.state == QTRimeEngineStatePreparing && deadline.timeIntervalSinceNow > 0)
        [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
    NSCAssert(QTRimeEngine.sharedEngine.state == expected, @"Engine reached state %ld, expected %ld",
              (long)QTRimeEngine.sharedEngine.state, (long)expected);
}

static BOOL QTKey(QTInputController *controller, QTClient *client, NSString *text, unsigned short code, NSEventModifierFlags flags) {
    return sendKey(controller, client, text, code, flags);
}

static void QTTypePending(QTInputController *controller, QTClient *client, NSString *text) {
    for (NSUInteger i = 0; i < text.length; ++i)
        NSCAssert(QTKey(controller, client, [text substringWithRange:NSMakeRange(i, 1)], kVK_ANSI_A, 0),
                  @"While preparing, pinyin letters are taken, not passed to the app");
}

static QTInputController *QTNewController(QTClient *client) {
    QTInputController *controller = [[QTInputController alloc] initWithServer:nil delegate:nil client:client];
    [controller activateServer:client];
    return controller;
}

// 引擎在时的参照结果。
static NSString *QTReference(NSString *input, NSString *key, unsigned short code) {
    QTClient *client = [QTClient new];
    QTInputController *controller = QTNewController(client);
    QTTestTypeText(controller, client, input);
    NSString *first = QTOriginalCandidate([controller candidates:client][0]);
    NSString *second = QTOriginalCandidate([controller candidates:client][1]);
    if (key) QTKey(controller, client, key, code, 0);
    NSString *result = key ? [client.committed copy] : first;
    if (key && [key isEqualToString:@"2"]) NSCAssert([result isEqualToString:second], @"Reference numeric selection");
    [controller deactivateServer:client];
    return result;
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        NSCAssert(argc == 3, @"Usage: startup-pending-test shared-dir disposable-profile");
        QTShared = @(argv[1]);
        QTProfile = @(argv[2]);
        NSError *error;
        QTRimeEngine *engine = QTRimeEngine.sharedEngine;
        // 先同步启动一次：部署好方案，取参照结果。
        NSCAssert([engine startWithSharedDirectory:QTShared userDirectory:QTProfile error:&error], @"%@", error);
        [QTGlossary setSharedGlossary:[[QTGlossary alloc] initWithEntries:@{}]];
        // 关掉学习，候选顺序不随参照里的选词变化，「先打再就绪」和「先就绪再打」才可比。
        [QTNewController([QTClient new]) deactivateServer:nil];
        NSCAssert(([QTPreferences.sharedPreferences applyValues:@{QTPreferenceLearningEnabled: @NO} error:&error]), @"%@", error);
        NSString *nihaoSpace = QTReference(@"nihao", @" ", kVK_Space);
        NSString *woFirst = QTReference(@"wo", nil, 0);
        NSString *shiSecond = QTReference(@"shi", @"2", kVK_ANSI_2);
        NSCAssert([nihaoSpace isEqualToString:@"你好"], @"Reference nihao + Space");

        // 1. 打 nihao：每个键都接住，显示成未上屏拼音，什么都不上屏；菜单第一行「正在准备…」。
        QTBeginPreparing(QTShared);
        QTClient *client = [QTClient new];
        QTInputController *controller = QTNewController(client);
        NSCAssert([[controller menu].itemArray.firstObject.title isEqualToString:@"正在准备…"], @"Menu shows the preparing line first");
        QTTypePending(controller, client, @"nihao");
        NSCAssert([client.marked isEqualToString:@"nihao"] && !client.committed.length && !QTTestPanel.visible,
                  @"Buffered pinyin is shown as marked text only (%@)", client.marked);
        QTReleaseEngine(QTRimeEngineStateReady);
        NSCAssert(![[controller menu].itemArray.firstObject.title isEqualToString:@"正在准备…"], @"Preparing line disappears once ready");
        NSCAssert(client.marked.length && [controller candidates:client].count && !client.committed.length,
                  @"After the engine is ready the buffered pinyin becomes a normal composition with candidates");
        NSCAssert([QTOriginalCandidate([controller candidates:client][0]) isEqualToString:nihaoSpace], @"nihao first candidate");
        QTKey(controller, client, @" ", kVK_Space, 0);
        NSCAssert([client.committed isEqualToString:nihaoSpace], @"Space then commits 你好");
        [controller deactivateServer:client];

        // 2. nihao + 空格 在就绪前打完：就绪后上屏和「先就绪再打」一样。
        QTBeginPreparing(QTShared);
        client = [QTClient new]; controller = QTNewController(client);
        QTTypePending(controller, client, @"nihao");
        NSCAssert(QTKey(controller, client, @" ", kVK_Space, 0), @"Space after buffered pinyin is buffered");
        NSCAssert(!client.committed.length, @"Nothing commits before the engine is ready");
        QTReleaseEngine(QTRimeEngineStateReady);
        NSCAssert([client.committed isEqualToString:nihaoSpace] && !client.marked.length,
                  @"Replay commits the same text as typing after ready (%@)", client.committed);
        NSCAssert(QTStartupSnapshot()[@"pending_keys"].integerValue == 6, @"Replay is measured (key count only)");
        [controller deactivateServer:client];

        // 3. 退格删最后一个；Esc 清空；只有字母时回车按字母上屏（不等引擎）。
        QTBeginPreparing(QTShared);
        client = [QTClient new]; controller = QTNewController(client);
        QTTypePending(controller, client, @"nihao");
        NSCAssert(QTKey(controller, client, @"", kVK_Delete, 0) && [client.marked isEqualToString:@"niha"], @"Backspace removes the last buffered key");
        NSCAssert(QTKey(controller, client, @"", kVK_Escape, 0) && !client.marked.length && !client.committed.length, @"Escape clears the buffer");
        QTTypePending(controller, client, @"nihao");
        NSCAssert(QTKey(controller, client, @"\r", kVK_Return, 0) && [client.committed isEqualToString:@"nihao"] && !client.marked.length,
                  @"Return with only letters commits them immediately");
        QTTypePending(controller, client, @"ab");
        NSCAssert(QTKey(controller, client, @"", kVK_Delete, 0) && QTKey(controller, client, @"", kVK_Delete, 0) && !client.marked.length,
                  @"Deleting every buffered key clears the marked text");
        QTReleaseEngine(QTRimeEngineStateReady);
        NSCAssert([client.committed isEqualToString:@"nihao"] && !client.marked.length, @"Nothing is replayed after Esc / Return / Backspace");
        [controller deactivateServer:client];

        // 4. wo + Shift+A：就绪后「我A」，大写字母不会跑到中文前面。
        QTBeginPreparing(QTShared);
        client = [QTClient new]; controller = QTNewController(client);
        QTTypePending(controller, client, @"wo");
        NSCAssert(QTKey(controller, client, @"A", kVK_ANSI_A, NSEventModifierFlagShift), @"Shift+letter after buffered pinyin is buffered");
        NSCAssert([client.marked isEqualToString:@"woA"] && !client.committed.length, @"Buffered capital is shown in order");
        QTReleaseEngine(QTRimeEngineStateReady);
        NSCAssert([client.committed isEqualToString:[woFirst stringByAppendingString:@"A"]] && !client.marked.length,
                  @"Replay keeps order: %@", client.committed);
        [controller deactivateServer:client];

        // 5. nihao + ⌘C：先按字母上屏，⌘C 交给 App。
        QTBeginPreparing(QTShared);
        client = [QTClient new]; controller = QTNewController(client);
        QTTypePending(controller, client, @"nihao");
        NSCAssert(!QTKey(controller, client, @"c", kVK_ANSI_C, NSEventModifierFlagCommand), @"Command shortcut passes through");
        NSCAssert([client.committed isEqualToString:@"nihao"] && !client.marked.length, @"Buffered letters commit before the shortcut");
        // 6. 缓冲为空：数字、空格照现状交给 App；标点不漏成英文（直接插入或等引擎出中文标点）。
        QTClient *fresh = [QTClient new];
        QTInputController *second = QTNewController(fresh);
        NSCAssert(!QTKey(second, fresh, @"1", kVK_ANSI_1, 0), @"A digit with an empty buffer reaches the app");
        NSCAssert(!QTKey(second, fresh, @" ", kVK_Space, 0), @"Space with an empty buffer reaches the app");
        NSCAssert(QTKey(second, fresh, @",", kVK_ANSI_Comma, 0), @"Punctuation never leaks to the app as English");
        NSUInteger before;
        // 7. 切走：按字母上屏。
        QTTypePending(controller, client, @"hao");
        before = client.committed.length;
        [controller deactivateServer:client];
        NSCAssert([[client.committed substringFromIndex:before] isEqualToString:@"hao"] && !client.marked.length,
                  @"Focus loss commits the buffer as typed");
        [controller activateServer:client];
        QTReleaseEngine(QTRimeEngineStateReady);
        NSCAssert([[client.committed substringFromIndex:before] isEqualToString:@"hao"], @"Nothing is replayed after focus loss");
        NSCAssert([fresh.committed isEqualToString:@"，"] && !fresh.marked.length, @"Punctuation ends up Chinese (%@)", fresh.committed);
        [controller deactivateServer:client];
        [second deactivateServer:fresh];

        // 8. 数字、标点进缓冲后按原规则重放：shi + 2 选第二个，nihao + , 出「你好，」。
        QTBeginPreparing(QTShared);
        client = [QTClient new]; controller = QTNewController(client);
        QTTypePending(controller, client, @"shi");
        NSCAssert(QTKey(controller, client, @"2", kVK_ANSI_2, 0), @"Digit after buffered pinyin is buffered");
        QTTypePending(controller, client, @"nihao");
        NSCAssert(QTKey(controller, client, @",", kVK_ANSI_Comma, 0), @"Punctuation after buffered pinyin is buffered");
        NSCAssert([client.marked isEqualToString:@"shi2nihao,"], @"Buffered keys are displayed in order (%@)", client.marked);
        QTReleaseEngine(QTRimeEngineStateReady);
        NSString *expected = [NSString stringWithFormat:@"%@%@，", shiSecond, nihaoSpace];
        NSCAssert([client.committed isEqualToString:expected] && !client.marked.length,
                  @"Replay selects by number and inserts punctuation like live typing: %@ (expected %@)", client.committed, expected);
        [controller deactivateServer:client];

        // 9. 上限 64 个键：前 64 个按字母上屏，第 65 个重新开始缓冲。
        QTBeginPreparing(QTShared);
        client = [QTClient new]; controller = QTNewController(client);
        NSString *sixtyFour = [@"" stringByPaddingToLength:64 withString:@"a" startingAtIndex:0];
        QTTypePending(controller, client, sixtyFour);
        NSCAssert(!client.committed.length && client.marked.length == 64, @"64 keys stay buffered");
        QTTypePending(controller, client, @"b");
        NSCAssert([client.committed isEqualToString:sixtyFour] && [client.marked isEqualToString:@"b"],
                  @"The 65th key flushes the first 64 as typed and starts a new buffer");
        QTKey(controller, client, @"", kVK_Escape, 0);
        QTReleaseEngine(QTRimeEngineStateReady);
        [controller deactivateServer:client];

        // 10. 15 秒还没好：按字母上屏，之后按键照现状放行。
        QTPendingClock = QTFakeClock;
        QTBeginPreparing(QTShared);
        client = [QTClient new]; controller = QTNewController(client);
        QTFakeNow = 1000;
        QTTypePending(controller, client, @"ni");
        QTFakeNow = 1014.9;
        QTTypePending(controller, client, @"h");
        NSCAssert(!client.committed.length, @"Still buffering before 15 seconds");
        QTFakeNow = 1015.1;
        NSCAssert(!QTKey(controller, client, @"a", kVK_ANSI_A, 0), @"After the timeout keys pass through again");
        NSCAssert([client.committed isEqualToString:@"nih"] && !client.marked.length, @"Timeout commits the buffer as typed");
        [controller pendingTimeoutFired];
        NSCAssert(!QTKey(controller, client, @"b", kVK_ANSI_A, 0), @"Buffering stays off until the engine is ready");
        QTReleaseEngine(QTRimeEngineStateReady);
        NSCAssert(QTKey(controller, client, @"n", kVK_ANSI_N, 0) && [controller candidates:client].count, @"Normal input after ready");
        QTTestCancel(controller, client);
        [controller deactivateServer:client];
        QTPendingClock = QTSystemUptime;

        // 11. 引擎准备失败：缓冲按字母上屏，不退出，之后按键放行。
        QTBeginPreparing([QTProfile stringByAppendingPathComponent:@"missing-shared-data"]);
        client = [QTClient new]; controller = QTNewController(client);
        QTTypePending(controller, client, @"ni");
        QTReleaseEngine(QTRimeEngineStateFailed);
        NSCAssert([client.committed isEqualToString:@"ni"] && !client.marked.length, @"Failure commits the buffer as typed");
        NSCAssert(!QTKey(controller, client, @"a", kVK_ANSI_A, 0), @"After failure letters pass through");
        NSCAssert(![[controller menu].itemArray.firstObject.title isEqualToString:@"正在准备…"], @"No preparing line after failure");
        [controller deactivateServer:client];

        // 12. 就绪后同步启动的现有路径不受影响；stop 等后台准备结束。
        QTBeginPreparing(QTShared);
        dispatch_semaphore_signal(QTGate);
        [engine stop];
        NSCAssert(engine.state == QTRimeEngineStateIdle && !engine.isReady, @"stop waits for background preparation and discards it");
        [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.2]];
        NSCAssert(engine.state == QTRimeEngineStateIdle && !engine.isReady, @"A stale completion never marks a stopped engine ready");
        [QTRimeEngine setPreparationTestHook:nil];
        NSCAssert([engine startWithSharedDirectory:QTShared userDirectory:QTProfile error:&error], @"%@", error);
        NSCAssert(QTStartupSnapshot()[@"maintenance_needed"].integerValue == 0, @"Unchanged version skips Rime maintenance");
        [engine stop];
        printf("PASS: #35 keys typed while the engine prepares are buffered, shown as marked pinyin and replayed in order; "
               "Backspace/Esc/Return, Shift+letter, Command, focus loss, 64-key limit, 15 s timeout and failure fall back to typed letters\n");
    }
    return 0;
}
