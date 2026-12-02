// Reuse the mock transport; exercise the real controller, guard and engine.
#define main QTUnusedGeneralControllerTestMain
#import "controller_test.m"
#undef main

static BOOL selectWord(QTInputController *controller, QTClient *client, NSString *word, BOOL numberKey) {
    for (NSUInteger page = 0; page < 60; ++page) {
        NSArray *candidates = [controller candidates:client];
        for (NSUInteger index = 0; index < candidates.count; ++index) {
            if (![QTOriginalCandidate(candidates[index]) isEqualToString:word]) continue;
            // Number keys reach the first nine (the bar, or the grid's numbered row).
            if (numberKey && index < 9) sendKey(controller, client, [NSString stringWithFormat:@"%lu", (unsigned long)index + 1], kVK_ANSI_1, 0);
            else [controller candidateSelected:candidates[index]];
            return YES;
        }
        if (!QTTestPanel.hasNextPage) return NO;
        QTTestPanel.pageHandler(1);
    }
    return NO;
}

static BOOL hasWord(QTInputController *controller, QTClient *client, NSString *word) {
    for (NSUInteger page = 0; page < 60; ++page) {
        for (NSAttributedString *candidate in [controller candidates:client])
            if ([QTOriginalCandidate(candidate) isEqualToString:word]) return YES;
        if (!QTTestPanel.hasNextPage) break;
        QTTestPanel.pageHandler(1);
    }
    return NO;
}

#ifndef QT_NO_LEARNING_TEST_MAIN
// #47 读不准的 App（微信、浏览器）：光标是 NSNotFound，或根本读不到文字。
@interface QTUnreliableClient : QTClient
@property(nonatomic) BOOL noText;
@end
@implementation QTUnreliableClient
- (BOOL)respondsToSelector:(SEL)selector {
    if (_noText && selector == @selector(attributedSubstringFromRange:)) return NO;
    return [super respondsToSelector:selector];
}
- (NSRange)selectedRange { return _noText ? [super selectedRange] : NSMakeRange(NSNotFound, 0); }
@end

static NSString *firstWord(QTInputController *controller, QTClient *client, NSString *pinyin) {
    QTTestTypeText(controller, client, pinyin);
    NSArray *candidates = [controller candidates:client];
    NSString *first = candidates.count ? QTOriginalCandidate(candidates[0]) : @"";
    QTTestCancel(controller, client);
    return first;
}

// 一个字一个字地选上屏：pinyin/字 交替。
static void typeCharacters(QTInputController *controller, QTClient *client, NSArray<NSString *> *items) {
    for (NSUInteger i = 0; i + 1 < items.count; i += 2) {
        QTTestTypeText(controller, client, items[i]);
        NSCAssert(selectWord(controller, client, items[i + 1], NO), @"%@ selectable", items[i + 1]);
    }
}

static void clickMouse(QTInputController *controller, QTClient *client) {
    NSEvent *event = [NSEvent mouseEventWithType:NSEventTypeLeftMouseDown location:NSMakePoint(12, 12)
        modifierFlags:0 timestamp:0 windowNumber:0 context:nil eventNumber:1 clickCount:1 pressure:1];
    [controller handleEvent:event client:client];
}

