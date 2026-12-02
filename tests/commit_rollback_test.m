// #92 上屏后删掉 → 回滚这次学习（照微信）。真控制器 + 真引擎（隔离目录）+ 假的 IMK 输入框（光标可挪）。
// 覆盖：新词删掉 / 次数 −1（稍后改 librime）、紧跟着删（librime 自己撤销）、中间按过方向键、只回滚最后一次上屏、
// 删的是更早上屏的字、光标挪走、换输入框、读不准的 App、超过 1 小时、另一个窗口中间上屏了别的。
#define QT_NO_LEARNING_TEST_MAIN
#import "controller_learning_test.m"

@interface QTCaretClient : QTClient
@property(nonatomic) NSUInteger caretFromEnd;   // App 里光标离文末几个码元（App 自己挪的）
@end
@implementation QTCaretClient
- (NSInteger)length { return self.committed.length + self.marked.length; }
- (NSRange)markedRange { return self.marked.length ? NSMakeRange(self.committed.length, self.marked.length) : NSMakeRange(NSNotFound, 0); }
- (NSRange)selectedRange { return NSMakeRange(self.committed.length + self.marked.length - _caretFromEnd, 0); }
- (void)insertText:(id)text replacementRange:(NSRange)range {
    NSString *string = [text isKindOfClass:NSAttributedString.class] ? [text string] : text;
    if (range.location == NSNotFound) { [super insertText:text replacementRange:range]; return; }
    NSCAssert(NSMaxRange(range) <= self.committed.length, @"Explicit deletion range belongs to actual committed text");
    [self.committed replaceCharactersInRange:range withString:string]; self.marked = @""; self.inserts++;
}
// 输入法没接的退格：App 自己删光标前一个字。
- (void)appBackspace {
    NSUInteger caret = self.committed.length - _caretFromEnd;
    if (!caret) return;
    NSRange last = [self.committed rangeOfComposedCharacterSequenceAtIndex:caret - 1];
    [self.committed deleteCharactersInRange:last];
}
@end

// #47 读不准的 App（微信、浏览器）：光标位置给 NSNotFound。
@interface QTNoCaretClient : QTCaretClient
@end
@implementation QTNoCaretClient
- (NSRange)selectedRange { return NSMakeRange(NSNotFound, 0); }
@end

static QTRimeEngine *engine;
static NSString *profile;
static NSUInteger exportSerial;

// 导出 librime 用户词库，取「文字 拼音」的次数（没有 = 0）。导出会关掉所有会话，控制器下次按键自己重建。
static NSInteger nativeCount(NSString *text, NSString *code) {
    NSURL *url = [NSURL fileURLWithPath:[profile stringByAppendingPathComponent:[NSString stringWithFormat:@"export-%lu.tsv", (unsigned long)++exportSerial]]];
    NSError *error;
    NSCAssert([engine performDictionaryOperation:@"export" URL:url backupURL:nil error:&error] >= 0, @"%@", error);
    NSString *tsv = [NSString stringWithContentsOfURL:url encoding:NSUTF8StringEncoding error:NULL];
    [NSFileManager.defaultManager removeItemAtURL:url error:NULL];
    for (NSString *line in [tsv componentsSeparatedByString:@"\n"]) {
        NSArray *cells = [line componentsSeparatedByString:@"\t"];
        if (cells.count == 3 && [cells[0] isEqualToString:text] && [cells[1] isEqualToString:code]) return [cells[2] integerValue];
    }
    return 0;
}
static NSDictionary *choices(void) {
    NSData *data = [NSData dataWithContentsOfFile:[engine.userDataDirectory stringByAppendingPathComponent:@"quiettype_choices.json"]];
    return data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL][@"entries"] : @{};
}
static BOOL choicesContain(NSString *text) { return [[[choices() allValues] valueForKey:@"text"] containsObject:text]; }

