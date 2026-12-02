// #76 个人词序 + #77 光标前上文：真控制器 + 真 librime + 真 lua（模拟 IMK、模拟面板）。
// #77：空组合打第一个拼音字母时读光标前的文字当上文（会话属性 quiet_neural_context），截到 64 个字、不切断代理对；
//      安全输入、终端类 App、读不到的 App 不读（退回本次打过的字）；输入框的文字不写进任何文件。
// #76：联想关着、学习开着时 quiet_association=learn（只记词序、不出联想）+ quiet_word_order=on；暂停学习、安全输入、终端时 off；
//      学过的词序把整句提到第一；置顶规则、#57 纠错记忆照旧优先；nihaom 等不动坏；每键额外耗时 p95 ≤ 3ms（3 万对数据）。
#define QT_NO_LEARNING_TEST_MAIN
#import "controller_learning_test.m"
#undef QT_NO_LEARNING_TEST_MAIN
#include <time.h>

static Boolean QTTestSecure;
static Boolean QTTestSecureEnabled(void) { return QTTestSecure; }

// 读不到输入框的 App（不实现 selectedRange / attributedSubstringFromRange:）。
@interface QTOpaqueClient : QTClient
@end
@implementation QTOpaqueClient
- (BOOL)respondsToSelector:(SEL)selector {
    if (selector == @selector(selectedRange) || selector == @selector(attributedSubstringFromRange:)) return NO;
    return [super respondsToSelector:selector];
}
@end

static RimeSessionId sessionOf(QTInputController *c) { return (RimeSessionId)[[c valueForKey:@"session"] unsignedLongLongValue]; }
static NSString *property(QTInputController *c, const char *name) {
    char buffer[4096] = {0};
    QTRimeEngine.sharedEngine.api->get_property(sessionOf(c), name, buffer, sizeof(buffer));
    return @(buffer);
}
static void setPreference(NSString *key, id value) {
    NSError *error;
    NSCAssert([QTPreferences.sharedPreferences applyValues:@{key: value} error:&error], @"%@", error);
}
static void escape(QTInputController *c, QTClient *k) { QTTestCancel(c, k); }
static void punct(QTInputController *c, QTClient *k) { sendKey(c, k, @",", kVK_ANSI_Comma, 0); }
// 打第一个字母，看宿主给引擎的上文，再取消。
static NSString *contextAfterFirstKey(QTInputController *c, QTClient *k) {
    QTTestTypeText(c, k, @"q");
    NSString *value = property(c, "quiet_neural_context");
    escape(c, k);
    return value;
}
static NSString *first(QTInputController *c, QTClient *k, NSString *pinyin) {
    QTTestTypeText(c, k, pinyin);
    NSString *text = QTOriginalCandidate([c candidates:k][0]);
    escape(c, k);
    return text;
}
static void commitSentence(QTInputController *c, QTClient *k, NSString *pinyin, NSString *sentence) {
    QTTestTypeText(c, k, pinyin);
    NSUInteger start = k.committed.length;
    NSCAssert(selectWord(c, k, sentence, NO), @"%@ selectable for %@", sentence, pinyin);
    NSCAssert([[k.committed substringFromIndex:start] isEqualToString:sentence], @"Committed %@, got [%@] marked [%@]", sentence, k.committed, k.marked);
}
static BOOL profileContains(NSString *profile, NSString *needle) {
    for (NSString *name in [NSFileManager.defaultManager subpathsOfDirectoryAtPath:profile error:NULL]) {
        NSData *data = [NSData dataWithContentsOfFile:[profile stringByAppendingPathComponent:name]];
        if (data.length > 50 * 1024 * 1024) continue;
        if (data && [data rangeOfData:[needle dataUsingEncoding:NSUTF8StringEncoding] options:0 range:NSMakeRange(0, data.length)].location != NSNotFound)
            return YES;
    }
    return NO;
}
static double nowMs(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec * 1e3 + t.tv_nsec / 1e6; }

