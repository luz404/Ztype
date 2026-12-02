#define QT_NO_LEARNING_TEST_MAIN
#import "controller_learning_test.m"
#undef QT_NO_LEARNING_TEST_MAIN

static void assertFirst(QTInputController *controller, QTClient *client, NSString *word) {
    NSArray *candidates = [controller candidates:client];
    NSCAssert(candidates.count && [QTOriginalCandidate(candidates[0]) isEqualToString:word],
              @"Expected first %@, got %@", word, candidates.count ? QTOriginalCandidate(candidates[0]) : @"empty");
}

// 1-based position on the first page (0 when absent).
static __attribute__((unused)) NSUInteger positionOf(QTInputController *controller, QTClient *client, NSString *word) {
    NSArray *candidates = [controller candidates:client];
    for (NSUInteger index = 0; index < candidates.count; ++index)
        if ([QTOriginalCandidate(candidates[index]) isEqualToString:word]) return index + 1;
    return 0;
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        NSCAssert(argc == 4, @"shared disposable-profile train|verify");
        NSError *error;
        QTRimeEngine *engine = QTRimeEngine.sharedEngine;
        NSCAssert([engine startWithSharedDirectory:@(argv[1]) userDirectory:@(argv[2]) error:&error], @"%@", error);
        [QTGlossary setSharedGlossary:[[QTGlossary alloc] initWithEntries:@{}]];
        QTClient *client = [QTClient new];
        QTInputController *controller = [[QTInputController alloc] initWithServer:nil delegate:nil client:client];
        [controller activateServer:client];
        if (strcmp(argv[3], "train") == 0) {
            QTTestTypeText(controller, client, @"n"); assertFirst(controller, client, @"你");
            NSCAssert(selectWord(controller, client, @"怒", NO), @"怒 remains selectable");
            // #94（用户 12-02「照微信改」）：选 1 次就排第 1（#48 时是「选 1 次排第 5、选够 3 次才第 1」）。
            // 这里选完马上再打，当下打折（突发热度）：连选 1 次还不第 1，连选 2 次第 1。
            QTTestTypeText(controller, client, @"n"); assertFirst(controller, client, @"你");
            NSCAssert(selectWord(controller, client, @"怒", NO), @"怒 remains selectable");
            QTTestTypeText(controller, client, @"n"); assertFirst(controller, client, @"怒");
            NSCAssert(selectWord(controller, client, @"你", YES), @"你 remains selectable");
            QTTestTypeText(controller, client, @"n"); assertFirst(controller, client, @"你");
            QTTestCancel(controller, client);
            QTTestTypeText(controller, client, @"weibo");
            NSCAssert(selectWord(controller, client, @"韦伯", NO), @"韦伯 remains selectable");
            QTTestTypeText(controller, client, @"weibo"); assertFirst(controller, client, @"微博");
            NSCAssert(selectWord(controller, client, @"韦伯", NO), @"韦伯 remains selectable");
            QTTestTypeText(controller, client, @"weibo"); assertFirst(controller, client, @"韦伯");
            NSCAssert(selectWord(controller, client, @"微博", NO), @"微博 remains selectable");
        }
        QTTestTypeText(controller, client, @"n"); assertFirst(controller, client, @"你");
        QTTestCancel(controller, client);
        QTTestTypeText(controller, client, @"ni"); assertFirst(controller, client, @"你");
        QTTestCancel(controller, client);
        QTTestTypeText(controller, client, @"weibo"); assertFirst(controller, client, @"微博");
        QTTestCancel(controller, client);
        [controller deactivateServer:client];
        [engine stop];
        printf("PASS: common-character prior, #94 one pick leads (two when picked in a burst, like WeChat), a common choice overrides previous choice, exact-input scope and process persistence (%s)\n", argv[3]);
    }
    return 0;
}
