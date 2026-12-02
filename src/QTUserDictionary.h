#import <Foundation/Foundation.h>
#include <rime_api.h>

NS_ASSUME_NONNULL_BEGIN

// Operates on an ALREADY initialized Rime instance; never starts/stops it and
// never guesses a user's profile. Call on the same main thread as the engine.
@interface QTUserDictionary : NSObject
- (instancetype)initWithAPI:(RimeApi *)api userDirectory:(NSString *)directory;
+ (nullable NSString *)dictionaryNameForSchema:(NSString *)schema;

// Caller must destroy ALL native sessions, including teaching sessions, before
// export/backup/import; pass every known ID so live sessions are rejected.
// LevelDB itself also rejects a competing open. No method clears composition.
// TSV exports contain text, canonical syllable code, commit count; they omit
// deleted entries and full recency metadata. Return -1 on failure.
- (NSInteger)exportSchema:(NSString *)schema toURL:(NSURL *)url
           activeSessions:(NSArray<NSNumber *> *)sessions error:(NSError **)error;
// Full native .userdb.txt snapshot includes original metadata/tombstones.
// Output must not already exist. This is a native backup, not a schema export.
- (BOOL)backupSchema:(NSString *)schema toURL:(NSURL *)url
      activeSessions:(NSArray<NSNumber *> *)sessions error:(NSError **)error;
// Strictly validated UTF-8 Rime TSV, merged using Rime's max-count semantics.
// Does not replace the existing DB. A native snapshot is made BEFORE mutation.
// backupURL nil = skip the snapshot (later batches of one import that was already backed up).
- (NSInteger)mergeSchema:(NSString *)schema fromURL:(NSURL *)url
               backupURL:(nullable NSURL *)backupURL activeSessions:(NSArray<NSNumber *> *)sessions
                   error:(NSError **)error;
// #91 把一批词的次数改成给定值（可以改小；TSV 三列，次数必须 ≥1）。librime 的 import 只会取大，
// 所以先导入一遍 -1（标成删除：次数变成 -旧值），再导入目标值（max(-旧值, 目标) = 目标）。
// 不改 t（最后选的时间）和 d；文件里没有的词不动。调用前由调用方先做完整备份。返回改了的条数，-1 失败。
- (NSInteger)setCountsForSchema:(NSString *)schema fromURL:(NSURL *)url
                 activeSessions:(NSArray<NSNumber *> *)sessions error:(NSError **)error;

// #92 上屏后删掉 → 撤掉这些上屏给 librime 用户词库加的 1 次（见 docs/技术评估/92-上屏后删掉回滚学习.md）。
// entries：按上屏先后排的「文字\t规范拼音\t上屏前的次数」（上屏那一刻 Lua 记的）。读一遍原生 backup 拿现在的次数，
// 逐条：现在的次数 > 上屏前的次数（这次确实 +1 过；之后又选了同一个词也算在里面；同批前面同一个词的回滚扣掉）才改成现在 −1，
// 改到 0 的标成删除；否则（被遗忘过、这次没学进去）不动。整批一次读、一次写（setCounts + 删除各一遍 import）。
// 返回每条改后的次数（-1 = 没改），nil = 失败（error）。
- (nullable NSArray<NSNumber *> *)rollbackEntries:(NSArray<NSString *> *)entries forSchema:(NSString *)schema
                                    activeSessions:(NSArray<NSNumber *> *)sessions error:(NSError **)error;

// Empty composition only. Paused mode uses enable_user_dict=false; original DB
// remains intact, but personal native ranking is unavailable until resumed.
// Host must also pause its JSON recency/adjacent-learning writes and apply this
// mode to every new session. Internal paused schema must already be deployed.
- (BOOL)setLearningPaused:(BOOL)paused session:(RimeSessionId)session error:(NSError **)error;

// Dispatches native deletion for an existing candidate, then clears composition
// to prevent accidental recommit. YES means accepted request, NOT independently
// confirmed deletion: librime's API explicitly has this limitation. Host should
// remove corresponding JSON promotion separately; base dictionary may remain.
- (BOOL)requestForgetCandidateAtIndex:(NSUInteger)index session:(RimeSessionId)session
                                error:(NSError **)error;

// Native undo has no success-return API. For empty compositions only, forwards
// Backspace to native Memory; host must still perform the real text deletion.
// No key event is sent to another application. Does not claim successful undo.
- (void)forwardBackspaceForRecentCommitInSession:(RimeSessionId)session;
@end
NS_ASSUME_NONNULL_END