// 每键额外耗时：先写 3 万对词序数据（上限）再启动引擎，同一会话开 / 关对照，每句 3 次取最小；p95 ≤ 3ms。
static void latency(NSString *share, NSString *profile, NSString *inputsPath) {
    [NSFileManager.defaultManager createDirectoryAtPath:profile withIntermediateDirectories:YES attributes:nil error:NULL];
    NSString *dataPath = [profile stringByAppendingPathComponent:@"quiet_association.txt"];
    NSMutableString *bulk = [NSMutableString stringWithString:@"# quiet_association 1\n"];
    long day = (long)(time(NULL) / 86400);
    srand48(76);
    for (NSUInteger i = 0; i < 30000; ++i) {
        unichar a = 0x4E00 + (unichar)(drand48() * 20000), b = 0x4E00 + (unichar)(drand48() * 20000), c = 0x4E00 + (unichar)(drand48() * 20000);
        [bulk appendFormat:@"%@:%C%C\t%C\t%ld\t%ld\n", i % 3 ? @"u" : @"t", a, b, c, 1 + (long)(drand48() * 8), day - (long)(drand48() * 170)];
    }
    [bulk writeToFile:dataPath atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    NSError *error;
    NSCAssert([QTRimeEngine.sharedEngine startWithSharedDirectory:share userDirectory:profile error:&error], @"%@", error);
    QTSecureInputEnabled = QTTestSecureEnabled;
    [QTGlossary setSharedGlossary:[[QTGlossary alloc] initWithEntries:@{}]];
    QTClient *client = [QTClient new];
    QTInputController *controller = [[QTInputController alloc] initWithServer:nil delegate:nil client:client];
    [controller activateServer:client];
    // 先上屏一句，让数据载入（和输入法里一样只载一次）。
    commitSentence(controller, client, @"nibuyaotaiduojiale", @"你不要太多家了");
    punct(controller, client);
    NSArray<NSString *> *inputs = [[NSString stringWithContentsOfFile:inputsPath encoding:NSUTF8StringEncoding error:NULL]
        componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet];
    NSMutableArray<NSNumber *> *extra = [NSMutableArray array];
    for (NSString *input in inputs) {
        if (!input.length) continue;
        NSMutableArray<NSNumber *> *best[2] = {[NSMutableArray array], [NSMutableArray array]};
        for (int arm = 0; arm < 2; ++arm) {
            QTWordOrderEnabled = arm == 1;
            for (int round = 0; round < 3; ++round) {
                [controller activateServer:client];
                for (NSUInteger i = 0; i < input.length; ++i) {
                    double t0 = nowMs();
                    sendKey(controller, client, [input substringWithRange:NSMakeRange(i, 1)], kVK_ANSI_A, 0);
                    [controller candidates:client];
                    double ms = nowMs() - t0;
                    if (round == 0) [best[arm] addObject:@(ms)];
                    else if (ms < best[arm][i].doubleValue) best[arm][i] = @(ms);
                }
                escape(controller, client);
            }
        }
        for (NSUInteger i = 0; i < input.length; ++i) [extra addObject:@(best[1][i].doubleValue - best[0][i].doubleValue)];
    }
    QTWordOrderEnabled = YES;
    [extra sortUsingSelector:@selector(compare:)];
    double p95 = extra[MIN(extra.count - 1, (NSUInteger)ceil(0.95 * extra.count) - 1)].doubleValue;
    printf("word order per-key extra (30000 pairs): keys=%lu p50=%.3fms p95=%.3fms max=%.3fms\n", (unsigned long)extra.count,
           extra[extra.count / 2].doubleValue, p95, extra.lastObject.doubleValue);
    NSCAssert(p95 <= 3.0, @"Per-key extra p95 %.3f ms > 3 ms", p95);
    puts("PASS: #76 per-key extra p95 <= 3ms with 30000 pairs");
    // #77 读光标前文字（模拟客户端，进程内；真 App 里是两次 IMK 调用，只在组合开始的第一个字母上读一次）。
    QTClient *reader = [QTClient new];
    for (NSUInteger i = 0; i < 200; ++i) [reader.committed appendString:@"今天天气很好，"];
    NSMutableArray<NSNumber *> *reads = [NSMutableArray array];
    for (NSUInteger i = 0; i < 2000; ++i) {
        double t0 = nowMs();
        NSCAssert([QTPasteLearning textBeforeCursorInClient:reader limit:64].length == 64, @"read 64");
        [reads addObject:@(nowMs() - t0)];
    }
    [reads sortUsingSelector:@selector(compare:)];
    printf("cursor context read (mock client): p50=%.4fms p95=%.4fms\n", reads[1000].doubleValue, reads[1900].doubleValue);
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        NSCAssert(argc >= 3, @"Usage shared-dir disposable-profile [latency-inputs: one pinyin per line]");
        if (argc > 3) { latency(@(argv[1]), @(argv[2]), @(argv[3])); return 0; }
        NSError *error;
        NSString *profile = @(argv[2]);
        QTRimeEngine *engine = QTRimeEngine.sharedEngine;
        NSCAssert([engine startWithSharedDirectory:@(argv[1]) userDirectory:profile error:&error], @"%@", error);
        QTSecureInputEnabled = QTTestSecureEnabled;
        [QTGlossary setSharedGlossary:[[QTGlossary alloc] initWithEntries:@{}]];
        QTClient *client = [QTClient new];
        QTInputController *controller = [[QTInputController alloc] initWithServer:nil delegate:nil client:client];
        [controller activateServer:client];

        // ---------------------------------------------------------------- #77 光标前上文
        // 1. 输入框里本来就有的字（不是这次打的）：打第一个字母时读出来当上文。
        [client.committed setString:@"鹦鹉螺号今天下午我想"];
        NSCAssert([contextAfterFirstKey(controller, client) isEqualToString:@"鹦鹉螺号今天下午我想"], @"Reads text before the cursor");
        // 2. 长文：只留最后 64 个字。
        NSMutableString *longText = [NSMutableString string];
        for (NSUInteger i = 0; i < 20; ++i) [longText appendString:@"今天天气很好，"];
        [longText appendString:@"结尾"];
        [client.committed setString:longText];
        NSString *clipped = contextAfterFirstKey(controller, client);
        NSCAssert(clipped.length == 64 && [longText hasSuffix:clipped], @"Last 64 characters, got %lu", (unsigned long)clipped.length);
        // 3. 截断处是 Emoji（代理对）：不留半个。
        NSMutableString *emoji = [NSMutableString stringWithString:@"😀"];
        for (NSUInteger i = 0; i < 63; ++i) [emoji appendString:@"好"];
        [client.committed setString:emoji];
        NSString *noHalf = contextAfterFirstKey(controller, client);
        NSCAssert(noHalf.length == 63 && ![noHalf containsString:@"�"], @"No half surrogate: %@", noHalf);
        // 4. 打字中途不重读（只在组合开始时读一次）。
        [client.committed setString:@"开始"];
        QTTestTypeText(controller, client, @"q");
        [client.committed setString:@"开始又变了"];
        QTTestTypeText(controller, client, @"u");
        NSCAssert([property(controller, "quiet_neural_context") isEqualToString:@"开始"], @"Read once per composition");
        escape(controller, client);
        // 5. 安全输入（密码框）：不读；换输入框后上文是空的。
        QTTestSecure = YES;
        [controller activateServer:client];
        [client.committed setString:@"密码框前面的字"];
        NSCAssert([contextAfterFirstKey(controller, client) isEqualToString:@""], @"Secure input: not read");
        QTTestSecure = NO;
        // 6. 终端类 App：不读。
        [controller activateServer:client];
        [controller setValue:@"com.apple.Terminal" forKey:@"applicationID"];
        [client.committed setString:@"终端里的字"];
        NSCAssert([contextAfterFirstKey(controller, client) isEqualToString:@""], @"Terminal: not read");
        [controller setValue:nil forKey:@"applicationID"];
        // 7. 读不到的 App：退回本次在这个输入框打过的字。
        QTOpaqueClient *opaque = [QTOpaqueClient new];
        [opaque.committed setString:@"看不见的字"];
        QTInputController *opaqueController = [[QTInputController alloc] initWithServer:nil delegate:nil client:opaque];
        [opaqueController activateServer:opaque];
        commitSentence(opaqueController, opaque, @"nihao", @"你好");
        NSCAssert([contextAfterFirstKey(opaqueController, opaque) isEqualToString:@"你好"], @"Unreadable client falls back to typed text, got %@",
                  property(opaqueController, "quiet_neural_context"));
        [opaqueController deactivateServer:opaque];
        // 8. 点鼠标（光标可能挪走）以后重新读。
        [controller activateServer:client];
        [client.committed setString:@"第一段"];
        NSCAssert([contextAfterFirstKey(controller, client) isEqualToString:@"第一段"], @"First read");
        NSEvent *click = [NSEvent mouseEventWithType:NSEventTypeLeftMouseDown location:NSMakePoint(12, 12)
            modifierFlags:0 timestamp:0 windowNumber:0 context:nil eventNumber:1 clickCount:1 pressure:1];
        [controller handleEvent:click client:client];
        [client.committed setString:@"挪到别处"];
        NSCAssert([contextAfterFirstKey(controller, client) isEqualToString:@"挪到别处"], @"Re-read after a click");
        // 9. 联想开着时：输入框的字（鹦鹉螺号）只在内存里用，不写进任何文件。
        setPreference(QTPreferenceAssociationEnabled, @YES);
        [client.committed setString:@"鹦鹉螺号"];
        commitSentence(controller, client, @"qu", @"去");
        commitSentence(controller, client, @"kankan", @"看看");
        punct(controller, client);
        setPreference(QTPreferenceAssociationEnabled, @NO);
        NSCAssert(!profileContains(profile, @"鹦鹉") && !profileContains(profile, @"螺号") && !profileContains(profile, @"号去"),
                  @"Host text never reaches the profile");

        // ---------------------------------------------------------------- #76 个人词序
        // 10. 宿主属性：学习开着、联想关着 → learn + on；暂停学习 / 安全输入 / 终端 → off。
        [controller activateServer:client];
        [client.committed setString:@""];
        QTTestTypeText(controller, client, @"q");
        NSCAssert([property(controller, "quiet_association") isEqualToString:@"learn"] && [property(controller, "quiet_word_order") isEqualToString:@"on"],
                  @"Learning on, association off: learn + on, got %@ %@", property(controller, "quiet_association"), property(controller, "quiet_word_order"));
        escape(controller, client);
        setPreference(QTPreferenceLearningEnabled, @NO);
        QTTestTypeText(controller, client, @"q");
        NSCAssert([property(controller, "quiet_word_order") isEqualToString:@"off"], @"Paused learning: off");
        escape(controller, client);
        setPreference(QTPreferenceLearningEnabled, @YES);
        QTTestSecure = YES;
        QTTestTypeText(controller, client, @"q");
        NSCAssert([property(controller, "quiet_association") isEqualToString:@"off"] && [property(controller, "quiet_word_order") isEqualToString:@"off"], @"Secure input: off");
        escape(controller, client);
        QTTestSecure = NO;
        [controller setValue:@"com.apple.Terminal" forKey:@"applicationID"];
        QTTestTypeText(controller, client, @"q");
        NSCAssert([property(controller, "quiet_word_order") isEqualToString:@"off"], @"Terminal: off");
        escape(controller, client);
        [controller setValue:nil forKey:@"applicationID"];

        // 11. 学：上屏的整句拆成相邻的词记下（联想关着也记）；暂停学习时不记。
        NSString *dataPath = [profile stringByAppendingPathComponent:@"quiet_association.txt"];
        unsigned long long before = [[NSFileManager.defaultManager attributesOfItemAtPath:dataPath error:NULL][NSFileSize] unsignedLongLongValue];
        setPreference(QTPreferenceLearningEnabled, @NO);
        QTTestTypeText(controller, client, @"womenmingtian");
        sendKey(controller, client, @" ", kVK_Space, 0);
        punct(controller, client);
        setPreference(QTPreferenceLearningEnabled, @YES);
        NSCAssert([[NSFileManager.defaultManager attributesOfItemAtPath:dataPath error:NULL][NSFileSize] unsignedLongLongValue] == before,
                  @"Paused learning: nothing written");
        QTTestTypeText(controller, client, @"womenmingtian");
        sendKey(controller, client, @" ", kVK_Space, 0);
        punct(controller, client);
        NSString *data = [NSString stringWithContentsOfFile:dataPath encoding:NSUTF8StringEncoding error:NULL];
        NSCAssert([data containsString:@"u:我们\t明天\t"], @"Sentence pair learned while association is off:\n%@", data);

        // 12. 用：学过「你不要太多家了」以后，taiduojiale 的整句「太多家了」提到第一（原首选「太多加了」）；
        //     总开关关着时照原顺序（同样的历史、原生用户词库也学了，差别只在 #76）。
        NSString *pinyin = @"taiduojiale", *gold = @"太多家了", *original = @"太多加了";
        NSCAssert([first(controller, client, pinyin) isEqualToString:original], @"Precondition: %@ first before learning, got %@",
                  original, first(controller, client, pinyin));
        commitSentence(controller, client, @"nibuyaotaiduojiale", @"你不要太多家了");
        punct(controller, client);
        QTWordOrderEnabled = NO;
        NSCAssert([first(controller, client, pinyin) isEqualToString:original], @"Switch off: original order, got %@", first(controller, client, pinyin));
        QTWordOrderEnabled = YES;
        NSCAssert([first(controller, client, pinyin) isEqualToString:gold], @"Learned order lifts %@, got %@", gold, first(controller, client, pinyin));
        // 13. 置顶规则照旧优先。
        setPreference(QTPreferenceCandidateRules, @[@{@"scheme": @"quiet_pinyin", @"input": pinyin, @"text": original, @"action": @"pin"}]);
        NSCAssert([first(controller, client, pinyin) isEqualToString:original], @"Pin rule wins, got %@", first(controller, client, pinyin));
        setPreference(QTPreferenceCandidateRules, @[]);
        NSCAssert([first(controller, client, pinyin) isEqualToString:gold], @"Back after removing the rule");
        // 14. 暂停学习 / 安全输入：不加分（照原顺序）。
        setPreference(QTPreferenceLearningEnabled, @NO);
        NSString *paused = first(controller, client, pinyin);
        setPreference(QTPreferenceLearningEnabled, @YES);
        NSCAssert(![paused isEqualToString:gold], @"Paused learning: no bonus, got %@", paused);
        QTTestSecure = YES;
        NSCAssert([first(controller, client, pinyin) isEqualToString:original], @"Secure input: no bonus");
        QTTestSecure = NO;
        // 15. 不动坏：nihaom 末尾简拼。
        NSCAssert([first(controller, client, @"nihaom") isEqualToString:@"你好吗"], @"nihaom still 你好吗");

        puts("PASS: #77 cursor context: reads text before the cursor on the first key (64 chars, no half surrogate, once per composition), "
             "secure input / terminal / unreadable fall back, re-read after click, host text never written; "
             "#76 word order: learn/on properties, paused/secure/terminal off, sentence pairs learned with association off, learned order lifts the sentence (switch off keeps it), pin rule wins, paused/secure no bonus, nihaom unchanged");
    }
    return 0;
}
