#import <Foundation/Foundation.h>
#include <rime_api.h>

@class QTEnglishMemory;

NS_ASSUME_NONNULL_BEGIN

// Opaque, one-use checkpoint for JSON recency writes from a single host commit.
// #92：rollbackRecentSelection: 用它把这次上屏的学习整个撤掉（JSON、联想词对、librime 用户词库）。
@interface QTRecentSelectionUndo : NSObject
@end

// #35：引擎在后台串行队列上准备（setup、维护、建会话），同一时刻只有一个线程
// 调 Rime；准备完回到主线程才置为就绪。就绪之后所有引擎调用都在主线程。
typedef NS_ENUM(NSInteger, QTRimeEngineState) {
    QTRimeEngineStateIdle = 0,
    QTRimeEngineStatePreparing,
    QTRimeEngineStateReady,
    QTRimeEngineStateFailed,
};
// 主线程发出。
extern NSNotificationName const QTRimeEngineDidBecomeReadyNotification;
extern NSNotificationName const QTRimeEngineDidFailNotification;

typedef NS_ENUM(NSInteger, QTSegmentLearning) {
    QTSegmentLearningFailed = 0,
    QTSegmentLearningLearned,
    QTSegmentLearningAlreadyKnown,
};

@interface QTRimeEngine : NSObject
@property(nonatomic, readonly) RimeApi *api;
@property(nonatomic, readonly, getter=isReady) BOOL ready;
// 只在主线程读写。
@property(nonatomic, readonly) QTRimeEngineState state;
@property(nonatomic, readonly, getter=isPreparing) BOOL preparing;
@property(nonatomic, copy, readonly) NSString *userDataDirectory;
// Native session IDs can be recycled immediately after cleanup. A client must
// retain this generation with its ID and validate both before any native call.
// It changes BEFORE any all-session cleanup, including stop and failed imports.
@property(nonatomic, readonly) uint64_t sessionGeneration;
+ (instancetype)sharedEngine;
- (BOOL)startWithSharedDirectory:(NSString *)sharedDirectory
                  userDirectory:(NSString *)userDirectory
                          error:(NSError **)error;
// 后台准备，立即返回。completion 在主线程调用，此时 state 已是 Ready / Failed。
// 只能从主线程调用；已就绪或正在准备时不重复准备。
- (void)prepareWithSharedDirectory:(NSString *)sharedDirectory
                     userDirectory:(NSString *)userDirectory
                        completion:(nullable void (^)(BOOL ready, NSError *_Nullable error))completion;
// 测试钩子：后台准备开始时在准备队列上调用（测试用它让准备停在信号量上）。
+ (void)setPreparationTestHook:(nullable dispatch_block_t)hook;
// 就绪后低优先级顺序读一遍整句模型，让重启后的头几次查词不等磁盘。只读文件，不调 Rime。
- (void)preloadSentenceModelInBackground;
- (RimeSessionId)createSession;
// Only client sessions returned by createSession are accepted. The private
// teaching session is not a client session. These methods run on the IME thread.
- (BOOL)isSession:(RimeSessionId)session generation:(uint64_t)generation;
// Stale generations are a no-op even if their numeric ID has been recycled.
- (BOOL)destroySession:(RimeSessionId)session generation:(uint64_t)generation;
- (NSString *)schemeForSession:(RimeSessionId)session;
- (BOOL)selectScheme:(NSString *)scheme session:(RimeSessionId)session;
- (void)recordSelectedText:(NSString *)text input:(NSString *)input session:(RimeSessionId)session;
// #66：带上选中候选的切分（音节长度 "3,2,4,4"，来自 quiet_rank 设的 quiet_commit_pattern）。
- (void)recordSelectedText:(NSString *)text input:(NSString *)input pattern:(nullable NSString *)pattern session:(RimeSessionId)session;
- (void)prepareRankingForSession:(RimeSessionId)session;
// #57：上屏的是纠错候选（覆盖整串输入）时记下「打错的拼音 → 词」，下次同样打错这个词排第一。
// 只认 quiet_pinyin（暂停学习的方案不写）；写入算在 begin/finishRecentSelection 的同一个撤销事务里。
- (BOOL)recordCorrectedText:(NSString *)text input:(NSString *)input session:(RimeSessionId)session;
- (void)recordSelectedText:(NSString *)text input:(NSString *)input;
// Bracket ALL synchronous JSON writes for one confirmed commit, including an
// adjacent-learning replay. Finish returns NO if nothing changed or the session
// became invalid. Only the last unchanged memory revision can be restored.
- (nullable QTRecentSelectionUndo *)beginRecentSelectionForSession:(RimeSessionId)session generation:(uint64_t)generation;
// #92：带上这次 Rime 上屏的原文（不是繁体转换后的显示文字），回滚 librime 用户词库和联想词对时用。
- (nullable QTRecentSelectionUndo *)beginRecentSelectionForSession:(RimeSessionId)session generation:(uint64_t)generation
                                                              text:(nullable NSString *)text;
