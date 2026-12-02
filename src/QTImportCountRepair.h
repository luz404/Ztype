#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// #91 一次性修复：0.13～0.18 导入微信输入法词库时，把对方记录里的次数（最多 100）当成「在 Ztype 里选过的次数」
// 写进了 Rime 用户词库，「你门」「直道」「事后」这些错词压过了用户真选过的「你们」「知道」「时候」。
// 启动时跑一次：先把现在的词库完整备份到 Dictionary Backups，再按导入前的备份把虚高的次数改回去，做完记标记不再跑。

// 一个词条在 Rime 原生快照（.userdb.txt）里的样子。键是快照里的「拼音 空格 Tab 词」。
@interface QTUserDBEntry : NSObject
@property(nonatomic, readonly) NSInteger count;      // c：选过的次数（负数是删掉的）
@property(nonatomic, readonly) unsigned long long tick;  // t：最后一次选它时的全局计数；0 = 从没在 Ztype 里选过
@end

@interface QTImportCountRepairStats : NSObject
@property(nonatomic) NSUInteger examined;     // 看了多少条
@property(nonatomic) NSUInteger untouched;    // 导入后没选过、改回导入前的
@property(nonatomic) NSUInteger chosen;       // 导入后又选过、只扣掉导入加的那部分的
@property(nonatomic, copy) NSString *mode;    // baseline+wetype / baseline / no-baseline
@end

@interface QTImportCountRepair : NSObject
// 读快照。失败返回 nil。
+ (nullable NSDictionary<NSString *, QTUserDBEntry *> *)entriesFromSnapshotAtPath:(NSString *)path;
// 导入前的备份：Dictionary Backups 里最老的 quiet_pinyin-*.userdb.txt（不算本修复自己做的备份）。
+ (nullable NSString *)baselineSnapshotInDirectory:(NSString *)backupDirectory;
// 微信输入法词库里的次数，键同快照。读不到返回 nil。
+ (nullable NSDictionary<NSString *, NSNumber *> *)weTypeCountsFromDirectory:(NSString *)directory;

// 算每个要改的词的新次数（只会改小）。规则见 docs/技术评估/91-导入词次数虚高.md：
// 有导入前备份（b = 备份里的次数，没有算 0）：
//   t=0，或 t 和备份里一样（导入后没再选过）且 c>b → max(b,1)；
//   导入后又选过且 c>b：有微信次数 V → max(b,1) + max(0, c − max(b, min(V,100)))；没有 → 只改 c≥100 且 b<100 的：max(b,1) + (c−100)。
// 没有导入前备份：只改 t=0 且 c≥3 的 → 1。
+ (NSDictionary<NSString *, NSNumber *> *)targetsForCurrent:(NSDictionary<NSString *, QTUserDBEntry *> *)current
                                                   baseline:(nullable NSDictionary<NSString *, QTUserDBEntry *> *)baseline
                                                     weType:(nullable NSDictionary<NSString *, NSNumber *> *)weType
                                                      stats:(nullable QTImportCountRepairStats *)stats;
// 转成 recount 用的三列文本（词、拼音、次数），按键排序。
+ (NSString *)tsvForTargets:(NSDictionary<NSString *, NSNumber *> *)targets;

// 引擎就绪后调用（主线程）。stateDirectory 里的 import-count-repair.json 记做完没有；
// weTypeDirectory 为空时不读微信词库。completion 在主线程回调：ran=NO 表示之前做过或不需要；
// error 非空表示这次没做完（下次启动接着做）。
+ (void)runIfNeededWithStateDirectory:(NSString *)stateDirectory
                      backupDirectory:(NSString *)backupDirectory
                      weTypeDirectory:(nullable NSString *)weTypeDirectory
                           completion:(nullable void (^)(BOOL ran, NSUInteger changed, NSError * _Nullable error))completion;
// 测试用：每批多少条（默认 1000：每批的耗时主要是开关两次 LevelDB 的固定开销，M3 的 3.7 万条词库实测每批 48～100 毫秒，
// 250 条一批也要约 57 毫秒，批越小总共卡得越多）、批间让出主线程多久（默认 0.05 秒）、启动后等多久再开始（默认 5 秒）。
@property(class, nonatomic) NSUInteger batchSize;
@property(class, nonatomic) NSTimeInterval pause;
@property(class, nonatomic) NSTimeInterval startDelay;
// 测试用：替换真正的引擎词库操作（backup / recount）。
@property(class, nonatomic, copy, nullable) NSInteger (^operation)(NSString *operation, NSURL *url, NSError * _Nullable * _Nullable error);
@end

NS_ASSUME_NONNULL_END
