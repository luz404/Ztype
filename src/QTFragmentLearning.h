#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// #41：分开打的字，下次能整串打出。
// 记最近一串紧挨着上屏的中文片段（最多 4 个字），每段带文字、打的拼音、按字拆好的
// 音节（拆不出时未知）、是否被删过字。退格从链尾去掉一个字。读得准的 App 每次接链前读输入框
// 核对「链里的字 + 新片段」正好在光标前面。#47：读不准的 App（微信、浏览器：不能读、光标
// NSNotFound、读到的不是刚上屏的字）改用输入法自己的上屏记录组链——同一个 client、相邻两次
// 上屏 15 秒以内；方向键、鼠标、换输入框、⌘ 组合键、回车 / Tab / Esc 由输入控制器断链；交给 App
// 的退格按删一个字记。链断开时（标点、空格、回车、点鼠标、切走、方向键、停顿……）学最后的整条：
// 2～4 个字、至少 2 段、至少一段是单字或删过字的词（两个完整的词不合）。链要超过 4 个字时，
// 先学已经成立的那条（4 个单字时再学前 3 个字），从新片段重新开始。只在内存里，不落盘。
// Rime 持久化学到的词（QTRimeEngine learnSegments:recordRecent:，合起来的拼音第 1 位已经是它就不学）。
// 诊断日志 subsystem com.quiettype.inputmethod / category fragment，只记步骤和数量。
@interface QTFragmentLearning : NSObject
// 测试钩子：默认 systemUptime。
@property(nonatomic, copy, nullable) NSTimeInterval (^clock)(void);
// 作废，不学（学习关掉、会话失效、⌥/⌘退格、向前删除）。
- (void)reset;
// 链断开：满足条件就学一次，然后清空。
- (void)finishWithClient:(nullable id)client;
// 上屏后调用。preedit 是选词那一刻 Rime 的未上屏拼音（带 ' 分隔），用来按字拆音节。
- (void)observeCommittedText:(NSString *)text displayedText:(NSString *)displayedText
                       input:(NSString *)input preedit:(nullable NSString *)preedit client:(nullable id)client;
// 输入法自己确认删掉了刚上屏的最后一个字（3 秒内的撤销上屏）。
- (void)observeConfirmedBackspaceInClient:(nullable id)client;
// 组合为空时的退格交给了 App：按删掉一个字记账；读得准的 App 下次上屏或学之前读输入框核对。
- (void)observeBackspacePassedToClient:(nullable id)client;
// 链停顿太久（读得准 30 秒、上屏记录 15 秒）：下一次按键前该结束它、学掉。
@property(nonatomic, readonly, getter=isIdle) BOOL idle;
// 测试用：链是否在「信任上屏记录」模式。
@property(nonatomic, readonly) BOOL trusted;
// 测试用：链里现在的字。
@property(nonatomic, readonly) NSString *chainText;
@end

NS_ASSUME_NONNULL_END