- (BOOL)finishRecentSelection:(nullable QTRecentSelectionUndo *)undo;
// Caller must first verify same focus/client/caret, empty native composition,
// exact just-inserted host text, and a successful real deletion (#92: up to 1 h,
// no other commit in between). This restores JSON only; rollbackRecentSelection:
// below is the one path that also rolls back association pairs and librime.
- (BOOL)undoRecentSelection:(nullable QTRecentSelectionUndo *)undo session:(RimeSessionId)session generation:(uint64_t)generation;
// #92：上屏后 Lua 写的 quiet_commit_learned（「文字\t拼音\t上屏前次数」：librime 这次给哪条 +1）。
- (void)setNativeEntry:(nullable NSString *)entry forRecentSelection:(nullable QTRecentSelectionUndo *)undo;
// #92 上屏后删掉 → 回滚这次学习（和微信输入法的行为一样；docs/技术评估/92-上屏后删掉回滚学习.md）。调用方已经核对并删掉了
// 刚上屏这次的最后一个字（同一个输入框、光标和前后文字没变、中间没有别的上屏）。一条路径做完：
//   1. 最近选择 / 纠错记忆（JSON）放回上屏前的样子（中间有别的写入就整个不回滚，返回 NO）；
//   2. 联想 / 个人词序词对：撤掉这次上屏记的（quiet_association_event = "undo\t文字"）；
//   3. librime 用户词库：immediate（上屏后第一个事件、3 秒内）交给 librime 自己的撤销（原样还原）；
//      否则只记进待办，不在这次按键里改词库——等用户停手 nativeRollbackIdleDelay 秒、没有窗口在打拼音时，
//      在主线程一次改完全部待办（flushNativeRollbacks:）。
- (BOOL)rollbackRecentSelection:(nullable QTRecentSelectionUndo *)undo session:(RimeSessionId)session
                     generation:(uint64_t)generation immediate:(BOOL)immediate;
// 宿主每个按键 / 鼠标事件调一次（只记时间），待办的词库改写等用户停手后再做。
- (void)noteUserActivity;
// 停手多久才改词库（默认 1 秒）。测试可以调。
@property(nonatomic) NSTimeInterval nativeRollbackIdleDelay;
@property(nonatomic, readonly) NSUInteger pendingNativeRollbackCount;
// 马上把待办全部改掉（同步；有窗口在打拼音时返回 NO、error 24，待办留着）。返回 YES 时待办清空。
- (BOOL)flushNativeRollbacks:(NSError **)error;
// 测试用：每批待办改完（或放弃）时在主线程回调：entries 和每条改后的次数（-1 = 没改）。
@property(nonatomic, copy, nullable) void (^nativeRollbackObserver)(NSArray<NSString *> *entries, NSArray<NSNumber *> *_Nullable results, NSError *_Nullable error);
// Caller must first verify these two Chinese commits are still adjacent in the
// same client/caret context. Trains locally in a separate session; emits no text
// to the active application and never changes its current composition.
- (BOOL)learnAdjacentText:(NSString *)firstText
                    input:(NSString *)firstInput
            followingText:(NSString *)secondText
           followingInput:(NSString *)secondInput;
// #41 / #37: N-part generalization. Each segment is @[Chinese text, typed
// pinyin letters (optional ' / space delimiters)]; 2-6 segments, <=8 characters.
// rank > 0: if the joined pinyin already shows the phrase within its first
// `rank` candidates, nothing is taught (AlreadyKnown). recordRecent also writes
// the JSON "recent choice" so quiet_rank puts the phrase first next time.
- (QTSegmentLearning)learnSegments:(NSArray<NSArray<NSString *> *> *)segments recordRecent:(BOOL)recordRecent;
- (QTSegmentLearning)learnSegments:(NSArray<NSArray<NSString *> *> *)segments
                      recordRecent:(BOOL)recordRecent
                skipIfRankedWithin:(NSUInteger)rank;
// Refuses while any tracked client has a composition, preserving all sessions
// and their generation. Otherwise invalidates every session before DB access;
// controllers recreate their own sessions on the next validated interaction.
// operation: export / backup / merge / recount（#91 按 TSV 把次数改成给定值，见 QTUserDictionary setCounts）。
- (NSInteger)performDictionaryOperation:(NSString *)operation URL:(NSURL *)url backupURL:(nullable NSURL *)backupURL error:(NSError **)error;
// #45 英文常用词（quiettype_english.json）。主线程。
@property(nonatomic, readonly, nullable) QTEnglishMemory *englishMemory;
- (BOOL)recordEnglishText:(NSString *)text input:(NSString *)input raw:(BOOL)raw;
- (void)clearEnglishStreakForInput:(NSString *)input;
- (void)forgetRecentText:(NSString *)text input:(NSString *)input;
- (void)stop;
@end

// #35 启动分段打点：只记毫秒数和少量布尔，不记按键内容、拼音、候选。
// 时间从 QTStartupBegin()（main 第一行）算起；线程安全。
void QTStartupBegin(void);
double QTStartupElapsedMilliseconds(void);
void QTStartupRecord(NSString *name, double value);
void QTStartupMarkNow(NSString *name);
NSDictionary<NSString *, NSNumber *> *QTStartupSnapshot(void);
// 往 <用户目录>/logs/startup.log 追加一行 JSON（只留最近 40 行），同时写 os_log。
void QTStartupAppendLog(NSString *_Nullable userDirectory, NSDictionary<NSString *, id> *record);

// Explicit diagnostic mode: uses the supplied directory, never the normal profile.
int QTRunEngineSelfTest(NSString *sharedDirectory, NSString *userDirectory);

NS_ASSUME_NONNULL_END
