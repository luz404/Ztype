// #37 从粘贴的文字学新词：真控制器 + 真 librime，测试替身客户端模拟 App 粘贴（不读剪贴板）。
#define QT_NO_LEARNING_TEST_MAIN
#import "../src/QTPinyinReading.h"
#import "controller_learning_test.m"
#undef QT_NO_LEARNING_TEST_MAIN

// 读不到文字的 App（像终端、Otty）：有光标位置，没有 attributedSubstringFromRange。
@interface QTOpaqueClient : QTClient
@end
@implementation QTOpaqueClient
- (BOOL)respondsToSelector:(SEL)selector {
    if (selector == @selector(attributedSubstringFromRange:)) return NO;
    return [super respondsToSelector:selector];
}
@end

static Boolean QTTestSecureInput;
static Boolean QTTestSecureInputEnabled(void) { return QTTestSecureInput; }

static void spin(NSTimeInterval seconds) { [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:seconds]]; }

static NSString *firstCandidate(QTInputController *controller, QTClient *client, NSString *pinyin) {
    QTTestTypeText(controller, client, pinyin);
    NSArray *candidates = [controller candidates:client];
    NSString *first = candidates.count ? QTOriginalCandidate(candidates[0]) : @"";
    QTTestCancel(controller, client);
    return first;
}

static BOOL typable(QTInputController *controller, QTClient *client, NSString *pinyin, NSString *word) {
    QTTestTypeText(controller, client, pinyin);
    BOOL found = hasWord(controller, client, word);
    QTTestCancel(controller, client);
    return found;
}

// 用户按 ⌘V（输入法不吃掉），App 随后把文字插到光标处；之后让主循环跑一会儿。
static void paste(QTInputController *controller, QTClient *client, NSString *text, BOOL appLags) {
    NSCAssert(!sendKey(controller, client, @"v", kVK_ANSI_V, NSEventModifierFlagCommand), @"⌘V goes to the app");
    if (appLags) spin(0.05); // App 过一会儿才粘贴：输入法要再看一次。
    [client.committed appendString:text];
    spin(0.8);
}

static NSMutableArray<NSArray *> *QTLearnCalls;
static void recordLearning(QTInputController *controller) {
    QTPasteLearning *learning = [controller valueForKey:@"pasteLearning"];
    learning.learner = ^QTSegmentLearning(NSArray *segments, NSUInteger rank) {
        QTSegmentLearning result = [QTRimeEngine.sharedEngine learnSegments:segments recordRecent:NO skipIfRankedWithin:rank];
        NSMutableString *word = [NSMutableString string];
        for (NSArray *segment in segments) [word appendString:segment[0]];
        [QTLearnCalls addObject:@[word, @(result)]];
        return result;
    };
}
static NSArray *learnedWords(void) {
    NSMutableArray *words = [NSMutableArray array];
    for (NSArray *call in QTLearnCalls) if ([call[1] integerValue] == QTSegmentLearningLearned) [words addObject:call[0]];
    return words;
}

static void setPreference(NSString *key, BOOL value) {
    NSError *error;
    NSCAssert([QTPreferences.sharedPreferences applyValues:@{key: value ? @YES : @NO} error:&error], @"%@", error);
}

