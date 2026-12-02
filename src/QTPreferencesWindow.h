#import <Cocoa/Cocoa.h>
#import "QTPreferences.h"

NS_ASSUME_NONNULL_BEGIN

// All other feature identifiers are QTPreference... constants from the store.
// The root controller must include a feature only after its input path works.
extern NSString *const QTPreferencesFeatureAIConfiguration;

// #80：设置窗口分页（左侧栏，按用户找设置的习惯分类）。标识符只用于窗口状态和测试，不进偏好 JSON。
extern NSString *const QTPreferencesPaneInput;       // 输入
extern NSString *const QTPreferencesPaneAppearance;  // 外观
extern NSString *const QTPreferencesPaneKeys;        // 按键
extern NSString *const QTPreferencesPaneSymbols;     // 符号与格式
extern NSString *const QTPreferencesPaneSmart;       // 智能输入
extern NSString *const QTPreferencesPanePhrases;     // 短语与候选
extern NSString *const QTPreferencesPaneVoice;       // 语音输入
extern NSString *const QTPreferencesPaneAI;          // AI 服务
extern NSString *const QTPreferencesPanePrivacy;     // 隐私与数据（#70 准确度统计挂在这里）
extern NSString *const QTPreferencesPaneAdvanced;    // 高级
extern NSString *const QTPreferencesPaneAbout;       // 关于
// 上次打开的分类、窗口位置存在这两个 NSUserDefaults 键里（不是偏好 JSON 的键）。
extern NSString *const QTPreferencesSelectedPaneDefaultsKey;
extern NSString *const QTPreferencesWindowFrameDefaultsKey;

@interface QTPreferencesWindow : NSWindowController
@property(nonatomic, strong, readonly) QTPreferences *preferences;
@property(nonatomic, copy, readonly) NSSet<NSString *> *enabledFeatures;
- (instancetype)initWithPreferences:(QTPreferences *)preferences enabledFeatures:(NSSet<NSString *> *)features;
- (void)showPreferences;
// #31: the three "关于 Ztype" rows (app, engine, dictionary) for a bundle.
+ (NSArray<NSString *> *)versionLinesForBundle:(NSBundle *)bundle engineVersion:(nullable NSString *)engineVersion;

// ---- #80 分页 ----
// 侧栏里显示的分类（没有可显示项的分类不出现），按侧栏顺序。
@property(nonatomic, copy, readonly) NSArray<NSString *> *paneIdentifiers;
@property(nonatomic, copy, readonly, nullable) NSString *selectedPaneIdentifier;
- (NSString *)titleForPane:(NSString *)identifier;
- (nullable NSView *)viewForPane:(NSString *)identifier;
// 每页可用的高度（页面内容不得超过它，否则就需要滚动）。
@property(nonatomic, readonly) CGFloat paneContentHeight;
// 页面内容实际用到的高度。
- (CGFloat)usedHeightForPane:(NSString *)identifier;
// 切到某一页；窗口正显示时记到 stateDefaults（下次打开设置回到这一页）。未知标识符忽略。
- (void)selectPaneWithIdentifier:(NSString *)identifier;
// 偏好键在哪一页（防丢项回归用）；不在窗口里的键返回 nil。
- (nullable NSString *)paneIdentifierForPreferenceKey:(NSString *)key;
// 记「上次打开的分类」用；默认 NSUserDefaults.standardUserDefaults，测试换成只在内存里的子类。
@property(nonatomic, strong) NSUserDefaults *stateDefaults;

// ---- #70 准确度统计挂载点 ----
// 「隐私与数据」页留了一块 536×260 的位置（identifier = accuracyMetricsSlot）。宿主（main.m）创建好
// QTAccuracyMetricsView 后调用这里挂上；view 会被放满这块位置、跟着宽度伸缩。传 nil 取下。
// 没挂的时候这块位置不显示任何东西。
- (void)setAccuracyMetricsView:(nullable NSView *)view;
@end

NS_ASSUME_NONNULL_END