static NSMutableArray *rollbacks;   // 稍后那次 librime 回滚的结果
static void waitForRollback(NSUInteger count) {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:15];
    while (rollbacks.count < count && deadline.timeIntervalSinceNow > 0)
        [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
    NSCAssert(rollbacks.count == count, @"等稍后的 librime 回滚：%@", rollbacks);
}
static void settle(void) { [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.5]]; }

static void pick(QTInputController *controller, QTClient *client, NSString *pinyin, NSString *word) {
    QTTestTypeText(controller, client, pinyin);
    NSCAssert(selectWord(controller, client, word, NO), @"%@ selectable for %@", word, pinyin);
}
static void age(QTInputController *controller, NSTimeInterval seconds) {
    [controller setValue:@(NSProcessInfo.processInfo.systemUptime - seconds) forKey:@"recentCommitTime"];
}
static BOOL backspace(QTInputController *controller, QTClient *client) { return sendKey(controller, client, @"\x7f", kVK_Delete, 0); }

int main(int argc, const char **argv) { @autoreleasepool {
    NSCAssert(argc == 3, @"shared-dir isolated-profile"); NSError *error;
    profile = @(argv[2]);
    engine = QTRimeEngine.sharedEngine;
    NSCAssert([engine startWithSharedDirectory:@(argv[1]) userDirectory:profile error:&error], @"%@", error);
    rollbacks = [NSMutableArray array];
    // 每批一条记录：@[第一条的结果, 条数, 错误码]。
    engine.nativeRollbackObserver = ^(NSArray<NSString *> *entries, NSArray<NSNumber *> *results, NSError *rollbackError) {
        [rollbacks addObject:@[results.firstObject ?: @(-2), @(entries.count), @(rollbackError.code)]];
    };
    engine.nativeRollbackIdleDelay = 0.2;
    NSString *W = @"意境", *P = @"yijing", *C = @"yi jing";
    QTCaretClient *client = [QTCaretClient new];
    QTInputController *controller = [[QTInputController alloc] initWithServer:nil delegate:nil client:client];
    [controller activateServer:client];

    // A. 新词选 1 次，过一会儿（>3 秒）删掉 1 个字：整条删掉，最近选择放回去。
    NSDictionary *before = choices();
    pick(controller, client, P, W);
    NSCAssert([client.committed isEqualToString:W] && choicesContain(W), @"上屏并记了最近选择");
    age(controller, 10);
    NSCAssert(backspace(controller, client) && [client.committed isEqualToString:@"意"], @"输入法自己删了最后一个字");
    NSCAssert([choices() isEqual:before], @"最近选择回到上屏前");
    waitForRollback(1);
    NSCAssert([rollbacks[0][0] integerValue] == 0 && nativeCount(W, C) == 0, @"新词整条删掉：%@ 现在 %ld", rollbacks, (long)nativeCount(W, C));
    puts("A 新词上屏后删掉（10 秒后）：librime 里整条删掉、最近选择还原");

    // B. 删掉后再选：librime 把「删除」标记复活，从 2 记起（和候选上「遗忘」后再选一样；librime 的 import 写不出 0）。
    [client.committed setString:@""];
    pick(controller, client, P, W);
    NSCAssert(nativeCount(W, C) == 2, @"删除后再选 = 2，实际 %ld", (long)nativeCount(W, C));
    pick(controller, client, P, W);
    NSCAssert(nativeCount(W, C) == 3, @"再选 = 3，实际 %ld", (long)nativeCount(W, C));
    puts("B 回滚删掉的词再选：从 2 记起（同 librime 遗忘后再选）");

    // C. 第 4 次上屏后按过方向键（App 没挪光标 = 挪走又挪回），再删：稍后改回 3（不靠 librime 的 3 秒撤销）。
    pick(controller, client, P, W);
    sendKey(controller, client, @"\x1c", kVK_LeftArrow, 0);
    NSCAssert(backspace(controller, client), @"中间按过方向键、文字和光标没变：仍回滚");
    waitForRollback(2);
    NSCAssert([rollbacks[1][0] integerValue] == 3 && nativeCount(W, C) == 3, @"次数 4 → 3：%@ / %ld", rollbacks, (long)nativeCount(W, C));
    puts("C 次数 4 上屏后按过方向键再删：改回 3（稍后在主线程改，词还在）");

    // D. 紧跟着删（上屏后第一个键、3 秒内）：librime 自己撤销，原样回到 3；不走稍后那条。
    [client.committed setString:@""];
    pick(controller, client, P, W);
    NSCAssert(backspace(controller, client), @"紧跟着的退格");
    settle();
    NSCAssert(rollbacks.count == 2 && nativeCount(W, C) == 3, @"librime 自己撤销：%ld", (long)nativeCount(W, C));
    puts("D 紧跟着删：librime 自己撤销，次数原样 3");

    // E. 意境 之后又上屏了「时候」：删只回滚最后的「时候」；接着删到「你门」不回滚（交给 App）。
    // （导出词库会关掉所有会话、凭证跟着作废，所以「之前的次数」在上屏前取。）
    NSInteger shihouBefore = nativeCount(@"时候", @"shi hou");
    [client.committed setString:@""];
    pick(controller, client, P, W);                   // 4
    pick(controller, client, @"shihou", @"时候");
    // 联想 / 个人词序（#65 / #76，学习开着时默认记）：这次上屏记了「意境 → 时候」。
    NSString *pairsPath = [profile stringByAppendingPathComponent:@"quiet_association.txt"];
    NSString *pairs = [NSString stringWithContentsOfFile:pairsPath encoding:NSUTF8StringEncoding error:NULL];
    NSCAssert([pairs containsString:@"u:意境\t时候\t1\t"], @"记了联想词对：%@", pairs);
    age(controller, 10);
    NSCAssert(backspace(controller, client), @"删「候」回滚「时候」");
    pairs = [NSString stringWithContentsOfFile:pairsPath encoding:NSUTF8StringEncoding error:NULL];
    NSCAssert(![pairs containsString:@"u:意境\t时候"], @"联想词对撤掉：%@", pairs);
    waitForRollback(3);
    NSCAssert(nativeCount(@"时候", @"shi hou") == shihouBefore, @"时候回到上屏前 %ld：%@", (long)shihouBefore, rollbacks);
    for (int i = 0; i < 2; i++) { NSCAssert(!backspace(controller, client), @"更早上屏的字交给 App"); [client appBackspace]; }
    NSCAssert([client.committed isEqualToString:@"意"] && nativeCount(W, C) == 4 && choicesContain(W), @"更早上屏的意境不回滚");
    puts("E 只回滚最后一次上屏（含联想词对）；接着删更早上屏的字不回滚");

    // F. 光标挪走了：删的是别的字，不回滚；挪回来也不再回滚（那一下没对上，凭证作废）。
    [client.committed setString:@""];
    pick(controller, client, P, W);                   // 5
    client.caretFromEnd = 1;
    sendKey(controller, client, @"\x1c", kVK_LeftArrow, 0);
    NSCAssert(!backspace(controller, client), @"光标挪走：退格交给 App"); [client appBackspace];
    client.caretFromEnd = 0;
    NSCAssert(!backspace(controller, client), @"挪回来也不回滚"); [client appBackspace];
    settle();
    NSCAssert(rollbacks.count == 3 && nativeCount(W, C) == 5 && choicesContain(W), @"光标挪走不回滚");
    puts("F 光标挪走后删：不回滚");

    // F2. 点鼠标把光标挪走、马上（3 秒内、上屏后第一个键）删：不回滚——librime 自己的 3 秒撤销也被挡住。
    [client.committed setString:@""];
    pick(controller, client, P, W);                   // 6
    NSEvent *mouse = [NSEvent mouseEventWithType:NSEventTypeLeftMouseDown location:NSMakePoint(12, 12)
        modifierFlags:0 timestamp:0 windowNumber:0 context:nil eventNumber:1 clickCount:1 pressure:1];
    [controller handleEvent:mouse client:client];
    client.caretFromEnd = 1;
    NSCAssert(!backspace(controller, client), @"点鼠标挪了光标：退格交给 App"); [client appBackspace];
    client.caretFromEnd = 0;
    settle();
    NSCAssert(rollbacks.count == 3 && nativeCount(W, C) == 6, @"点鼠标挪走后马上删：不回滚（含 librime 自己的撤销）%ld", (long)nativeCount(W, C));
    puts("F2 点鼠标挪了光标后马上删：不回滚（librime 自己的 3 秒撤销也挡住）");

    // G. 换输入框：别的输入框里删、回来再删，都不回滚。
    [client.committed setString:@""];
    pick(controller, client, P, W);                   // 7
    QTCaretClient *other = [QTCaretClient new]; [other.committed setString:W];
    [controller deactivateServer:client]; [controller activateServer:other];
    NSCAssert(!backspace(controller, other), @"别的输入框交给 App"); [other appBackspace];
    [controller deactivateServer:other]; [controller activateServer:client];
    NSCAssert(!backspace(controller, client), @"换过输入框，回来也不回滚"); [client appBackspace];
    settle();
    NSCAssert(rollbacks.count == 3 && nativeCount(W, C) == 7, @"换输入框不回滚");
    puts("G 换输入框：不回滚");

    // H. 读不准的 App（光标是 NSNotFound）：拿不到凭证，不回滚。
    QTNoCaretClient *unreliable = [QTNoCaretClient new];
    [controller deactivateServer:client]; [controller activateServer:unreliable];
    pick(controller, unreliable, P, W);               // 8
    NSCAssert(!backspace(controller, unreliable), @"读不准的 App：退格交给 App");
    settle();
    NSCAssert(rollbacks.count == 3 && nativeCount(W, C) == 8, @"读不准的 App 不回滚");
    [controller deactivateServer:unreliable]; [controller activateServer:client];
    puts("H 读不准的 App：不回滚");

    // I. 超过 1 小时：不回滚。
    [client.committed setString:@""];
    pick(controller, client, P, W);                   // 9
    age(controller, 3601);
    NSCAssert(!backspace(controller, client), @"超过 1 小时交给 App"); [client appBackspace];
    settle();
    NSCAssert(rollbacks.count == 3 && nativeCount(W, C) == 9, @"超过 1 小时不回滚");
    puts("I 超过 1 小时：不回滚");

    // J. 另一个窗口在中间上屏了别的：这边删掉（字照删），学习不回滚。
    [client.committed setString:@""];
    pick(controller, client, P, W);                   // 10
    QTCaretClient *second = [QTCaretClient new];
    QTInputController *secondController = [[QTInputController alloc] initWithServer:nil delegate:nil client:second];
    [secondController activateServer:second];
    pick(secondController, second, @"shihou", @"时候");
    age(controller, 10);
    backspace(controller, client);
    settle();
    NSCAssert(rollbacks.count == 3 && nativeCount(W, C) == 10 && choicesContain(W), @"中间别的窗口上屏过：不回滚");
    puts("J 另一个窗口中间上屏了别的：不回滚");

    // K. 上屏后、改写前次数被别的途径改小了（比如遗忘）：现在的次数没超过上屏前的，不改。
    [client.committed setString:@""];
    engine.nativeRollbackIdleDelay = 600;
    pick(controller, client, P, W);                   // 11
    age(controller, 10);
    NSCAssert(backspace(controller, client) && engine.pendingNativeRollbackCount == 1, @"进了待办");
    NSURL *recount = [NSURL fileURLWithPath:[profile stringByAppendingPathComponent:@"recount.tsv"]];
    [[NSString stringWithFormat:@"%@\t%@\t7\n", W, C] writeToURL:recount atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    NSCAssert([engine performDictionaryOperation:@"recount" URL:recount backupURL:nil error:&error] >= 0, @"%@", error);
    NSCAssert([engine flushNativeRollbacks:&error] && [rollbacks.lastObject[0] integerValue] == -1 && nativeCount(W, C) == 7, @"次数没超过上屏前：不改 %@", rollbacks);
    puts("K 改写前次数被改小（没超过上屏前）：不改");

    // L. 改写还没做（用户没停手）时又上屏了同一个词：先 +1，改写只撤前一次，新的 +1 留着。
    [client.committed setString:@""];
    NSInteger base = nativeCount(W, C);               // 7
    pick(controller, client, P, W);                   // 8（这次要撤）
    age(controller, 10);
    NSCAssert(backspace(controller, client) && engine.pendingNativeRollbackCount == 1, @"进了待办，没改词库");
    [client.committed setString:@""];
    pick(controller, client, P, W);                   // 9（又选了一次，留着）
    NSUInteger batches = rollbacks.count;
    engine.nativeRollbackIdleDelay = 0.2;
    [engine noteUserActivity];
    waitForRollback(batches + 1);
    NSCAssert(nativeCount(W, C) == base + 1, @"撤前一次、留新的：%ld（应为 %ld）", (long)nativeCount(W, C), (long)base + 1);
    puts("L 改写前又上屏了同一个词：只撤前一次，新的 +1 留着");

    // M. 退格本身的耗时（这条路径：过了 3 秒、要改词库）：p95 < 3 毫秒；改写攒着等停手一次做完，次数回到原样。
    engine.nativeRollbackIdleDelay = 600;
    base = nativeCount(W, C);
    NSMutableArray<NSNumber *> *costs = [NSMutableArray array];
    for (int i = 0; i < 40; i++) {
        [client.committed setString:@""];
        pick(controller, client, P, W);
        age(controller, 10);
        CFAbsoluteTime started = CFAbsoluteTimeGetCurrent();
        BOOL handled = backspace(controller, client);
        [costs addObject:@((CFAbsoluteTimeGetCurrent() - started) * 1000)];
        NSCAssert(handled, @"退格由输入法处理");
    }
    NSCAssert(engine.pendingNativeRollbackCount == 40, @"40 次都进了待办：%lu", (unsigned long)engine.pendingNativeRollbackCount);
    NSArray *sorted = [costs sortedArrayUsingSelector:@selector(compare:)];
    double p50 = [sorted[20] doubleValue], p95 = [sorted[37] doubleValue], worst = [sorted.lastObject doubleValue];
    CFAbsoluteTime flushStarted = CFAbsoluteTimeGetCurrent();
    NSCAssert([engine flushNativeRollbacks:&error], @"%@", error);
    double flush = (CFAbsoluteTimeGetCurrent() - flushStarted) * 1000;
    printf("M 退格处理耗时 p50 %.2f ms / p95 %.2f ms / 最长 %.2f ms（40 次）；停手后一次改 40 条 %.0f ms\n", p50, p95, worst, flush);
    NSCAssert(p95 < 3.0, @"退格处理 p95 %.2f ms ≥ 3 ms", p95);
    NSCAssert(nativeCount(W, C) == base, @"40 次上屏 40 次回滚，次数回到 %ld：%ld", (long)base, (long)nativeCount(W, C));

    [controller deactivateServer:client]; [secondController deactivateServer:second]; [engine stop];
    puts("PASS: #92 上屏后删掉回滚学习（新词删除 / 次数 −1 / librime 自己撤销 / 只回滚最后一次 / 光标挪走 / 点鼠标 / 换输入框 / 读不准的 App / 1 小时上限 / 别的窗口中间上屏 / 改写前又上屏同一个词 / 退格 p95 < 3ms）");
    return 0;
} }