static void pureContract(void) {
    NSArray *candidates = [QTPasteLearning candidatesFromText:@"李政霖今天去开会" limit:40];
    NSMutableDictionary *byWord = [NSMutableDictionary dictionary];
    for (NSArray *item in candidates) byWord[item[0]] = [item[1] componentsJoinedByString:@"'"];
    NSCAssert([byWord[@"李政霖"] isEqualToString:@"li'zheng'lin"], @"Single-character run with syllables: %@", candidates);
    NSCAssert([byWord[@"今天"] isEqualToString:@"jin'tian"] && [byWord[@"开会"] isEqualToString:@"kai'hui"], @"Whole words: %@", candidates);
    NSCAssert(!byWord[@"去"] && !byWord[@"霖今"], @"No single characters or cross-word fragments: %@", candidates);
    NSCAssert([[candidates.firstObject firstObject] isEqualToString:@"李政霖"] && [candidates.firstObject[2] isEqual:@1] &&
              [candidates.lastObject[2] isEqual:@9], @"Runs first (rank 1), whole words checked within 9: %@", candidates);
    byWord = [NSMutableDictionary dictionary];
    for (NSArray *item in [QTPasteLearning candidatesFromText:@"西安的女儿穿绿色，和邝霁岚说话。Hello 123" limit:40])
        byWord[item[0]] = [item[1] componentsJoinedByString:@"'"];
    NSCAssert([byWord[@"西安"] isEqualToString:@"xi'an"] && [byWord[@"女儿"] isEqualToString:@"nv'er"] &&
              [byWord[@"绿色"] isEqualToString:@"lv'se"], @"Syllables split per character, ü as v: %@", byWord);
    NSCAssert([byWord[@"邝霁岚"] isEqualToString:@"kuang'ji'lan"] && !byWord[@"和邝霁岚"], @"Function characters trimmed: %@", byWord);
    for (NSString *word in byWord) NSCAssert([word rangeOfCharacterFromSet:[NSCharacterSet characterSetWithRange:NSMakeRange(0x4E00, 0x9FFF - 0x4E00 + 1)].invertedSet].location == NSNotFound, @"Chinese only: %@", word);
    NSCAssert([QTPasteLearning candidatesFromText:@"hello world 12345" limit:40].count == 0, @"Nothing from non-Chinese text");
    // 11-02 真机：「奥莱泊肽在第48周…」整串是 6 个单字，要在虚词「在」处断开；「泊」bo、po 两种读音都学。
    NSMutableSet *drug = [NSMutableSet set];
    for (NSArray *item in [QTPasteLearning candidatesFromText:@"奥莱泊肽在第48周实现平均体重降幅最高达19.3%" limit:40])
        if ([item[0] isEqualToString:@"奥莱泊肽"]) [drug addObject:[item[1] componentsJoinedByString:@" "]];
    NSCAssert([drug containsObject:@"ao lai bo tai"] && [drug containsObject:@"ao lai po tai"], @"奥莱泊肽 with bo and po: %@", drug);
    NSCAssert([QTPasteLearning candidatesFromText:@"李政霖今天去开会" limit:1].count == 1, @"Limit");
    NSArray *segments = [QTPasteLearning segmentsForWord:@"李政霖" syllables:@[@"li", @"zheng", @"lin"]];
    NSCAssert([segments isEqual:(@[@[@"李", @"li"], @[@"政", @"zheng"], @[@"霖", @"lin"]])], @"One segment per character");
    puts("PASS: #37 paste word extraction: single-character runs, whole words, per-character pinyin, Chinese only");
}

// 每次粘贴最多学 10 个；每轮主循环学 1 个（假引擎）。
static void limitContract(void) {
    QTPasteLearning *learning = [QTPasteLearning new];
    __block BOOL allowed = YES;
    learning.allowed = ^BOOL { return allowed; };
    NSMutableArray<dispatch_block_t> *scheduled = [NSMutableArray array];
    learning.scheduler = ^(NSTimeInterval delay, dispatch_block_t block) { [scheduled addObject:block]; };
    __block NSUInteger calls = 0;
    learning.learner = ^QTSegmentLearning(NSArray *segments, NSUInteger rank) { ++calls; return QTSegmentLearningLearned; };
    NSArray *names = @[@"邝霁岚", @"滕翊璇", @"隗珺菡", @"郗昶濛", @"闵翯瑄", @"宓婳霏", @"亓骐甯", @"笪琇瑀",
                       @"禚燚鹂", @"冼骞嫣", @"訾昀珩", @"逯彧玚"];
    QTClient *client = [QTClient new];
    [client.committed appendString:@"前文"];
    [learning observePasteInClient:client];
    NSCAssert(learning.hasPendingPaste && scheduled.count == 1, @"⌘V schedules a check");
    [client.committed appendString:[names componentsJoinedByString:@"，"]];
    dispatch_block_t check = scheduled.firstObject; [scheduled removeObjectAtIndex:0]; check();
    NSCAssert(learning.queuedCount >= 11, @"Queued candidates: %lu", (unsigned long)learning.queuedCount);
    while (scheduled.count) {
        NSUInteger before = calls;
        dispatch_block_t next = scheduled.firstObject; [scheduled removeObjectAtIndex:0]; next();
        NSCAssert(calls - before <= 1, @"One word per main-loop turn");
    }
    NSCAssert(calls == 10, @"At most 10 words per paste, got %lu", (unsigned long)calls);
    // 学到一半关掉：剩下的不学。
    [learning observePasteInClient:client];
    [client.committed appendString:@"，邝霁岚和滕翊璇"];
    check = scheduled.firstObject; [scheduled removeObjectAtIndex:0]; check();
    allowed = NO;
    calls = 0;
    while (scheduled.count) { dispatch_block_t next = scheduled.firstObject; [scheduled removeObjectAtIndex:0]; next(); }
    NSCAssert(calls == 0 && learning.queuedCount == 0, @"Turning learning off drops the queue");
    puts("PASS: #37 at most 10 words per paste, one per main-loop turn, stops when disallowed");
}