static void unreliableTrain(void) {
    for (NSUInteger kind = 0; kind < 2; ++kind) {
        QTUnreliableClient *client = [QTUnreliableClient new];
        client.noText = kind == 1;
        QTInputController *controller = [[QTInputController alloc] initWithServer:nil delegate:nil client:client];
        [controller activateServer:client];
        // 中间点鼠标、方向键、换输入框：不跨断点合（每种都只拿「微 + 帛」试）。
        for (NSUInteger scenario = 0; scenario < 3; ++scenario) {
            typeCharacters(controller, client, @[@"wei", @"微"]);
            if (scenario == 0) clickMouse(controller, client);
            else if (scenario == 1) sendKey(controller, client, @"\x1c", kVK_LeftArrow, 0);
            else { [controller deactivateServer:client]; [controller activateServer:client]; }
            typeCharacters(controller, client, @[@"bo", @"帛"]);
            sendKey(controller, client, @".", kVK_ANSI_Period, 0);
            QTTestTypeText(controller, client, @"weibo");
            BOOL joined = hasWord(controller, client, @"微帛");
            QTTestCancel(controller, client);
            NSCAssert(!joined, @"Break %lu must not join (%lu)", (unsigned long)scenario, (unsigned long)kind);
        }
        if (kind == 0) {
            // 凌 → 仕 → 杰 → 说 → 退格（交给 App，去掉「说」）→ 句号：lingshijie 第 1 位是凌仕杰。
            NSCAssert(![firstWord(controller, client, @"lingshijie") isEqualToString:@"凌仕杰"], @"凌仕杰 must not be first initially");
            typeCharacters(controller, client, @[@"ling", @"凌", @"shi", @"仕", @"jie", @"杰", @"shuo", @"说"]);
            NSCAssert([client.committed hasSuffix:@"凌仕杰说"], @"Committed 凌仕杰说");
            NSCAssert(!sendKey(controller, client, @"", kVK_Delete, 0), @"Backspace with no composition goes to the app");
            [client.committed deleteCharactersInRange:NSMakeRange(client.committed.length - 1, 1)];
            sendKey(controller, client, @".", kVK_ANSI_Period, 0);
            NSString *first = firstWord(controller, client, @"lingshijie");
            NSCAssert([first isEqualToString:@"凌仕杰"], @"#47 凌仕杰 first in an unreliable app, got %@", first);
        } else {
            // 滕 → 翊 → 璇 → 说 → 了（超过 4 个字）：tengyixuan 第 1 位是滕翊璇。
            NSCAssert(![firstWord(controller, client, @"tengyixuan") isEqualToString:@"滕翊璇"], @"滕翊璇 must not be first initially");
            typeCharacters(controller, client, @[@"teng", @"滕", @"yi", @"翊", @"xuan", @"璇", @"shuo", @"说", @"le", @"了"]);
            NSString *first = firstWord(controller, client, @"tengyixuan");
            NSCAssert([first isEqualToString:@"滕翊璇"], @"#47 over 4 chars still learns 滕翊璇, got %@", first);
            // 停顿超过 15 秒：下一次按键前学掉，接着打整串就是第 1 位（用片段链的时钟钩子快进）。
            NSCAssert(![firstWord(controller, client, @"kuangjilan") isEqualToString:@"邝霁岚"], @"邝霁岚 must not be first initially");
            QTFragmentLearning *fragments = [controller valueForKey:@"fragmentLearning"];
            __block NSTimeInterval skew = 0;
            fragments.clock = ^NSTimeInterval { return NSProcessInfo.processInfo.systemUptime + skew; };
            typeCharacters(controller, client, @[@"kuang", @"邝", @"ji", @"霁", @"lan", @"岚"]);
            skew = 16;
            first = firstWord(controller, client, @"kuangjilan");
            NSCAssert([first isEqualToString:@"邝霁岚"], @"#47 pause learns 邝霁岚, got %@", first);
        }
        [controller deactivateServer:client];
    }
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        NSCAssert(argc == 4, @"Usage shared-dir disposable-profile train|verify");
        NSError *error;
        QTRimeEngine *engine = QTRimeEngine.sharedEngine;
        NSCAssert([engine startWithSharedDirectory:@(argv[1]) userDirectory:@(argv[2]) error:&error], @"%@", error);
        [QTGlossary setSharedGlossary:[[QTGlossary alloc] initWithEntries:@{}]];
        QTClient *client = [QTClient new];
        QTInputController *controller = [[QTInputController alloc] initWithServer:nil delegate:nil client:client];
        [controller activateServer:client];
        NSArray *cases = @[@[@"wei", @"微", @"bo", @"驳", @"微驳"], @[@"hu", @"胡", @"shuo", @"烁", @"胡烁"]];
        if (strcmp(argv[3], "train") == 0) {
            for (NSArray *item in cases) {
                QTTestTypeText(controller, client, [item[0] stringByAppendingString:item[2]]);
                NSCAssert(!hasWord(controller, client, item[4]), @"Learning fixture must be absent initially: %@", item[4]);
                QTTestCancel(controller, client);
                NSUInteger before = client.inserts;
                NSUInteger start = client.committed.length;
                QTTestTypeText(controller, client, item[0]);
                NSCAssert(selectWord(controller, client, item[1], NO), @"First component selectable");
                NSCAssert(client.inserts == before + 1 && !client.marked.length, @"First component committed separately");
                QTTestTypeText(controller, client, item[2]);
                NSCAssert(selectWord(controller, client, item[3], YES), @"Second component selectable");
                NSCAssert(client.inserts == before + 2 && [[client.committed substringFromIndex:start] isEqualToString:item[4]],
                          @"Exactly two user commits, no replay text inserted");
                // #41：片段链在断开时才学（这里打个逗号断开）。
                sendKey(controller, client, @",", kVK_ANSI_Comma, 0);
                QTTestTypeText(controller, client, [item[0] stringByAppendingString:item[2]]);
                NSCAssert(hasWord(controller, client, item[4]), @"Controller must teach separately committed text: %@", item[4]);
                QTTestCancel(controller, client);
            }
            // #41 验收：李 → 政绩 → 退格删「绩」（交给 App）→ 霖 → 句号，之后 lizhenglin 第 1 位是李政霖。
            QTTestTypeText(controller, client, @"lizhenglin");
            // #38 人名候选可能已把李政霖放在第 2–3 位；学习前它不能是第 1 位。
            NSCAssert(![QTOriginalCandidate([controller candidates:client][0]) isEqualToString:@"李政霖"],
                      @"李政霖 must not be first initially");
            QTTestCancel(controller, client);
            QTTestTypeText(controller, client, @"li");
            NSCAssert(selectWord(controller, client, @"李", NO), @"李 selectable");
            QTTestTypeText(controller, client, @"zhengji");
            NSCAssert(selectWord(controller, client, @"政绩", NO), @"政绩 selectable");
            NSCAssert([client.committed hasSuffix:@"李政绩"], @"Committed 李政绩");
            NSCAssert(!sendKey(controller, client, @"", kVK_Delete, 0), @"Backspace with no composition goes to the app");
            [client.committed deleteCharactersInRange:NSMakeRange(client.committed.length - 1, 1)];
            QTTestTypeText(controller, client, @"lin");
            NSCAssert(selectWord(controller, client, @"霖", NO), @"霖 selectable");
            NSCAssert([client.committed hasSuffix:@"李政霖"], @"Committed 李政霖");
            sendKey(controller, client, @".", kVK_ANSI_Period, 0);
            QTTestTypeText(controller, client, @"lizhenglin");
            NSCAssert([QTOriginalCandidate([controller candidates:client][0]) isEqualToString:@"李政霖"],
                      @"#41 李政霖 first after split typing, got %@", QTOriginalCandidate([controller candidates:client][0]));
            QTTestCancel(controller, client);
            // A change of input focus breaks the adjacency chain even if a
            // host returns an unchanged cursor when the controller reactivates.
            QTTestTypeText(controller, client, @"wei");
            NSCAssert(selectWord(controller, client, @"微", NO), @"微 exists");
            [controller deactivateServer:client];
            [controller activateServer:client];
            QTTestTypeText(controller, client, @"bo");
            NSCAssert(selectWord(controller, client, @"帛", YES), @"帛 exists");
            QTTestTypeText(controller, client, @"weibo");
            NSCAssert(!hasWord(controller, client, @"微帛"), @"Focus changes must not create a compound");
            QTTestCancel(controller, client);
            sendKey(controller, client, @".", kVK_ANSI_Period, 0);
            unreliableTrain();
        } else {
            QTTestTypeText(controller, client, @"lizhenglin");
            NSCAssert([QTOriginalCandidate([controller candidates:client][0]) isEqualToString:@"李政霖"], @"#41 李政霖 persists first");
            QTTestCancel(controller, client);
            for (NSArray *item in @[@[@"lingshijie", @"凌仕杰"], @[@"tengyixuan", @"滕翊璇"], @[@"kuangjilan", @"邝霁岚"]])
                NSCAssert([firstWord(controller, client, item[0]) isEqualToString:item[1]], @"#47 %@ persists first", item[1]);
            for (NSArray *item in cases) {
                QTTestTypeText(controller, client, [item[0] stringByAppendingString:item[2]]);
                NSCAssert(hasWord(controller, client, item[4]), @"Learned name/phrase persists after process restart: %@", item[4]);
                QTTestCancel(controller, client);
            }
        }
        [controller deactivateServer:client];
        [engine stop];
        printf("PASS: full controller separate-commit learning and focus boundary (%s), includes novel name 胡烁, #41 李→政绩→退格→霖 = 李政霖 first, #47 unreliable app: 凌仕杰 / 滕翊璇 (>4 chars) / 邝霁岚 (pause) first, mouse / arrow / focus do not join\n", argv[3]);
    }
    return 0;
}
#endif
