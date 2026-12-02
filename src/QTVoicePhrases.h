#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// 语音识别结果的近音纠错：识别出的一段和内置古诗文 / 成语（或用户的长词）读音很像、字大半相同时，换成原句。
// 例：「先帝创业未完而中道不殂」→「先帝创业未半而中道崩殂」，「克舟求见」→「刻舟求剑」。
// 数据是 Resources/Voice/voice_phrases.txt（tools/voice-phrases/build.swift 生成）。
// 防误改：识别结果本身已是正经词的不改；只差半句、两头读音对不上的不改；成语要读音几乎一样。
@interface QTVoicePhraseMatcher : NSObject
- (nullable instancetype)initWithContentsOfFile:(NSString *)path;
// 用一组短语（用户词库里 6 个字以上的词）建一个小的匹配器。
- (instancetype)initWithPhrases:(NSArray<NSString *> *)phrases;
@property(nonatomic, readonly) NSUInteger unitCount;
// log 里记「原文 → 改成」。
- (NSString *)correctText:(NSString *)text log:(nullable NSMutableArray<NSString *> *)log;

// 输入法用：后台加载一次包里的数据；没加载完时 sharedMatcher 是 nil（这时不纠错）。
+ (void)loadSharedInBackground;
@property(class, nonatomic, readonly, nullable) QTVoicePhraseMatcher *sharedMatcher;
+ (void)setSharedMatcher:(nullable QTVoicePhraseMatcher *)matcher;   // 测试用
@end

// 先用内置名句库，再用词库里的长词（6–28 字）。
FOUNDATION_EXPORT NSString *QTVoiceFixPhrases(NSString *text, NSArray<NSString *> *lexicon);

NS_ASSUME_NONNULL_END
