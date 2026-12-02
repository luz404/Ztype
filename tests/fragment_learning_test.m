// #41 片段链（纯逻辑）：假输入框 + 假引擎，记录 learnSegments 收到的参数。
#import <Cocoa/Cocoa.h>
#import "../src/QTRimeEngine.h"

@interface QTRecordingEngine : NSObject
@property(nonatomic, strong) NSMutableArray<NSArray *> *calls;
+ (instancetype)sharedEngine;
- (QTSegmentLearning)learnSegments:(NSArray *)segments recordRecent:(BOOL)recordRecent;
@end
@implementation QTRecordingEngine
+ (instancetype)sharedEngine {
    static QTRecordingEngine *engine;
    if (!engine) { engine = [self new]; engine.calls = [NSMutableArray array]; }
    return engine;
}
- (QTSegmentLearning)learnSegments:(NSArray *)segments recordRecent:(BOOL)recordRecent {
    NSCAssert(recordRecent, @"#41 writes the recent choice like adjacent learning did");
    [_calls addObject:segments];
    return QTSegmentLearningLearned;
}
@end
#define QTRimeEngine QTRecordingEngine
#import "../src/QTFragmentLearning.m"
#undef QTRimeEngine

// #47 读不准的 App（微信、浏览器）的几种样子。
typedef NS_ENUM(NSInteger, QTClientReading) {
    QTClientReadable,     // 读得准
    QTClientNoText,       // 有光标，没有 attributedSubstringFromRange
    QTClientNoCaret,      // selectedRange 是 NSNotFound
    QTClientStaleCaret,   // 光标一直不更新（停在 0）
};
@interface QTContextClient : NSObject
@property(nonatomic, strong) NSMutableString *text;
@property(nonatomic) BOOL unavailable;
@property(nonatomic) QTClientReading reading;
- (NSRange)selectedRange;
- (NSAttributedString *)attributedSubstringFromRange:(NSRange)range;
@end
@implementation QTContextClient
- (instancetype)init { if ((self = [super init])) _text = [NSMutableString string]; return self; }
- (BOOL)respondsToSelector:(SEL)selector {
    if (_reading == QTClientNoText && selector == @selector(attributedSubstringFromRange:)) return NO;
    return [super respondsToSelector:selector];
}
- (NSRange)selectedRange {
    if (_reading == QTClientNoCaret) return NSMakeRange(NSNotFound, 0);
    if (_reading == QTClientStaleCaret) return NSMakeRange(0, 0);
    return NSMakeRange(_text.length, 0);
}
- (NSAttributedString *)attributedSubstringFromRange:(NSRange)range {
    if (_unavailable || NSMaxRange(range) > _text.length) return nil;
    return [[NSAttributedString alloc] initWithString:[_text substringWithRange:range]];
}
@end

static NSTimeInterval QTNow;
static QTFragmentLearning *QTNewLearner(void) {
    QTFragmentLearning *learner = [QTFragmentLearning new];
    learner.clock = ^NSTimeInterval { return QTNow; };
    return learner;
}
static void commit(QTFragmentLearning *learner, QTContextClient *client, NSString *text, NSString *input, NSString *preedit) {
    [client.text appendString:text];
    [learner observeCommittedText:text displayedText:text input:input preedit:preedit client:client];
    QTNow += 2;
}
static void appBackspace(QTFragmentLearning *learner, QTContextClient *client) {
    [learner observeBackspacePassedToClient:client];
    [client.text deleteCharactersInRange:NSMakeRange(client.text.length - 1, 1)];
}
static NSString *describe(NSArray *segments) {
    NSMutableArray *parts = [NSMutableArray array];
    for (NSArray *segment in segments) [parts addObject:[NSString stringWithFormat:@"%@/%@", segment[0], segment[1]]];
    return [parts componentsJoinedByString:@" "];
}
static NSArray *takeCalls(void) {
    NSArray *calls = [QTRecordingEngine.sharedEngine.calls copy];
    [QTRecordingEngine.sharedEngine.calls removeAllObjects];
    return calls;
}

