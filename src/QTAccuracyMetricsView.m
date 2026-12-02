#import "QTAccuracyMetricsView.h"

static NSArray<NSString *> *QTAccuracyMetricKeys(void) {
    return @[@"commits", @"first_rate", @"screen_rate", @"drop_rate", @"keys_per_char"];
}

static NSString *QTAccuracyFormat(NSString *metric, NSNumber *value) {
    double number = value.doubleValue;
    if ([metric isEqualToString:@"commits"]) return [NSString stringWithFormat:@"%llu", value.unsignedLongLongValue];
    if (!value || isnan(number)) return @"—";
    if ([metric isEqualToString:@"keys_per_char"]) return [NSString stringWithFormat:@"%.2f", number];
    return [NSString stringWithFormat:@"%.1f%%", number * 100];
}

@implementation QTAccuracyMetricsView {
    NSMutableDictionary<NSString *, NSTextField *> *_cells; // "metric/days" → 值
    NSTextField *_groups;
    NSButton *_clearButton;
    BOOL _reloadScheduled;
}

- (instancetype)initWithMetrics:(QTAccuracyMetrics *)metrics {
    self = [super initWithFrame:NSMakeRect(0, 0, 480, 300)];
    if (!self) return nil;
    _metrics = metrics;
    _confirmsBeforeClearing = YES;
    [self build];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(metricsChanged:)
        name:QTAccuracyMetricsDidChangeNotification object:nil];
    [self reloadData];
    return self;
}

- (instancetype)initWithFrame:(NSRect)frame { return [self initWithMetrics:nil]; }
- (instancetype)initWithCoder:(NSCoder *)coder { return [self initWithMetrics:nil]; }
- (void)dealloc { [NSNotificationCenter.defaultCenter removeObserver:self]; }

- (QTAccuracyMetrics *)currentMetrics { return _metrics ?: QTAccuracyMetrics.sharedMetrics; }
- (void)setMetrics:(QTAccuracyMetrics *)metrics { _metrics = metrics; [self reloadData]; }

static NSTextField *QTLabel(NSString *text, BOOL secondary) {
    NSTextField *label = [NSTextField labelWithString:text];
    if (secondary) label.textColor = NSColor.secondaryLabelColor;
    return label;
}

- (void)build {
    _cells = [NSMutableDictionary dictionary];
    NSDictionary *titles = @{@"commits": @"上屏次数", @"first_rate": @"首选命中率", @"screen_rate": @"首屏命中率",
                             @"drop_rate": @"上屏后删除率", @"keys_per_char": @"每字按键数"};
    NSDictionary *hints = @{@"first_rate": @"选的是第 1 个", @"screen_rate": @"选的在横条第一屏里",
                            @"drop_rate": [NSString stringWithFormat:@"上屏后 %.0f 秒内按退格删掉", kQTAccuracyDropWindow],
                            @"keys_per_char": @"越少越省事"};
    NSMutableArray *rows = [NSMutableArray array];
    [rows addObject:@[QTLabel(@"", NO), QTLabel(@"最近 7 天", YES), QTLabel(@"最近 30 天", YES), QTLabel(@"", NO)]];
    for (NSString *metric in QTAccuracyMetricKeys()) {
        NSTextField *week = QTLabel(@"—", NO), *month = QTLabel(@"—", NO);
        week.alignment = month.alignment = NSTextAlignmentRight;
        week.font = month.font = [NSFont monospacedDigitSystemFontOfSize:NSFont.systemFontSize weight:NSFontWeightRegular];
        week.identifier = [metric stringByAppendingString:@"/7"];
        month.identifier = [metric stringByAppendingString:@"/30"];
        _cells[week.identifier] = week;
        _cells[month.identifier] = month;
        NSTextField *hint = QTLabel(hints[metric] ?: @"", YES);
        hint.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
        [rows addObject:@[QTLabel(titles[metric], NO), week, month, hint]];
    }
    NSGridView *grid = [NSGridView gridViewWithViews:rows];
    grid.rowSpacing = 6;
    grid.columnSpacing = 16;
    [grid columnAtIndex:1].xPlacement = NSGridCellPlacementTrailing;
    [grid columnAtIndex:2].xPlacement = NSGridCellPlacementTrailing;

    _groups = QTLabel(@"", YES);
    _groups.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
    _groups.lineBreakMode = NSLineBreakByWordWrapping;
    _groups.maximumNumberOfLines = 0;
    _groups.preferredMaxLayoutWidth = 440;

    NSTextField *note = QTLabel(@"只在这台 Mac 上按天记次数，不记打的字和拼音，不上传。密码框里、暂停学习或关掉「记住我的选词习惯」时不记。", YES);
    note.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
    note.lineBreakMode = NSLineBreakByWordWrapping;
    note.maximumNumberOfLines = 0;
    note.preferredMaxLayoutWidth = 440;

    _clearButton = [NSButton buttonWithTitle:@"清空统计" target:self action:@selector(clearMetrics:)];

    NSStackView *stack = [NSStackView stackViewWithViews:@[grid, _groups, note, _clearButton]];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeLeading;
    stack.spacing = 12;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [stack.trailingAnchor constraintLessThanOrEqualToAnchor:self.trailingAnchor],
        [stack.topAnchor constraintEqualToAnchor:self.topAnchor],
        [stack.bottomAnchor constraintLessThanOrEqualToAnchor:self.bottomAnchor],
    ]];
}

