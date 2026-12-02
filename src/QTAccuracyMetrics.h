#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// #70 本机准确度指标（上屏后马上删除、选词位置 / 是否首屏、每字按键数、
// 按实验分组）。只在这台 Mac 上按天汇总计数，不记具体文字和拼音，不上传。
// 定义见 docs/技术评估/70-71-准确度指标和坏例调试.md：
//   一次「上屏」= 打拼音后通过选候选（空格、数字、鼠标、; '、移动高亮后回车，或标点顺带上屏高亮候选）
//                 上屏的一次组合；回车原样上屏字母、失焦 / ⌘ 键 / Shift 字母顺带上屏、v 模式、u 模式不算。
//   选词 = 一次上屏里每选一个候选算一次（分段选算多次），记它在候选里的绝对序号。
//   首选 = 第 1 个；首屏 = 横条不翻页、不展开就看得到的（序号 < 当时横条显示的个数，最多 9）。
//   上屏后删除 = 上屏后组合为空、在打别的键之前按了退格，第一次退格在上屏后 kQTAccuracyDropWindow 秒内，
//                之后每次退格离上一次也不超过这么久；删的字数 = 连着的退格次数（最多到上屏字数）。
//   每字按键数 = 这次组合里按的键（字母、组合里的退格、选词键、翻页 / 方向键…）/ 上屏的字数。
// 文件：<QuietType 支持目录>/accuracy_stats.json（0600，原子写），最多留 kQTAccuracyMaxDays 天、
// 每天最多 kQTAccuracyMaxGroups 组。安全输入框、暂停学习（「记住我的选词习惯」关）时宿主不调用这些方法。

extern const NSTimeInterval kQTAccuracyDropWindow;
extern const NSUInteger kQTAccuracyMaxDays;
extern const NSUInteger kQTAccuracyMaxGroups;
extern const NSUInteger kQTAccuracyMaxBytes; // 文件上限，超了从最早的一天删起
extern NSString *const QTAccuracyMetricsDidChangeNotification;

@interface QTAccuracyMetrics : NSObject
// 宿主用的单例；路径由 setSharedMetrics: 或 defaultPathForUserDataDirectory: 决定。
+ (nullable instancetype)sharedMetrics;
+ (void)setSharedMetrics:(nullable QTAccuracyMetrics *)metrics;
// 引擎用户目录是 …/QuietType/rime 时放在 …/QuietType/accuracy_stats.json，否则放在用户目录里（测试的临时目录）。
+ (NSString *)defaultPathForUserDataDirectory:(NSString *)userDataDirectory;
- (instancetype)initWithPath:(NSString *)path;
@property(nonatomic, copy, readonly) NSString *path;
// 测试钩子：单调时钟（秒）和日期（按本地日期分天）。
@property(nonatomic, copy) NSTimeInterval (^uptime)(void);
@property(nonatomic, copy) NSDate *_Nonnull (^now)(void);

// ---- 宿主钩子（主线程）----
// 组合里按了一个键（含开始组合的第一个字母）。
- (void)noteCompositionKey;
// 明确选了绝对序号 index（0 起）的候选；firstScreen = 当时横条不翻页能看到几个。
- (void)notePickAtIndex:(NSUInteger)index firstScreenCount:(NSUInteger)firstScreen;
// 这次组合有没有明确选过候选（标点顺带上屏时宿主补记高亮那个）。
@property(nonatomic, readonly) BOOL hasPendingPick;
// 计入的一次上屏：text 只用来数字数，不保存。group 是功能开关分组（如「<版本> · 神经重排开」）。
- (void)noteCommitText:(NSString *)text group:(NSString *)group;
// 组合结束但不计入（取消、删光、回车原样上屏、失焦顺带上屏…）：丢掉这次的按键和选词。
- (void)discardComposition;
// 组合为空时按了一个键：backspace = 不带修饰键的退格。上屏后删除就在这里判定。
- (void)noteIdleKey:(BOOL)backspace;
// 点鼠标、换输入框：不再把后面的退格算到上一次上屏上。
- (void)closeDropWindow;

// ---- 汇总 ----
// 最近 days 天（含今天）按分组的汇总：group → @{commits, chars, picks, first, screen, dropped, dropped_chars,
// dropped_all, keys, key_chars, positions(10 个数：第 1～9、10 以后)}；另有 @"" 键 = 全部合计。
- (NSDictionary<NSString *, NSDictionary<NSString *, id> *> *)summaryForDays:(NSUInteger)days;
// 一份汇总（summaryForDays: 的某一组）的比率，没有分母时是 NaN：commits、picks、first_rate（首选命中）、
// screen_rate（首屏命中）、drop_rate（上屏后删除）、drop_char_rate（删掉的字 / 上屏的字）、keys_per_char。
+ (NSDictionary<NSString *, NSNumber *> *)ratesForSummary:(nullable NSDictionary *)summary;
// 设置里显示的中文汇总（最近 7 天、30 天，按分组）。
- (NSString *)reportText;
- (void)clear;
// 立即写盘（平时攒 10 秒写一次；切走输入法时宿主调用）。
- (BOOL)flush;
@end

NS_ASSUME_NONNULL_END
