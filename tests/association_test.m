// #65 上屏后联想：真控制器 + 真 librime + 真 lua（模拟 IMK、模拟面板）。交互规则逐条回归：
// 联想态怎么显示，数字键 / 空格 / 回车 / Esc / 继续打字母 / 标点 / 鼠标各发生什么，
// 设置开关、暂停学习、安全输入、终端 App 下不学不出。
#define QT_NO_LEARNING_TEST_MAIN
#import "controller_learning_test.m"
#undef QT_NO_LEARNING_TEST_MAIN

static Boolean QTTestSecure;
static Boolean QTTestSecureEnabled(void) { return QTTestSecure; }

static void setPreference(NSString *key, id value) {
    NSError *error;
    NSCAssert([QTPreferences.sharedPreferences applyValues:@{key: value} error:&error], @"%@", error);
}
static void key(QTInputController *controller, QTClient *client, NSString *text, unsigned short code) {
    sendKey(controller, client, text, code, 0);
}
static void space(QTInputController *c, QTClient *k) { key(c, k, @" ", kVK_Space); }
static void punct(QTInputController *c, QTClient *k) { key(c, k, @",", kVK_ANSI_Comma); }
// 打拼音、空格选第一个，断言上屏的就是 word。
static void commitWord(QTInputController *c, QTClient *k, NSString *pinyin, NSString *word) {
    QTTestTypeText(c, k, pinyin);
    NSUInteger start = k.committed.length;
    NSCAssert(selectWord(c, k, word, NO), @"%@ selectable for %@", word, pinyin);
    NSCAssert([[k.committed substringFromIndex:start] isEqualToString:word], @"Committed %@, got %@", word, [k.committed substringFromIndex:start]);
}
static NSArray<NSString *> *shown(QTInputController *c, QTClient *k) {
    if (!QTTestPanel.visible || !QTTestPanel.hidesHighlight) return @[];
    NSMutableArray *words = [NSMutableArray array];
    for (NSAttributedString *item in [c candidates:k]) [words addObject:QTOriginalCandidate(item)];
    return words;
}
// 训练两次「谢谢 / 你」，中间用标点断开。
static void train(QTInputController *c, QTClient *k) {
    for (NSUInteger i = 0; i < 2; ++i) {
        commitWord(c, k, @"xiexie", @"谢谢");
        commitWord(c, k, @"ni", @"你");
        punct(c, k);
    }
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        NSCAssert(argc == 3, @"Usage shared-dir disposable-profile");
        NSError *error;
        QTRimeEngine *engine = QTRimeEngine.sharedEngine;
        NSCAssert([engine startWithSharedDirectory:@(argv[1]) userDirectory:@(argv[2]) error:&error], @"%@", error);
        QTSecureInputEnabled = QTTestSecureEnabled;
        [QTGlossary setSharedGlossary:[[QTGlossary alloc] initWithEntries:@{}]];
        QTClient *client = [QTClient new];
        QTInputController *controller = [[QTInputController alloc] initWithServer:nil delegate:nil client:client];
        [controller activateServer:client];

        // 0. 默认关：打多少次都不联想，也不写数据（#76 个人词序也关掉时；开着时只记词序，见 word_order_test.m）。
        QTWordOrderEnabled = NO;
        NSCAssert(![QTPreferences.sharedPreferences.snapshot[QTPreferenceAssociationEnabled] boolValue], @"Association is off by default");
        train(controller, client);
        commitWord(controller, client, @"xiexie", @"谢谢");
        NSCAssert(shown(controller, client).count == 0, @"Off by default: no association");
        NSString *dataPath = [@(argv[2]) stringByAppendingPathComponent:@"quiet_association.txt"];
        NSDictionary *attributes = [NSFileManager.defaultManager attributesOfItemAtPath:dataPath error:NULL];
        NSCAssert([attributes[NSFilePosixPermissions] unsignedShortValue] == 0600, @"Data file prepared with 0600");
        NSCAssert([attributes[NSFileSize] unsignedLongLongValue] == 0, @"Nothing learned while off");
        punct(controller, client);
        QTWordOrderEnabled = YES;

        // 1. 打开：同一上文后面打过 2 次才联想；第 1 次不弹。
        setPreference(QTPreferenceAssociationEnabled, @YES);
        commitWord(controller, client, @"xiexie", @"谢谢");
        NSCAssert(shown(controller, client).count == 0, @"No history yet");
        commitWord(controller, client, @"ni", @"你");
        punct(controller, client);
        commitWord(controller, client, @"xiexie", @"谢谢");
        NSCAssert(shown(controller, client).count == 0, @"One occurrence is below the threshold");
        commitWord(controller, client, @"ni", @"你");
        punct(controller, client);
        commitWord(controller, client, @"xiexie", @"谢谢");
        NSArray *list = shown(controller, client);
        NSCAssert(list.count && [list[0] isEqualToString:@"你"], @"Two occurrences: 你 first, got %@", list);
        NSCAssert(QTTestPanel.hidesHighlight && QTTestPanel.hidesNumbers && [QTTestPanel.preedit isEqualToString:@"联想 · Tab 选择"] &&
                  !QTTestPanel.hasNextPage, @"Association state: no highlight, no numbers, row says 联想 · Tab 选择, got %@", QTTestPanel.preedit);
        NSCAssert(client.marked.length == 0, @"Association state has no marked text");

        // 2. 空格：不上屏联想词，收起联想，空格照常交给 App。
        NSUInteger before = client.committed.length;
        BOOL handled = sendKey(controller, client, @" ", kVK_Space, 0);
        NSCAssert(![[client.committed substringFromIndex:before] containsString:@"你"], @"Space never commits an association");
        NSCAssert(!QTTestPanel.visible && !handled, @"Space dismisses and reaches the app (handled=%d)", handled);

        // 3. 回车：同样不上屏联想词。
        commitWord(controller, client, @"xiexie", @"谢谢");
        NSCAssert(shown(controller, client).count, @"Association again");
        before = client.committed.length;
        sendKey(controller, client, @"\r", kVK_Return, 0);
        NSCAssert(![[client.committed substringFromIndex:before] containsString:@"你"] && !QTTestPanel.visible,
                  @"Return never commits an association");

        // 4. Esc（用户 11-30 定）：收起联想，同时照常交给 App（按一次就能关对话框），什么也不上屏。
        commitWord(controller, client, @"xiexie", @"谢谢");
        before = client.committed.length;
        NSCAssert(!sendKey(controller, client, @"\x1b", kVK_Escape, 0), @"Esc reaches the app in association state");
        NSCAssert(client.committed.length == before && !QTTestPanel.visible, @"Esc hides and commits nothing");

        // 5. 继续打字母：联想收起，无缝进入正常输入（拼音行和候选都是这个字母的）。
        commitWord(controller, client, @"xiexie", @"谢谢");
        NSCAssert(shown(controller, client).count, @"Association shown before typing");
        QTTestTypeText(controller, client, @"hao");
        NSCAssert([client.marked isEqualToString:@"hao"] && !QTTestPanel.hidesHighlight && QTTestPanel.visible,
                  @"Letters start a composition, got marked %@", client.marked);
        NSCAssert([QTOriginalCandidate([controller candidates:client][0]) isEqualToString:@"好"], @"Normal candidates for hao");
        space(controller, client);
        punct(controller, client);

        // 6. 数字键（用户 11-30 定）：不选联想词，收起联想，数字照常交给 App（买了 → 3 打出 3）。
        commitWord(controller, client, @"xiexie", @"谢谢");
        NSCAssert(shown(controller, client).count, @"Association before digit");
        before = client.committed.length;
        BOOL digitHandled = sendKey(controller, client, @"1", kVK_ANSI_1, 0);
        NSString *afterDigit = [client.committed substringFromIndex:before];
        NSCAssert(![afterDigit containsString:@"你"] && !QTTestPanel.visible, @"Digit never picks an association, got %@", afterDigit);
        NSCAssert(!digitHandled || [afterDigit isEqualToString:@"1"], @"Digit reaches the app as 1 (handled=%d, %@)", digitHandled, afterDigit);
        punct(controller, client);

        // 7. Tab 进入选择：画高亮、显示编号、提示变；数字键选第 N 个，接着联想（回到未选择状态）。
        commitWord(controller, client, @"xiexie", @"谢谢");
        before = client.committed.length;
        NSCAssert(sendKey(controller, client, @"\t", kVK_Tab, 0), @"Tab consumed in association state");
        NSCAssert(QTTestPanel.visible && !QTTestPanel.hidesHighlight && !QTTestPanel.hidesNumbers &&
                  [QTTestPanel.preedit hasPrefix:@"联想 · 数字键"] && client.committed.length == before,
                  @"Tab enters selection without committing, row %@", QTTestPanel.preedit);
        NSCAssert(sendKey(controller, client, @"1", kVK_ANSI_1, 0), @"Digit selects after Tab");
        NSCAssert([[client.committed substringFromIndex:before] isEqualToString:@"你"], @"Tab then 1 commits 你, got %@",
                  [client.committed substringFromIndex:before]);
        NSCAssert(!QTTestPanel.visible || QTTestPanel.hidesHighlight, @"After a pick the next association starts unselected");
        punct(controller, client);
        // Tab 后空格选高亮的（第 1 个）；→ 移动后回车选第 2 个。
        commitWord(controller, client, @"xiexie", @"谢谢");
        before = client.committed.length;
        sendKey(controller, client, @"\t", kVK_Tab, 0);
        NSCAssert(sendKey(controller, client, @" ", kVK_Space, 0), @"Space selects after Tab");
        NSCAssert([[client.committed substringFromIndex:before] isEqualToString:@"你"], @"Tab then Space commits 你");
        punct(controller, client);
        commitWord(controller, client, @"xiexie", @"谢谢");
        NSArray *two = shown(controller, client);
        NSCAssert(two.count >= 2, @"At least two associations: %@", two);
        before = client.committed.length;
        sendKey(controller, client, @"\t", kVK_Tab, 0);
        sendKey(controller, client, @"", kVK_RightArrow, 0);
        NSCAssert(sendKey(controller, client, @"\r", kVK_Return, 0), @"Return selects after Tab");
        NSCAssert([[client.committed substringFromIndex:before] isEqualToString:two[1]], @"→ then Return commits %@, got %@",
                  two[1], [client.committed substringFromIndex:before]);
        punct(controller, client);
        // Tab 后 Esc：退出联想（吃掉），什么也不上屏。
        commitWord(controller, client, @"xiexie", @"谢谢");
        before = client.committed.length;
        sendKey(controller, client, @"\t", kVK_Tab, 0);
        NSCAssert(sendKey(controller, client, @"\x1b", kVK_Escape, 0) && !QTTestPanel.visible && client.committed.length == before,
                  @"Esc leaves selection");
        // Tab 后继续打字母：退出联想，无缝打拼音。
        commitWord(controller, client, @"xiexie", @"谢谢");
        sendKey(controller, client, @"\t", kVK_Tab, 0);
        QTTestTypeText(controller, client, @"hao");
        NSCAssert([client.marked isEqualToString:@"hao"] && !QTTestPanel.hidesHighlight, @"Letters after Tab start pinyin");
        QTTestCancel(controller, client);
        punct(controller, client);

        // 7b. 鼠标点联想词（不用先按 Tab）。
        commitWord(controller, client, @"xiexie", @"谢谢");
        before = client.committed.length;
        QTTestPanel.selectionHandler(0);
        NSCAssert([[client.committed substringFromIndex:before] isEqualToString:@"你"], @"Click commits the association");
        punct(controller, client);

        // 8. 标点：收起联想，标点照常上屏；标点之后不联想。
        commitWord(controller, client, @"xiexie", @"谢谢");
        before = client.committed.length;
        punct(controller, client);
        NSCAssert(!QTTestPanel.visible && [[client.committed substringFromIndex:before] isEqualToString:@"，"], @"Comma dismisses and types ，");

        // 9. 数字、英文后不联想：上屏 abc（回车原样）后没有联想。
        QTTestTypeText(controller, client, @"xiexie");
        sendKey(controller, client, @"\r", kVK_Return, 0);
        NSCAssert(shown(controller, client).count == 0, @"No association after raw letters");

        // 10. 安全输入（密码框）：不出、不学。
        QTTestSecure = YES;
        unsigned long long size = [[NSFileManager.defaultManager attributesOfItemAtPath:dataPath error:NULL][NSFileSize] unsignedLongLongValue];
        commitWord(controller, client, @"xiexie", @"谢谢");
        NSCAssert(shown(controller, client).count == 0, @"Secure input: no association");
        commitWord(controller, client, @"shijie", @"世界");
        punct(controller, client);
        NSCAssert([[NSFileManager.defaultManager attributesOfItemAtPath:dataPath error:NULL][NSFileSize] unsignedLongLongValue] == size,
                  @"Secure input: nothing learned");
        QTTestSecure = NO;

        // 11. 暂停学习：不出、不学。
        setPreference(QTPreferenceLearningEnabled, @NO);
        commitWord(controller, client, @"xiexie", @"谢谢");
        NSCAssert(shown(controller, client).count == 0, @"Learning paused: no association");
        commitWord(controller, client, @"shijie", @"世界");
        punct(controller, client);
        NSCAssert([[NSFileManager.defaultManager attributesOfItemAtPath:dataPath error:NULL][NSFileSize] unsignedLongLongValue] == size,
                  @"Learning paused: nothing learned");
        setPreference(QTPreferenceLearningEnabled, @YES);

        // 12. 终端类 App：不出。
        [controller setValue:@"com.apple.Terminal" forKey:@"applicationID"];
        commitWord(controller, client, @"xiexie", @"谢谢");
        NSCAssert(shown(controller, client).count == 0, @"Terminal: no association");
        punct(controller, client);
        [controller setValue:nil forKey:@"applicationID"];

        // 13. 设置关掉：立刻不出。
        commitWord(controller, client, @"xiexie", @"谢谢");
        NSCAssert(shown(controller, client).count, @"Back on");
        punct(controller, client);
        setPreference(QTPreferenceAssociationEnabled, @NO);
        commitWord(controller, client, @"xiexie", @"谢谢");
        NSCAssert(shown(controller, client).count == 0, @"Turned off: no association");
        punct(controller, client);
        setPreference(QTPreferenceAssociationEnabled, @YES);

        // 14. 点鼠标（光标可能挪走）：收起并断开上文；之后打的词不和前面连。
        commitWord(controller, client, @"xiexie", @"谢谢");
        NSEvent *click = [NSEvent mouseEventWithType:NSEventTypeLeftMouseDown location:NSMakePoint(12, 12)
            modifierFlags:0 timestamp:0 windowNumber:0 context:nil eventNumber:1 clickCount:1 pressure:1];
        [controller handleEvent:click client:client];
        NSCAssert(!QTTestPanel.visible, @"Click dismisses");

        // 15. 不动坏：nihaom 末尾简拼、普通选词照旧。
        QTTestTypeText(controller, client, @"nihaom");
        NSCAssert([QTOriginalCandidate([controller candidates:client][0]) isEqualToString:@"你好吗"], @"nihaom still 你好吗");
        QTTestCancel(controller, client);
        puts("PASS: #65 association interaction: off by default, 2-occurrence threshold, no highlight + 联想 row, "
             "Space/Return/digits never commit and reach the app, Esc hides and reaches the app, letters start pinyin, "
             "Tab enters selection (digit / Space / → Return pick, Esc leaves, letters type), click picks, "
             "punctuation/raw letters break, secure input/paused/terminal/off neither show nor learn, click dismisses");
    }
    return 0;
}
