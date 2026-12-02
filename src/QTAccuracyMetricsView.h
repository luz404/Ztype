#import <Cocoa/Cocoa.h>
#import "QTAccuracyMetrics.h"

NS_ASSUME_NONNULL_BEGIN

// #70 本机准确度指标的显示（独立 view，设置窗口的「隐私与数据 / 准确度」页挂它，自己不碰设置窗口布局）。
// 一张表：最近 7 天 / 30 天的上屏次数、首选命中率、首屏命中率、上屏后删除率、每字按键数；
// 下面按功能开关分组（版本 · 神经重排开 / 关）各一行；最下面「清空统计」按钮。
// 统计变了（QTAccuracyMetricsDidChangeNotification）自动刷新。
@interface QTAccuracyMetricsView : NSView
// metrics 为 nil 时用 +[QTAccuracyMetrics sharedMetrics]（宿主进程里就是那一份）。
- (instancetype)initWithMetrics:(nullable QTAccuracyMetrics *)metrics;
@property(nonatomic, strong, nullable) QTAccuracyMetrics *metrics;
// 清空前先问一句（默认 YES；测试关掉直接清）。
@property(nonatomic) BOOL confirmsBeforeClearing;
- (void)reloadData;
// 测试 / 无障碍用：某一格显示的文字。metric：commits、first_rate、screen_rate、drop_rate、keys_per_char；days：7 或 30。
- (nullable NSString *)displayedValueForMetric:(NSString *)metric days:(NSUInteger)days;
@property(nonatomic, readonly) NSString *groupText;     // 分组那几行
@property(nonatomic, readonly) NSButton *clearButton;
- (IBAction)clearMetrics:(nullable id)sender;
@end

NS_ASSUME_NONNULL_END