// #47：⌘V 后在 0、0.1、0.3、0.6、1.0、1.5 秒读光标（假调度器记下每次间隔）；下一次按键时先核对。
static void retryContract(void) {
    QTPasteLearning *learning = [QTPasteLearning new];
    learning.allowed = ^BOOL { return YES; };
    NSMutableArray<NSNumber *> *delays = [NSMutableArray array];
    NSMutableArray<dispatch_block_t> *scheduled = [NSMutableArray array];
    learning.scheduler = ^(NSTimeInterval delay, dispatch_block_t block) { [delays addObject:@(delay)]; [scheduled addObject:block]; };
    __block NSUInteger calls = 0;
    learning.learner = ^QTSegmentLearning(NSArray *segments, NSUInteger rank) { ++calls; return QTSegmentLearningLearned; };
    QTClient *client = [QTClient new];
    [client.committed appendString:@"前文"];
    // 光标始终不动：6 次都看过才放弃。
    [learning observePasteInClient:client];
    while (scheduled.count) { dispatch_block_t next = scheduled.firstObject; [scheduled removeObjectAtIndex:0]; next(); }
    NSTimeInterval total = 0;
    NSMutableArray *times = [NSMutableArray array];
    for (NSNumber *delay in delays) { total += delay.doubleValue; [times addObject:@(round(total * 10) / 10)]; }
    NSCAssert([times isEqual:(@[@0, @0.1, @0.3, @0.6, @1.0, @1.5])], @"Check times: %@", times);
    NSCAssert(!learning.hasPendingPaste && !calls, @"Never moved: give up after 1.5 s");
    // 0.6 秒、1.0 秒才更新光标：照样学到。
    for (NSUInteger lateCheck = 3; lateCheck <= 4; ++lateCheck) {
        [delays removeAllObjects];
        [learning observePasteInClient:client];
        for (NSUInteger check = 0; scheduled.count; ++check) {
            if (check == lateCheck && delays.count == check + 1) [client.committed appendString:@"邝霁岚"];
            dispatch_block_t next = scheduled.firstObject; [scheduled removeObjectAtIndex:0]; next();
        }
        NSCAssert(calls == 1, @"Cursor moved at check %lu (%.1f s): learned, got %lu calls", (unsigned long)lateCheck,
                  lateCheck == 3 ? 0.6 : 1.0, (unsigned long)calls);
        calls = 0;
    }
    // 下一次按键到来时（定时核对还没轮到）：先核对，光标已后移就学。
    [learning observePasteInClient:client];
    [client.committed appendString:@"滕翊璇"];
    [learning checkPendingPasteBeforeKey];
    NSCAssert(!learning.hasPendingPaste && learning.queuedCount == 1, @"Checked at the next key: %lu queued", (unsigned long)learning.queuedCount);
    while (scheduled.count) { dispatch_block_t next = scheduled.firstObject; [scheduled removeObjectAtIndex:0]; next(); }
    NSCAssert(calls == 1, @"Learned after the next-key check");
    // 下一次按键时光标还没动：放弃，之后 App 再粘贴也不学。
    calls = 0;
    [learning observePasteInClient:client];
    [learning checkPendingPasteBeforeKey];
    NSCAssert(!learning.hasPendingPaste, @"Unmoved at the next key: give up");
    [client.committed appendString:@"隗珺菡"];
    while (scheduled.count) { dispatch_block_t next = scheduled.firstObject; [scheduled removeObjectAtIndex:0]; next(); }
    NSCAssert(calls == 0, @"Nothing learned after giving up");
    puts("PASS: #47 paste checks at 0 / 0.1 / 0.3 / 0.6 / 1.0 / 1.5 s; 0.6 s and 1.0 s cursor updates still learn; next key checks first");
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        QTPinyinReadingSetTablePath([[@(__FILE__) stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"../Resources/Pinyin/phrase_readings.txt"]); // #56
        NSCAssert(argc == 3, @"Usage shared-dir disposable-profile");
        NSError *error;
        QTRimeEngine *engine = QTRimeEngine.sharedEngine;
        NSCAssert([engine startWithSharedDirectory:@(argv[1]) userDirectory:@(argv[2]) error:&error], @"%@", error);
        [QTGlossary setSharedGlossary:[[QTGlossary alloc] initWithEntries:@{}]];
        pureContract();
        limitContract();
        retryContract();
        QTSecureInputEnabled = QTTestSecureInputEnabled;
        QTLearnCalls = [NSMutableArray array];

        QTClient *client = [QTClient new];
        QTInputController *controller = [[QTInputController alloc] initWithServer:nil delegate:nil client:client];
        [controller activateServer:client];
        NSCAssert([QTPreferences.sharedPreferences.snapshot[QTPreferencePasteLearningEnabled] boolValue], @"Default on");
        recordLearning(controller);

        // 验收：⌘V 后光标前出现「李政霖今天去开会」→ lizhenglin 第 1 位是李政霖。
        // #38 人名候选可能已把它放在第 2–3 位；学习前它不能是第 1 位。
        NSCAssert(![firstCandidate(controller, client, @"lizhenglin") isEqualToString:@"李政霖"], @"李政霖 must not be first initially");
        NSCAssert(!typable(controller, client, @"kuangjilan", @"邝霁岚"), @"Fixture: 邝霁岚 is not typable initially");
        [client.committed appendString:@"会议通知："];
        paste(controller, client, @"李政霖今天去开会", YES);
        NSString *first = firstCandidate(controller, client, @"lizhenglin");
        NSCAssert([first isEqualToString:@"李政霖"], @"李政霖 first after paste, got %@ (calls %@)", first, QTLearnCalls);
        NSCAssert(![learnedWords() containsObject:@"今天"] && ![learnedWords() containsObject:@"开会"],
                  @"Typable words are not learned: %@", QTLearnCalls);
        // 邝霁岚这类打不出的词学进去。
        [QTLearnCalls removeAllObjects];
        paste(controller, client, @"请联系邝霁岚。", NO);
        NSCAssert([learnedWords() isEqual:@[@"邝霁岚"]], @"邝霁岚 learned: %@", QTLearnCalls);
        NSCAssert(typable(controller, client, @"kuangjilan", @"邝霁岚"), @"邝霁岚 typable after paste");
        // 已能打出的不学。
        [QTLearnCalls removeAllObjects];
        paste(controller, client, @"今天天气很好，我们去开会吧", NO);
        NSCAssert(QTLearnCalls.count > 0 && learnedWords().count == 0, @"Typable words are not learned: %@", QTLearnCalls);

        // 不学的情况：都拿同一个打不出的名字。
        NSString *name = @"滕翊璇", *namePinyin = @"tengyixuan";
        NSCAssert(!typable(controller, client, namePinyin, name), @"Fixture: %@ is not typable initially", name);
        NSString *pasted = [@"联系人" stringByAppendingString:name];
        [QTLearnCalls removeAllObjects];
        setPreference(QTPreferencePasteLearningEnabled, NO);
        paste(controller, client, pasted, NO);
        NSCAssert(!QTLearnCalls.count, @"Setting off: nothing learned");
        setPreference(QTPreferencePasteLearningEnabled, YES);
        setPreference(QTPreferenceLearningEnabled, NO);
        paste(controller, client, pasted, NO);
        NSCAssert(!QTLearnCalls.count, @"Learning paused: nothing learned");
        setPreference(QTPreferenceLearningEnabled, YES);
        QTTestSecureInput = YES;
        paste(controller, client, pasted, NO);
        NSCAssert(!QTLearnCalls.count, @"Secure input: nothing learned");
        QTTestSecureInput = NO;
        [controller setValue:@"com.example.otty" forKey:@"applicationID"];
        paste(controller, client, pasted, NO);
        NSCAssert(!QTLearnCalls.count, @"Terminal app: nothing learned");
        [controller setValue:nil forKey:@"applicationID"];
        // ⌘V 之后、App 粘贴之前又按了键：放弃。
        NSCAssert(!sendKey(controller, client, @"v", kVK_ANSI_V, NSEventModifierFlagCommand), @"⌘V goes to the app");
        sendKey(controller, client, @"\x1c", kVK_LeftArrow, 0);
        [client.committed appendString:pasted];
        spin(0.8);
        NSCAssert(!QTLearnCalls.count, @"Another key before the paste lands: nothing learned");
        // ⌘⇧V、⌘C 不算。
        NSCAssert(!sendKey(controller, client, @"v", kVK_ANSI_V, NSEventModifierFlagCommand | NSEventModifierFlagShift), @"⌘⇧V passes");
        [client.committed appendString:pasted];
        spin(0.8);
        NSCAssert(!QTLearnCalls.count, @"⌘⇧V is not a plain paste");
        // 只粘了 1 个字：不学。
        paste(controller, client, @"璇", NO);
        NSCAssert(!QTLearnCalls.count, @"One character is below the minimum");
        // App 没粘贴（光标没动）：看到 1.5 秒，不学。
        NSCAssert(!sendKey(controller, client, @"v", kVK_ANSI_V, NSEventModifierFlagCommand), @"⌘V goes to the app");
        spin(0.8);
        NSCAssert([[controller valueForKey:@"pasteLearning"] hasPendingPaste], @"Still checking at 0.8 s");
        spin(1.0);
        NSCAssert(!QTLearnCalls.count && ![[controller valueForKey:@"pasteLearning"] hasPendingPaste], @"Unchanged caret: give up");

        // #47：App 1.0 秒后才更新光标（微信、浏览器常见）：照样学到。
        NSCAssert(![firstCandidate(controller, client, @"lingshijie") isEqualToString:@"凌仕杰"], @"Fixture: 凌仕杰 is not first initially");
        NSCAssert(!sendKey(controller, client, @"v", kVK_ANSI_V, NSEventModifierFlagCommand), @"⌘V goes to the app");
        spin(0.85);
        [client.committed appendString:@"凌仕杰"];
        spin(1.0);
        first = firstCandidate(controller, client, @"lingshijie");
        NSCAssert([first isEqualToString:@"凌仕杰"], @"Late cursor update still learns, got %@ (calls %@)", first, QTLearnCalls);
        [QTLearnCalls removeAllObjects];
        // #47：⌘V 后马上打字（定时核对还没轮到）：按键到来时先核对，光标已后移就学。
        NSCAssert(![firstCandidate(controller, client, @"lingshilin") isEqualToString:@"凌仕霖"], @"Fixture: 凌仕霖 is not first initially");
        NSCAssert(!sendKey(controller, client, @"v", kVK_ANSI_V, NSEventModifierFlagCommand), @"⌘V goes to the app");
        [client.committed appendString:@"凌仕霖"];
        sendKey(controller, client, @"\x1c", kVK_LeftArrow, 0);
        NSCAssert(![[controller valueForKey:@"pasteLearning"] hasPendingPaste], @"Checked at the next key");
        spin(0.3);
        first = firstCandidate(controller, client, @"lingshilin");
        NSCAssert([first isEqualToString:@"凌仕霖"], @"Next-key check learns, got %@ (calls %@)", first, QTLearnCalls);
        [QTLearnCalls removeAllObjects];
        [controller deactivateServer:client];

        // 读不到文字的 App：什么都不做。
        QTOpaqueClient *opaque = [QTOpaqueClient new];
        QTInputController *opaqueController = [[QTInputController alloc] initWithServer:nil delegate:nil client:opaque];
        [opaqueController activateServer:opaque];
        recordLearning(opaqueController);
        paste(opaqueController, opaque, pasted, NO);
        NSCAssert(!QTLearnCalls.count, @"Unreadable client: nothing learned");
        [opaqueController deactivateServer:opaque];
        // 上面都没学进去。
        [controller activateServer:client];
        NSCAssert(!typable(controller, client, namePinyin, name), @"%@ still not learned", name);
        [controller deactivateServer:client];
        [engine stop];
        puts("PASS: #37 paste learning end to end: 李政霖 first after paste, 邝霁岚 learned, typable words skipped; "
             "off / paused / secure input / terminal / unreadable / interrupted / ⌘⇧V / too short / no paste learn nothing; "
             "#47 1.0 s late cursor and next-key check learn");
    }
    return 0;
}