- (void)metricsChanged:(NSNotification *)notification {
    if (notification.object && notification.object != [self currentMetrics]) return;
    // 打字时每次上屏都会发通知：攒一下，最多半秒刷新一次。
    if (_reloadScheduled) return;
    _reloadScheduled = YES;
    __weak QTAccuracyMetricsView *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        QTAccuracyMetricsView *view = weakSelf;
        if (!view) return;
        view->_reloadScheduled = NO;
        [view reloadData];
    });
}

- (void)reloadData {
    QTAccuracyMetrics *metrics = [self currentMetrics];
    for (NSNumber *span in @[@7, @30]) {
        NSDictionary *summary = [metrics summaryForDays:span.unsignedIntegerValue];
        NSDictionary *rates = [QTAccuracyMetrics ratesForSummary:summary[@""]];
        for (NSString *metric in QTAccuracyMetricKeys())
            _cells[[NSString stringWithFormat:@"%@/%@", metric, span]].stringValue = QTAccuracyFormat(metric, rates[metric]);
    }
    // 分组（最近 30 天）：只有一组时不重复列。
    NSDictionary *month = [metrics summaryForDays:30];
    NSArray *groups = [[month.allKeys filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"length > 0"]]
        sortedArrayUsingSelector:@selector(compare:)];
    NSMutableArray *lines = [NSMutableArray array];
    if (!metrics) [lines addObject:@"统计还没开始（输入法没在运行）。"];
    else if (!month[@""]) [lines addObject:@"还没有记录：用 Ztype 打几句话再来看。"];
    else if (groups.count > 1) {
        [lines addObject:@"按功能开关分组（最近 30 天）："];
        for (NSString *group in groups) {
            NSDictionary *rates = [QTAccuracyMetrics ratesForSummary:month[group]];
            [lines addObject:[NSString stringWithFormat:@"%@（%@ 次）：首选 %@，首屏 %@，删除 %@，%@ 键/字", group,
                QTAccuracyFormat(@"commits", rates[@"commits"]), QTAccuracyFormat(@"first_rate", rates[@"first_rate"]),
                QTAccuracyFormat(@"screen_rate", rates[@"screen_rate"]), QTAccuracyFormat(@"drop_rate", rates[@"drop_rate"]),
                QTAccuracyFormat(@"keys_per_char", rates[@"keys_per_char"])]];
        }
    } else if (groups.count == 1) [lines addObject:[NSString stringWithFormat:@"最近 30 天都是：%@", groups.firstObject]];
    _groups.stringValue = [lines componentsJoinedByString:@"\n"];
    _clearButton.enabled = metrics != nil && month[@""] != nil;
}

- (NSString *)displayedValueForMetric:(NSString *)metric days:(NSUInteger)days {
    return _cells[[NSString stringWithFormat:@"%@/%lu", metric, (unsigned long)days]].stringValue;
}
- (NSString *)groupText { return _groups.stringValue; }
- (NSButton *)clearButton { return _clearButton; }

- (IBAction)clearMetrics:(id)sender {
    QTAccuracyMetrics *metrics = [self currentMetrics];
    if (!metrics) return;
    if (!_confirmsBeforeClearing) { [metrics clear]; [self reloadData]; return; }
    NSAlert *alert = [NSAlert new];
    alert.messageText = @"清空准确度统计？";
    alert.informativeText = @"只删这张表的计数，不影响学到的词和设置。删了不能恢复。";
    [alert addButtonWithTitle:@"清空"];
    [alert addButtonWithTitle:@"取消"];
    void (^finish)(NSModalResponse) = ^(NSModalResponse response) {
        if (response != NSAlertFirstButtonReturn) return;
        [metrics clear];
        [self reloadData];
    };
    if (self.window) [alert beginSheetModalForWindow:self.window completionHandler:finish];
    else finish([alert runModal]);
}

@end
