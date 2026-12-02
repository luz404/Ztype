#import <Foundation/Foundation.h>
#import "QTRimeEngine.h"

NS_ASSUME_NONNULL_BEGIN

// #37：从粘贴进输入框的文字里学新词。
// 用户按 ⌘V（照常交给 App）时记下输入框的光标位置和光标前几个字；随后在 0、0.1、0.3、0.6、
// 1.0、1.5 秒再读光标，下一次按键到来时也先核对一次（#47：微信、浏览器光标更新慢）：
// 光标正好后移了 n 个字（2～2000）、前面的字没变，就用 IMKTextInput 读出这 n 个字（和 #41 片段链核对用的是同一套读法）。不读剪贴板。
// 读出的文字当场切词（CFStringTokenizer），只留下候选词，原文立即丢掉，不写盘、不进日志。
// 候选词：连续 2～4 个单字拼成的串（人名、生僻药名常被切成单字）+ 2～6 字的整词。
// 每个词按字配好拼音，交给 QTRimeEngine learnSegments:recordRecent:NO skipIfRankedWithin:
// 整词用它的拼音打、前 9 个候选里已经有的不学；单字串（人名等）已经排第 1 的不学
// （#38 人名候选常把没学过的名字排在第 2–3 位）。每轮主循环只学 1 个，每次粘贴最多学 10 个。
// 读不到输入框的 App（终端、Otty 等）什么都不做。
@interface QTPasteLearning : NSObject
// 每次动作前都问一次：设置开着、记住选词习惯（没暂停学习）、没开安全输入……。nil 视为不允许。
@property(nonatomic, copy, nullable) BOOL (^allowed)(void);
// 测试钩子：默认 delay<=0 用 dispatch_async 到主队列，否则 dispatch_after。
@property(nonatomic, copy, nullable) void (^scheduler)(NSTimeInterval delay, dispatch_block_t block);
// 测试钩子：默认调用 QTRimeEngine learnSegments:recordRecent:NO skipIfRankedWithin:rank。
@property(nonatomic, copy, nullable) QTSegmentLearning (^learner)(NSArray<NSArray<NSString *> *> *segments, NSUInteger rank);

// 从一段文字里挑候选词：每项 @[词, @[每个字的拼音], @(排第几以内算已会)]，去重，单字串在前、整词在后，最多 limit 个。
+ (NSArray<NSArray *> *)candidatesFromText:(NSString *)text limit:(NSUInteger)limit;
// 词 + 每字拼音 → learnSegments 的参数（每字一段）。
+ (NSArray<NSArray<NSString *> *> *)segmentsForWord:(NSString *)word syllables:(NSArray<NSString *> *)syllables;

// #77：读光标（选区起点）前最多 limit 个字（UTF-16 码元，不切断代理对 / 组合字符），读法和上面的粘贴核对一样。
// 读不到（App 不支持、抛异常、长度对不上）返回 nil；光标在开头返回 @""。只读、不存，调用方自己判断安全输入 / 终端。
+ (nullable NSString *)textBeforeCursorInClient:(nullable id)client limit:(NSUInteger)limit;

// 用户按了纯 ⌘V（按键照常交给 App）。client 读不到就什么都不做。
- (void)observePasteInClient:(nullable id)client;
// 点鼠标、切走：放弃还没核对完的这次粘贴（已经排队的词照常学）。
- (void)cancelPendingPaste;
// 下一次按键到来时：先核对一次（光标已经后移就照常学），光标还没动才放弃。
- (void)checkPendingPasteBeforeKey;
// 清空一切（含排队的词）。
- (void)reset;
// 测试用。
@property(nonatomic, readonly) BOOL hasPendingPaste;
@property(nonatomic, readonly) NSUInteger queuedCount;
@end

NS_ASSUME_NONNULL_END