int main(void) {
    @autoreleasepool {
        // 验收：李 → 政绩 → 退格（交给 App）→ 霖 → 。断链 → 学 [李/li, 政/zheng, 霖/lin]，只学一次。
        QTFragmentLearning *learner = QTNewLearner();
        QTContextClient *client = [QTContextClient new];
        commit(learner, client, @"李", @"li", @"li");
        commit(learner, client, @"政绩", @"zhengji", @"zheng'ji");
        appBackspace(learner, client);
        commit(learner, client, @"霖", @"lin", @"lin");
        NSCAssert(takeCalls().count == 0, @"Nothing learned while the chain is still open");
        commit(learner, client, @"。", @"", @"");
        NSArray *calls = takeCalls();
        NSCAssert(calls.count == 1 && [describe(calls[0]) isEqualToString:@"李/li 政/zheng 霖/lin"], @"Acceptance chain: %@", calls);
        [learner finishWithClient:client];
        NSCAssert(takeCalls().count == 0, @"Learned only once");

        // 同上，但 3 秒内退格走「撤销上屏」（输入法自己确认删掉了），断链用切走。
        learner = QTNewLearner(); client = [QTContextClient new];
        commit(learner, client, @"李", @"li", @"li");
        commit(learner, client, @"政绩", @"zhengji", @"zheng'ji");
        [client.text deleteCharactersInRange:NSMakeRange(client.text.length - 1, 1)];
        [learner observeConfirmedBackspaceInClient:client];
        commit(learner, client, @"霖", @"lin", @"lin");
        [learner finishWithClient:client];
        calls = takeCalls();
        NSCAssert(calls.count == 1 && [describe(calls[0]) isEqualToString:@"李/li 政/zheng 霖/lin"], @"Undo-path chain: %@", calls);

        // 两个完整的词不合。
        learner = QTNewLearner(); client = [QTContextClient new];
        commit(learner, client, @"你好", @"nihao", @"ni'hao");
        commit(learner, client, @"世界", @"shijie", @"shi'jie");
        [learner finishWithClient:client];
        NSCAssert(takeCalls().count == 0, @"Two complete words are not merged");

        // #47：超过 4 个字不再整条丢弃：先学已成立的 4 字链，再学前 3 个字，从「了」重新开始。
        learner = QTNewLearner(); client = [QTContextClient new];
        for (NSArray *item in @[@[@"李", @"li"], @[@"政", @"zheng"], @[@"霖", @"lin"], @[@"说", @"shuo"], @[@"了", @"le"]])
            commit(learner, client, item[0], item[1], item[1]);
        calls = takeCalls();
        NSCAssert(calls.count == 2 && [describe(calls[0]) isEqualToString:@"李/li 政/zheng 霖/lin 说/shuo"] &&
                  [describe(calls[1]) isEqualToString:@"李/li 政/zheng 霖/lin"], @"Over 4 characters: %@", calls);
        NSCAssert([learner.chainText isEqualToString:@"了"], @"Restarts from the new fragment: %@", learner.chainText);
        [learner finishWithClient:client];
        NSCAssert(takeCalls().count == 0, @"A lone trailing character is not learned");

        // 拼好的词后面紧跟一个完整的词：学前面那条。
        learner = QTNewLearner(); client = [QTContextClient new];
        commit(learner, client, @"李", @"li", @"li");
        commit(learner, client, @"政", @"zheng", @"zheng");
        commit(learner, client, @"霖", @"lin", @"lin");
        commit(learner, client, @"说了", @"shuole", @"shuo'le");
        calls = takeCalls();
        NSCAssert(calls.count == 1 && [describe(calls[0]) isEqualToString:@"李/li 政/zheng 霖/lin"], @"Word boundary: %@", calls);
        [learner finishWithClient:client];
        NSCAssert(takeCalls().count == 0, @"The trailing word alone is not learned");

        // 相隔 31 秒：旧链（李政）结束，霖重新开始，不会学成李政霖。
        learner = QTNewLearner(); client = [QTContextClient new];
        commit(learner, client, @"李", @"li", @"li");
        commit(learner, client, @"政", @"zheng", @"zheng");
        QTNow += 31;
        commit(learner, client, @"霖", @"lin", @"lin");
        calls = takeCalls();
        NSCAssert(calls.count == 1 && [describe(calls[0]) isEqualToString:@"李/li 政/zheng"], @"Gap ends the old chain: %@", calls);
        [learner finishWithClient:client];
        NSCAssert(takeCalls().count == 0, @"A lone character is not learned");

        // 30 秒以内仍算连着打。
        learner = QTNewLearner(); client = [QTContextClient new];
        commit(learner, client, @"李", @"li", @"li");
        QTNow += 27;
        commit(learner, client, @"霖", @"lin", @"lin");
        [learner finishWithClient:client];
        NSCAssert(takeCalls().count == 1, @"Within 30 seconds the chain continues");

        // 换输入框、⌥退格（作废）、内容对不上、退格没真删：都不学李政霖。
        // （以前的场景 2「读不到输入框」#47 起改用上屏记录接链，见后面。）
        for (NSUInteger scenario = 0; scenario < 5; ++scenario) {
            if (scenario == 2) continue;
            learner = QTNewLearner(); client = [QTContextClient new];
            commit(learner, client, @"李", @"li", @"li");
            commit(learner, client, @"政", @"zheng", @"zheng");
            if (scenario == 0) {
                QTContextClient *other = [QTContextClient new];
                [other.text appendString:client.text]; client = other;
            } else if (scenario == 1) {
                [learner reset];
            } else if (scenario == 2) {
                client.unavailable = YES;
            } else if (scenario == 3) {
                [client.text appendString:@"了"]; // App 自己补全了一个字
            } else {
                [learner observeBackspacePassedToClient:client]; // 退格其实没删
            }
            NSArray *before = takeCalls();
            commit(learner, client, @"霖", @"lin", @"lin");
            [learner finishWithClient:client];
            calls = [before arrayByAddingObjectsFromArray:takeCalls()];
            for (NSArray *call in calls)
                NSCAssert(![describe(call) containsString:@"霖"], @"Scenario %lu must not learn across the break: %@",
                          (unsigned long)scenario, calls);
        }

        // 交给 App 的退格还没被核对，链就断了：学之前读输入框，App 没删就不学。
        learner = QTNewLearner(); client = [QTContextClient new];
        commit(learner, client, @"李", @"li", @"li");
        commit(learner, client, @"政", @"zheng", @"zheng");
        commit(learner, client, @"霖", @"lin", @"lin");
        [learner observeBackspacePassedToClient:client];
        [learner finishWithClient:client];
        NSCAssert(takeCalls().count == 0, @"Unverified Backspace that did not delete must not learn");
        learner = QTNewLearner(); client = [QTContextClient new];
        commit(learner, client, @"李", @"li", @"li");
        commit(learner, client, @"政", @"zheng", @"zheng");
        commit(learner, client, @"霖", @"lin", @"lin");
        appBackspace(learner, client);
        [learner finishWithClient:client];
        calls = takeCalls();
        NSCAssert(calls.count == 1 && [describe(calls[0]) isEqualToString:@"李/li 政/zheng"], @"Verified Backspace: %@", calls);

        // 拼音拆不出（先选「李」再选「政」，preedit 混着汉字）的词被删字：整条作废。
        learner = QTNewLearner(); client = [QTContextClient new];
        commit(learner, client, @"王", @"wang", @"wang");
        commit(learner, client, @"李政", @"lizheng", @"李zheng");
        appBackspace(learner, client);
        commit(learner, client, @"霖", @"lin", @"lin");
        [learner finishWithClient:client];
        NSCAssert(takeCalls().count == 0, @"Unknown syllables cannot be trimmed");

        // 拼音拆不出但没删字：整段用原始字母教。
        learner = QTNewLearner(); client = [QTContextClient new];
        commit(learner, client, @"王", @"wang", @"wang");
        commit(learner, client, @"李政", @"lizheng", @"李zheng");
        [learner finishWithClient:client];
        calls = takeCalls();
        NSCAssert(calls.count == 1 && [describe(calls[0]) isEqualToString:@"王/wang 李政/lizheng"], @"Raw input segment: %@", calls);

        // 繁体显示：核对用显示的字，教用简体。
        learner = QTNewLearner(); client = [QTContextClient new];
        [client.text appendString:@"李"]; [learner observeCommittedText:@"李" displayedText:@"李" input:@"li" preedit:@"li" client:client];
        [client.text appendString:@"龍"]; [learner observeCommittedText:@"龙" displayedText:@"龍" input:@"long" preedit:@"long" client:client];
        [learner finishWithClient:client];
        calls = takeCalls();
        NSCAssert(calls.count == 1 && [describe(calls[0]) isEqualToString:@"李/li 龙/long"], @"Traditional display: %@", calls);

        // ===== #47：输入框读不准（微信、浏览器）时改用输入法自己的上屏记录 =====
        for (QTClientReading reading = QTClientNoText; reading <= QTClientStaleCaret; ++reading) {
            // 凌 → 仕 → 杰 → 。：学 凌/ling 仕/shi 杰/jie。
            learner = QTNewLearner(); client = [QTContextClient new]; client.reading = reading;
            commit(learner, client, @"凌", @"ling", @"ling");
            NSCAssert(learner.trusted, @"Unreliable text field switches to the commit record (%ld)", (long)reading);
            commit(learner, client, @"仕", @"shi", @"shi");
            commit(learner, client, @"杰", @"jie", @"jie");
            NSCAssert(takeCalls().count == 0, @"Nothing learned while the chain is open");
            commit(learner, client, @"。", @"", @"");
            calls = takeCalls();
            NSCAssert(calls.count == 1 && [describe(calls[0]) isEqualToString:@"凌/ling 仕/shi 杰/jie"],
                      @"Unreliable field (%ld) still learns 凌仕杰: %@", (long)reading, calls);

            // 停顿超过 15 秒：链空闲，下一次按键前结束、学掉；15 秒内还算连着。
            learner = QTNewLearner(); client = [QTContextClient new]; client.reading = reading;
            commit(learner, client, @"凌", @"ling", @"ling");
            QTNow += 12;
            commit(learner, client, @"仕", @"shi", @"shi");
            commit(learner, client, @"杰", @"jie", @"jie");
            NSCAssert(!learner.isIdle, @"Not idle yet");
            QTNow += 14;
            NSCAssert(learner.isIdle, @"Idle after more than 15 seconds");
            [learner finishWithClient:client];
            calls = takeCalls();
            NSCAssert(calls.count == 1 && [describe(calls[0]) isEqualToString:@"凌/ling 仕/shi 杰/jie"], @"Pause learns: %@", calls);

            // 停顿超过 15 秒后接着上屏：旧链（凌仕）学掉，杰重新开始，不学凌仕杰。
            learner = QTNewLearner(); client = [QTContextClient new]; client.reading = reading;
            commit(learner, client, @"凌", @"ling", @"ling");
            commit(learner, client, @"仕", @"shi", @"shi");
            QTNow += 16;
            commit(learner, client, @"杰", @"jie", @"jie");
            calls = takeCalls();
            NSCAssert(calls.count == 1 && [describe(calls[0]) isEqualToString:@"凌/ling 仕/shi"], @"16 s gap ends the chain: %@", calls);
            [learner finishWithClient:client];
            NSCAssert(takeCalls().count == 0, @"A lone character is not learned");

            // 凌 → 仕 → 杰 → 说 → 了（超过 4 个字）：学凌仕杰说和凌仕杰，从「了」重新开始。
            learner = QTNewLearner(); client = [QTContextClient new]; client.reading = reading;
            for (NSArray *item in @[@[@"凌", @"ling"], @[@"仕", @"shi"], @[@"杰", @"jie"], @[@"说", @"shuo"], @[@"了", @"le"]])
                commit(learner, client, item[0], item[1], item[1]);
            calls = takeCalls();
            NSCAssert(calls.count == 2 && [describe(calls[1]) isEqualToString:@"凌/ling 仕/shi 杰/jie"], @"Over 4 (%ld): %@", (long)reading, calls);
            NSCAssert([learner.chainText isEqualToString:@"了"] && learner.trusted, @"Restarts from 了");

            // 凌 → 仕 → 杰 → 说 → 退格（交给 App，按删一个字记，不读输入框）→ 。：学凌仕杰。
            learner = QTNewLearner(); client = [QTContextClient new]; client.reading = reading;
            for (NSArray *item in @[@[@"凌", @"ling"], @[@"仕", @"shi"], @[@"杰", @"jie"], @[@"说", @"shuo"]])
                commit(learner, client, item[0], item[1], item[1]);
            appBackspace(learner, client);
            NSCAssert([learner.chainText isEqualToString:@"凌仕杰"], @"Backspace drops one character: %@", learner.chainText);
            commit(learner, client, @"。", @"", @"");
            calls = takeCalls();
            NSCAssert(calls.count == 1 && [describe(calls[0]) isEqualToString:@"凌/ling 仕/shi 杰/jie"], @"Backspace path: %@", calls);

            // 李 → 政绩 → 退格 → 霖：删过字的词照样能合。
            learner = QTNewLearner(); client = [QTContextClient new]; client.reading = reading;
            commit(learner, client, @"李", @"li", @"li");
            commit(learner, client, @"政绩", @"zhengji", @"zheng'ji");
            appBackspace(learner, client);
            commit(learner, client, @"霖", @"lin", @"lin");
            [learner finishWithClient:client];
            calls = takeCalls();
            NSCAssert(calls.count == 1 && [describe(calls[0]) isEqualToString:@"李/li 政/zheng 霖/lin"], @"Trimmed word: %@", calls);

            // 换输入框、作废（⌥退格等）、中间断链（方向键、鼠标由控制器调 finish）：不跨断点合出凌仕杰。
            for (NSUInteger scenario = 0; scenario < 3; ++scenario) {
                learner = QTNewLearner(); client = [QTContextClient new]; client.reading = reading;
                commit(learner, client, @"凌", @"ling", @"ling");
                if (scenario == 0) {
                    QTContextClient *other = [QTContextClient new]; other.reading = reading;
                    [other.text appendString:client.text]; client = other;
                } else if (scenario == 1) {
                    [learner reset];
                } else {
                    [learner finishWithClient:client];
                }
                commit(learner, client, @"仕", @"shi", @"shi");
                commit(learner, client, @"杰", @"jie", @"jie");
                [learner finishWithClient:client];
                calls = takeCalls();
                for (NSArray *call in calls)
                    NSCAssert(![describe(call) containsString:@"凌"], @"Break %lu (%ld) must not join across: %@",
                              (unsigned long)scenario, (long)reading, calls);
            }
        }

        // 先读得准、中途读不准：旧链不丢，接着用上屏记录。
        learner = QTNewLearner(); client = [QTContextClient new];
        commit(learner, client, @"凌", @"ling", @"ling");
        NSCAssert(!learner.trusted, @"Readable field is verified");
        client.reading = QTClientNoText;
        commit(learner, client, @"仕", @"shi", @"shi");
        commit(learner, client, @"杰", @"jie", @"jie");
        [learner finishWithClient:client];
        calls = takeCalls();
        NSCAssert(calls.count == 1 && [describe(calls[0]) isEqualToString:@"凌/ling 仕/shi 杰/jie"], @"Verified then unreliable: %@", calls);
        // 读到的不是刚上屏的字（App 没及时更新）：也改用上屏记录，不作废。
        learner = QTNewLearner(); client = [QTContextClient new];
        commit(learner, client, @"凌", @"ling", @"ling");
        [learner observeCommittedText:@"仕" displayedText:@"仕" input:@"shi" preedit:@"shi" client:client]; // App 还没插进去
        [client.text appendString:@"仕"]; QTNow += 2;
        NSCAssert(learner.trusted, @"Text differs: commit record");
        commit(learner, client, @"杰", @"jie", @"jie");
        [learner finishWithClient:client];
        calls = takeCalls();
        NSCAssert(calls.count == 1 && [describe(calls[0]) isEqualToString:@"凌/ling 仕/shi 杰/jie"], @"Stale text: %@", calls);
        // 读得准的 App 仍核对、仍是 30 秒，不进上屏记录模式。
        learner = QTNewLearner(); client = [QTContextClient new];
        commit(learner, client, @"凌", @"ling", @"ling");
        QTNow += 20;
        NSCAssert(!learner.isIdle && !learner.trusted, @"Readable field keeps the 30 s window");
        commit(learner, client, @"仕", @"shi", @"shi");
        [learner finishWithClient:client];
        NSCAssert(takeCalls().count == 1, @"Readable within 30 s still joins");

        puts("PASS: #47 unreliable text field (no text / NSNotFound caret / stale caret): 凌→仕→杰→。 and pause learn 凌仕杰; "
             "15 s gap; >4 chars learns 凌仕杰说 + 凌仕杰; Backspace drops one char; trimmed word; focus / reset / break do not join; "
             "verified→unreliable keeps the chain; readable keeps 30 s");
        puts("PASS: #41 fragment chain (李→政绩→退格→霖 learns 李/li 政/zheng 霖/lin once; undo-path Backspace; two words not merged; >4 chars learns the qualifying chain; word boundary; 30 s gap; focus/unreadable/mismatch/unverified Backspace; unknown syllables; traditional display)");
    }
}
