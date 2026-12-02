#import <Foundation/Foundation.h>

// Bounded, immutable checkpoint belonging to exactly one memory instance.
// Entries and timestamps are private; a checkpoint is not a serialized export.
@interface QTSelectionMemorySnapshot : NSObject
@property(nonatomic, copy, readonly) NSString *revision;
@end

@interface QTSelectionMemory : NSObject
@property(nonatomic, copy, readonly) NSString *revision;
@property(nonatomic, copy, readonly) NSString *serializedChoices;
// #94 热度账本（每行「字母\t词\t最后一次选时的热度\t最后一次选的时间\t次数」，见 QTSelectionMemory.m），
// 和 serializedChoices 同一个 revision。Lua 用 now（宿主时钟，秒）现算热不热。
@property(nonatomic, copy, readonly) NSString *serializedHeat;
@property(nonatomic, readonly) NSTimeInterval now;
- (instancetype)initWithPath:(NSString *)path;
// #73 测试钩子：clock 返回「现在」（秒，1970 起），nil = 系统时间。
- (instancetype)initWithPath:(NSString *)path clock:(NSTimeInterval (^)(void))clock;
- (void)removeText:(NSString *)text input:(NSString *)input;
- (void)recordText:(NSString *)text input:(NSString *)input;
// #66：pattern 是选中候选的音节长度（"3,2,4,4"），键变成「字母|长度」；同一串字母只留一条，
// 改选别的就替换。pattern 为 nil 或长度对不上字母数时退回只用字母的旧键。
- (void)recordText:(NSString *)text input:(NSString *)input pattern:(NSString *)pattern;
// #94：heat=NO 只记最近选择、不进热度账本（分字 / 粘贴 / 相邻上屏推出来的词不是用户在候选里点的，照 #48 次数规则排）。
- (void)recordText:(NSString *)text input:(NSString *)input pattern:(NSString *)pattern heat:(BOOL)heat;
- (QTSelectionMemorySnapshot *)snapshot;
// Compare-and-restore: any intervening write/forget/expiry rejects restoration.
// Restores previous choices AND their original timestamps, including entries
// displaced by the bounded capacity. NO also means an atomic disk write failed;
// in that case the current in-memory state is left untouched.
- (BOOL)restoreSnapshot:(QTSelectionMemorySnapshot *)snapshot ifCurrentRevision:(NSString *)revision;
@end

// #57 记住改过的错：<用户目录>/quiettype_corrections.json（0600，原子写）。
// 记「打错的拼音（去掉 ' 和空格）→ 当时选中的纠错候选」；最多 512 条，90 天没用过的删掉。
// #73：按「在几天里改过」和距上次多久衰减（QTSelectionMemory.m 文件头），过了有效期的不交给 Lua。
// serialized 交给 Lua（quiet_learned_correction）：每行 <输入>\t<词>\n。
@interface QTCorrectionMemory : NSObject
@property(nonatomic, copy, readonly) NSString *revision;
@property(nonatomic, copy, readonly) NSString *serialized;
- (instancetype)initWithPath:(NSString *)path;
- (instancetype)initWithPath:(NSString *)path clock:(NSTimeInterval (^)(void))clock;
- (BOOL)recordText:(NSString *)text input:(NSString *)input;
- (void)removeText:(NSString *)text input:(NSString *)input;
// 撤销最近选词用：拿一份当前记录；只有中间没有别的写入（revision 没变）才能放回。
- (NSDictionary *)entriesSnapshot;
- (BOOL)restoreEntries:(NSDictionary *)entries ifCurrentRevision:(NSString *)revision;
@end

// #45 英文常用词：<用户目录>/quiettype_english.json（0600）。只记词、次数、最近时间、
// 是否原样上屏，和「前缀连选」（在 ag 下连着选了 agent 几次）；不记 App、前后文。
// 最多 1000 个词、180 天没用过的删掉；前缀连选最多 512 条。
// serialized 交给 Lua（quiet_english_learned）：只放够格的词（选过 ≥2 次）和连选 ≥2 的前缀。
@interface QTEnglishMemory : NSObject
@property(nonatomic, copy, readonly) NSString *revision;
@property(nonatomic, copy, readonly) NSString *serialized;
// 测试钩子：默认当前时间（秒，1970 起）。
@property(nonatomic, copy) NSTimeInterval (^clock)(void);
- (instancetype)initWithPath:(NSString *)path;
// 2～32 个字符、字母开头、只有字母数字和 . + - # 及中间单个空格（词库里的多词短语）。
+ (BOOL)isEnglishWord:(NSString *)text;
// 上屏了一个英文词。input 是当时打的字母；raw = 回车原样上屏的字母。返回是否记下。
- (BOOL)recordWord:(NSString *)text input:(NSString *)input raw:(BOOL)raw;
// 在这串字母下选了别的（中文等）：清掉这个前缀的连选。
- (void)clearStreakForInput:(NSString *)input;
// 候选上「遗忘」。
- (void)removeWord:(NSString *)text;
@end
