#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// #44 纠错提示：解析引擎（lua/quiet_correction_hint.lua）写在候选 comment 里的标记，
// 逐音节对齐「打的字母」和「正确拼音」，生成候选框拼音行要显示的富文本。
// 全是纯函数，不碰引擎，单测见 tests/pinyin_correction_test.m。
//
// 标记：\x1E QTP1 \t 起点 \t 终点 \t 打的分段 \t 正确音节 \t flags \x1F 原来的 comment
// 起点 / 终点：候选在原始输入里的字节位置；分段和音节用 ' 隔开；
// flags：a = 允许简拼（只打声母），c = 最后一个音节允许补全，- = 都不允许（读音纠错）。
@interface QTPinyinCorrectionHint : NSObject
@property(nonatomic, readonly) NSUInteger start;
@property(nonatomic, readonly) NSUInteger end;
@property(nonatomic, readonly, copy) NSArray<NSString *> *typed;
@property(nonatomic, readonly, copy) NSArray<NSString *> *correct;
@property(nonatomic, readonly, copy) NSString *flags;
@end

// 去掉 comment 开头的标记，返回剩下给人看的部分。标记格式不对也会去掉（绝不显示出来），
// 只是 *hint 为 nil。没有标记时原样返回。
FOUNDATION_EXPORT NSString *QTPinyinCorrectionStripComment(NSString *comment, QTPinyinCorrectionHint *_Nullable *_Nullable hint);

// 这个音节算不算「没打错」：一样、ü/v 互换、按 flags 允许的简拼 / 末尾补全。和 Lua 同一套规则。
FOUNDATION_EXPORT BOOL QTPinyinSyllableAcceptable(NSString *typed, NSString *correct, BOOL last, NSString *flags);

// 把打的音节对齐到正确音节：多打 / 打错的字母标 @"wrong"，补出来的字母标 @"missing"
// （QTPinyinMarkAttribute）；打错按「划掉错的 + 补上对的」，对调按「多一个 + 少一个」。
// 编辑超过 2 步就认为对不上，返回 nil。显示时 v 按方案的 preedit_format 写成 ü / u。
FOUNDATION_EXPORT NSAttributedString *_Nullable QTPinyinAlignSyllable(NSString *typed, NSString *correct);

// 整个候选的拼音段（音节之间 '）；没有要标的或有音节对不上时返回 nil（宁可不标，不能标错）。
FOUNDATION_EXPORT NSAttributedString *_Nullable QTPinyinCorrectionSegment(QTPinyinCorrectionHint *hint);

// 拼音行 = 已选好的中文（preedit 里 sel_start 之前）+ 这个候选的拼音段 + 原始输入里候选后面的字母。
// rawInput 是 get_input 的整串；对不上时返回 nil。
FOUNDATION_EXPORT NSAttributedString *_Nullable QTPinyinCorrectionRow(QTPinyinCorrectionHint *hint,
                                                                     NSString *convertedPrefix, NSString *rawInput);

NS_ASSUME_NONNULL_END
