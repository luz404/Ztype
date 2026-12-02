// #70 本机准确度指标 + #71 隐藏调试显示开关：真控制器 + 真 librime（模拟 IMK、模拟面板）+ 统计文件 + 独立 view。
// - 计数：选第几个 / 首选 / 首屏、上屏后 3 秒内退格删掉（删了几个字）、每字按键数；标点顺带上屏算选高亮那个；
//   Esc、回车原样上屏、失焦顺带上屏不算；安全输入、暂停学习时不记；按「版本 · 神经重排开 / 关」分组。
// - 文件：只有按天的计数（不含打的字和拼音），0600，有天数 / 分组 / 大小上限，能清空。
// - QTAccuracyMetricsView：直接实例化，7 / 30 天的数、分组、清空按钮。
// - 调试显示：defaults QTDebugCandidateSources 开时候选后面有来源小标记，上屏的字不变；关时没有。
// - 耗时：统计开 / 关对照，每键额外耗时 p95 ≤ 3ms。
#define QT_NO_LEARNING_TEST_MAIN
#import "controller_learning_test.m"
#undef QT_NO_LEARNING_TEST_MAIN
#import "../src/QTAccuracyMetricsView.h"
#include <sys/stat.h>
#include <time.h>

@interface QTInputController (AccuracyTest)
- (void)selectAbsoluteCandidate:(NSUInteger)absolute;
- (void)commitComposition:(id)sender;
@end

static Boolean QTTestSecure;
static Boolean QTTestSecureEnabled(void) { return QTTestSecure; }
static NSTimeInterval QTTestClock = 1000;
static NSDate *QTTestDate;

static void setPreference(NSString *key, id value) {
    NSError *error;
    NSCAssert([QTPreferences.sharedPreferences applyValues:@{key: value} error:&error], @"%@", error);
}
static NSDictionary *today(QTAccuracyMetrics *m) { return [m summaryForDays:1][@""] ?: @{}; }
static unsigned long long count(NSDictionary *sum, NSString *key) { return [sum[key] unsignedLongLongValue]; }
static void expect(QTAccuracyMetrics *m, NSDictionary<NSString *, NSNumber *> *expected, NSString *what) {
    NSDictionary *sum = today(m);
    for (NSString *key in expected)
        NSCAssert(count(sum, key) == expected[key].unsignedLongLongValue, @"%@: %@ = %llu, expected %@ (all %@)", what, key, count(sum, key), expected[key], sum);
}
static void space(QTInputController *c, QTClient *k) { sendKey(c, k, @" ", kVK_Space, 0); }
static void backspace(QTInputController *c, QTClient *k) { sendKey(c, k, @"\x7f", kVK_Delete, 0); }
static NSString *firstLabel(QTInputController *c) {
    NSArray *items = [c candidates:nil];
    return items.count ? [items[0] string] : @"";
}

// ---------------------------------------------------------------- 模型本身（假时钟、假日期）
static void modelTests(NSString *root) {
    NSString *path = [root stringByAppendingPathComponent:@"model/accuracy_stats.json"];
    QTAccuracyMetrics *m = [[QTAccuracyMetrics alloc] initWithPath:path];
    m.uptime = ^NSTimeInterval { return QTTestClock; };
    m.now = ^NSDate * { return QTTestDate; };
    // 选第 1 个、第 3 个（首屏 9 个）、第 12 个（首屏外）。
    const NSUInteger picks[] = {0, 2, 11};
    for (size_t i = 0; i < 3; ++i) {
        NSUInteger index = picks[i];
        [m noteCompositionKey]; [m noteCompositionKey];
        [m notePickAtIndex:index firstScreenCount:9];
        [m noteCommitText:@"你好" group:@"A"];
    }
    expect(m, @{@"commits": @3, @"chars": @6, @"picks": @3, @"first": @1, @"screen": @2, @"keys": @6, @"key_chars": @6}, @"model picks");
    NSArray *positions = today(m)[@"positions"];
    NSCAssert([positions[0] intValue] == 1 && [positions[2] intValue] == 1 && [positions[9] intValue] == 1, @"positions %@", positions);
    // 上屏后删除：3 秒内连着退格；删的字数到上屏字数为止；超时 / 别的键关窗。
    [m notePickAtIndex:0 firstScreenCount:9]; [m noteCommitText:@"今天天气" group:@"A"];
    QTTestClock += 1; [m noteIdleKey:YES];
    QTTestClock += 2.5; [m noteIdleKey:YES];
    QTTestClock += 3.5; [m noteIdleKey:YES]; // 离上一次 3.5 秒：不算
    expect(m, @{@"dropped": @1, @"dropped_chars": @2, @"dropped_all": @0}, @"model drop window");
    [m notePickAtIndex:0 firstScreenCount:9]; [m noteCommitText:@"好" group:@"A"];
    [m noteIdleKey:YES]; [m noteIdleKey:YES];
    expect(m, @{@"dropped": @2, @"dropped_chars": @3, @"dropped_all": @1}, @"model drop all, capped at committed chars");
    [m notePickAtIndex:0 firstScreenCount:9]; [m noteCommitText:@"好的" group:@"A"];
    [m noteIdleKey:NO]; [m noteIdleKey:YES];
    expect(m, @{@"dropped": @2}, @"another key closes the window");
    QTTestClock += 4;
    [m notePickAtIndex:0 firstScreenCount:9]; [m noteCommitText:@"好的" group:@"A"];
    QTTestClock += 3.2; [m noteIdleKey:YES];
    expect(m, @{@"dropped": @2}, @"first backspace after 3s is not a drop");
    // 分组上限：第 17 个起记进「其他」。
    for (int i = 0; i < 20; ++i) { [m notePickAtIndex:0 firstScreenCount:9]; [m noteCommitText:@"好" group:[NSString stringWithFormat:@"g%02d", i]]; }
    NSDictionary *groups = [m summaryForDays:1];
    NSCAssert(groups.count == kQTAccuracyMaxGroups + 1 && groups[@"其他"] && groups[@"A"], @"groups capped at %lu + total: %lu", (unsigned long)kQTAccuracyMaxGroups, (unsigned long)groups.count);
    // 写盘：0600，只有数字，没有字。
    NSCAssert([m flush], @"flush");
    struct stat info;
    NSCAssert(stat(path.fileSystemRepresentation, &info) == 0 && (info.st_mode & 0777) == 0600, @"0600");
    NSString *json = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL];
    NSCAssert(json && ![json containsString:@"你好"] && ![json containsString:@"今天"] && ![json containsString:@"好的"], @"no text in file");
    // 重新读回一样。
    QTAccuracyMetrics *again = [[QTAccuracyMetrics alloc] initWithPath:path];
    again.now = ^NSDate * { return QTTestDate; };
    NSCAssert([[again summaryForDays:1] isEqual:[m summaryForDays:1]], @"reload round trip");
    // 天数上限：60 天前的删掉；7 / 30 天的窗口。
    NSDate *real = QTTestDate;
    for (NSInteger ago = 70; ago >= 1; --ago) {
        QTTestDate = [real dateByAddingTimeInterval:-ago * 86400.0];
        [m notePickAtIndex:1 firstScreenCount:9]; [m noteCommitText:@"好" group:@"B"];
    }
    QTTestDate = real;
    NSCAssert([[m summaryForDays:7][@"B"][@"commits"] intValue] == 6, @"7-day window (today + 6 days back)");
    NSCAssert([[m summaryForDays:30][@"B"][@"commits"] intValue] == 29, @"30-day window");
    NSCAssert([[m summaryForDays:365][@"B"][@"commits"] intValue] <= (int)kQTAccuracyMaxDays, @"older than %lu days pruned", (unsigned long)kQTAccuracyMaxDays);
    NSCAssert([m flush], @"flush with 60 days");
    NSDictionary *attributes = [NSFileManager.defaultManager attributesOfItemAtPath:path error:NULL];
    NSCAssert(attributes.fileSize < kQTAccuracyMaxBytes, @"file under cap: %llu", attributes.fileSize);
    printf("accuracy_stats.json with 60 days x %lu groups: %llu bytes (cap %lu)\n", (unsigned long)groups.count - 1, attributes.fileSize, (unsigned long)kQTAccuracyMaxBytes);
    // 坏文件 / 超大文件：不读（从零开始），不崩。
    NSMutableData *huge = [NSMutableData dataWithLength:kQTAccuracyMaxBytes + 10];
    NSString *hugePath = [root stringByAppendingPathComponent:@"model/huge.json"];
    [huge writeToFile:hugePath atomically:YES];
    NSCAssert(![[[QTAccuracyMetrics alloc] initWithPath:hugePath] summaryForDays:30].count, @"oversized file ignored");
    [@"{not json" writeToFile:hugePath atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    NSCAssert(![[[QTAccuracyMetrics alloc] initWithPath:hugePath] summaryForDays:30].count, @"broken file ignored");
    // 清空：内存和文件都没了。
    [m clear];
    NSCAssert(![m summaryForDays:365].count && ![NSFileManager.defaultManager fileExistsAtPath:path], @"clear");
    printf("PASS: #70 metrics model (positions, first / first screen, drop window 3s, keys per char, group cap, 60-day cap, 0600, no text, clear)\n");
}

// ---------------------------------------------------------------- 宿主
static void hostTests(NSString *root, QTInputController *c, QTClient *k) {
    NSString *path = [root stringByAppendingPathComponent:@"host/accuracy_stats.json"];
    QTAccuracyMetrics *m = [[QTAccuracyMetrics alloc] initWithPath:path];
    m.uptime = ^NSTimeInterval { return QTTestClock; };
    m.now = ^NSDate * { return QTTestDate; };
    [QTAccuracyMetrics setSharedMetrics:m];
    setPreference(QTPreferenceNeuralRerank, @NO);
    [c activateServer:k];

    // 1. nihao + 空格：选第 1 个，6 键 / 2 字。
    QTTestTypeText(c, k, @"nihao");
    space(c, k);
    NSCAssert([k.committed hasSuffix:@"你好"], @"nihao committed 你好: %@", k.committed);
    expect(m, @{@"commits": @1, @"chars": @2, @"picks": @1, @"first": @1, @"screen": @1, @"keys": @6, @"key_chars": @2}, @"nihao space");
    // 2. 上屏后马上退格两下：删除 1 次、删 2 字（删光）。
    QTTestClock += 0.5; backspace(c, k);
    QTTestClock += 0.5; backspace(c, k);
    expect(m, @{@"dropped": @1, @"dropped_chars": @2, @"dropped_all": @1}, @"backspace right after commit");
    // 3. 数字键选第 3 个：不是首选、是首屏。
    QTTestClock += 10;
    QTTestTypeText(c, k, @"shi");
    sendKey(c, k, @"3", kVK_ANSI_3, 0);
    expect(m, @{@"commits": @2, @"picks": @2, @"first": @1, @"screen": @2}, @"digit 3");
    // 4. 上屏 4 秒后才退格：不算删除。
    QTTestClock += 4; backspace(c, k);
    expect(m, @{@"dropped": @1}, @"late backspace");
    // 5. 首屏外（绝对序号 12）。
    QTTestTypeText(c, k, @"shi");
    [c selectAbsoluteCandidate:12];
    expect(m, @{@"commits": @3, @"picks": @3, @"first": @1, @"screen": @2}, @"off-screen pick");
    NSCAssert([today(m)[@"positions"][9] intValue] == 1, @"position 10+ bucket");
    // 6. 标点顺带上屏高亮的那个：算一次首选。
    QTTestTypeText(c, k, @"women");
    sendKey(c, k, @",", kVK_ANSI_Comma, 0);
    NSCAssert([k.committed containsString:@"我们"], @"comma commits 我们: %@", k.committed);
    expect(m, @{@"commits": @4, @"picks": @4, @"first": @2}, @"punctuation commit");
    // 7. 分段选：两次选词、一次上屏。
    QTTestTypeText(c, k, @"woxiangqu");
    NSUInteger before = k.committed.length;
    NSCAssert(selectWord(c, k, @"我", NO), @"pick 我 for the first segment");
    NSCAssert(k.committed.length == before && k.marked.length, @"still composing after the first segment");
    space(c, k);
    NSCAssert(k.committed.length > before, @"second segment committed");
    expect(m, @{@"commits": @5}, @"segmented commit counts once");
    NSCAssert(count(today(m), @"picks") == 6, @"segmented commit has two picks: %@", today(m));
    // 8. 不计入：Esc 取消、回车原样上屏、失焦顺带上屏；它们的按键也不算。
    NSDictionary *snapshot = today(m);
    QTTestTypeText(c, k, @"nihao"); QTTestCancel(c, k);
    QTTestTypeText(c, k, @"nihao"); sendKey(c, k, @"\r", kVK_Return, 0);
    NSCAssert([k.committed hasSuffix:@"nihao"], @"Return commits letters");
    QTTestTypeText(c, k, @"nihao"); [c commitComposition:k];
    for (NSString *key in @[@"commits", @"picks", @"keys", @"chars"])
        NSCAssert(count(today(m), key) == count(snapshot, key), @"not counted: %@ %@ -> %@", key, snapshot, today(m));
    // 9. 安全输入（密码框）：不记；退格也不算删除。
    QTTestSecure = YES;
    QTTestTypeText(c, k, @"nihao"); space(c, k); backspace(c, k);
    QTTestSecure = NO;
    for (NSString *key in @[@"commits", @"picks", @"keys", @"dropped"])
        NSCAssert(count(today(m), key) == count(snapshot, key), @"secure input not counted: %@", key);
    // 10. 暂停学习（「记住我的选词习惯」关）：不记。
    setPreference(QTPreferenceLearningEnabled, @NO);
    QTTestTypeText(c, k, @"nihao"); space(c, k);
    NSCAssert(count(today(m), @"commits") == count(snapshot, @"commits"), @"learning paused: not counted");
    setPreference(QTPreferenceLearningEnabled, @YES);
    // 11. 分组：神经重排开 / 关各一组。
    setPreference(QTPreferenceNeuralRerank, @YES);
    QTTestTypeText(c, k, @"nihao"); space(c, k);
    setPreference(QTPreferenceNeuralRerank, @NO);
    NSDictionary *summary = [m summaryForDays:1];
    NSArray *groups = [[summary.allKeys filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"length > 0"]] sortedArrayUsingSelector:@selector(compare:)];
    NSCAssert(groups.count == 2 && [groups[0] hasSuffix:@"神经重排关"] && [groups[1] hasSuffix:@"神经重排开"], @"groups %@", groups);
    NSCAssert([summary[groups[1]][@"commits"] intValue] == 1, @"neural-on group has one commit");
    // 12. 文件里没有打的字和拼音。
    NSCAssert([m flush], @"flush");
    NSString *json = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL];
    for (NSString *secret in @[@"你好", @"我们", @"nihao", @"women", @"shi"]) NSCAssert(![json containsString:secret], @"file has no %@", secret);

    // ---- 独立 view ----
    QTAccuracyMetricsView *view = [[QTAccuracyMetricsView alloc] initWithMetrics:m];
    view.confirmsBeforeClearing = NO;
    NSDictionary *rates = [QTAccuracyMetrics ratesForSummary:[m summaryForDays:7][@""]];
    NSString *first = [NSString stringWithFormat:@"%.1f%%", [rates[@"first_rate"] doubleValue] * 100];
    NSCAssert([[view displayedValueForMetric:@"first_rate" days:7] isEqualToString:first], @"view 7-day first rate %@ vs %@", [view displayedValueForMetric:@"first_rate" days:7], first);
    NSCAssert([[view displayedValueForMetric:@"commits" days:30] isEqualToString:[rates[@"commits"] stringValue]], @"view 30-day commits");
    NSString *keysPerChar = [NSString stringWithFormat:@"%.2f", [rates[@"keys_per_char"] doubleValue]];
    NSCAssert([[view displayedValueForMetric:@"keys_per_char" days:7] isEqualToString:keysPerChar], @"view keys per char");
    NSCAssert(![[view displayedValueForMetric:@"drop_rate" days:7] isEqualToString:@"—"], @"view drop rate");
    NSCAssert([view.groupText containsString:@"神经重排开"] && [view.groupText containsString:@"神经重排关"], @"view groups: %@", view.groupText);
    NSCAssert(view.clearButton.enabled, @"clear enabled");
    printf("view: 7 days first %s, first screen %s, drop %s, keys/char %s\n", [view displayedValueForMetric:@"first_rate" days:7].UTF8String,
           [view displayedValueForMetric:@"screen_rate" days:7].UTF8String, [view displayedValueForMetric:@"drop_rate" days:7].UTF8String,
           [view displayedValueForMetric:@"keys_per_char" days:7].UTF8String);
    [view.clearButton performClick:nil];
    NSCAssert([[view displayedValueForMetric:@"commits" days:7] isEqualToString:@"0"] &&
              [[view displayedValueForMetric:@"first_rate" days:30] isEqualToString:@"—"], @"view cleared");
    NSCAssert(![NSFileManager.defaultManager fileExistsAtPath:path], @"file removed after clear");
    NSCAssert(!view.clearButton.enabled, @"nothing to clear");
    // 不装统计（测试 / 别的进程）：view 照样能建，显示「还没开始」。
    QTAccuracyMetricsView *empty = [[QTAccuracyMetricsView alloc] initWithMetrics:nil];
    [QTAccuracyMetrics setSharedMetrics:nil];
    [empty reloadData];
    NSCAssert([empty.groupText containsString:@"还没开始"], @"no metrics: %@", empty.groupText);
    printf("PASS: #70 host (first / first screen / position, drop after commit, keys per char, punctuation, segments; Esc / raw Return / focus loss / secure input / learning paused not counted; groups; no text on disk) + QTAccuracyMetricsView\n");
}

// ---------------------------------------------------------------- #71 调试显示
static void debugDisplayTests(QTInputController *c, QTClient *k) {
    [c activateServer:k];
    QTTestTypeText(c, k, @"nihaom");
    NSCAssert([firstLabel(c) isEqualToString:@"你好吗"], @"debug off: plain label, got %@", firstLabel(c));
    QTTestCancel(c, k);
    [NSUserDefaults.standardUserDefaults registerDefaults:@{QTDebugCandidateSourcesKey: @YES}];
    QTTestTypeText(c, k, @"nihaom");
    NSCAssert([firstLabel(c) isEqualToString:@"你好吗 末简"], @"debug on: source label, got [%@]", firstLabel(c));
    NSAttributedString *label = [c candidates:nil][0];
    NSCAssert([[label attribute:QTCandidateAnnotationAttribute atIndex:label.length - 1 effectiveRange:NULL] isEqual:@"debug"], @"label is an annotation");
    for (NSAttributedString *item in [c candidates:nil])
        NSCAssert(![item.string containsString:@"\x1e"] && ![item.string containsString:@"QTD1"], @"marker never shown raw: %@", item.string);
    NSUInteger before = k.committed.length;
    space(c, k);
    NSCAssert([[k.committed substringFromIndex:before] isEqualToString:@"你好吗"], @"commit unchanged with debug on: %@", k.committed);
    QTTestTypeText(c, k, @"wiexin");
    NSCAssert([firstLabel(c) isEqualToString:@"微信 纠错"], @"typo source, got %@", firstLabel(c));
    QTTestCancel(c, k);
    [NSUserDefaults.standardUserDefaults registerDefaults:@{QTDebugCandidateSourcesKey: @NO}];
    QTTestTypeText(c, k, @"nihaom");
    NSCAssert([firstLabel(c) isEqualToString:@"你好吗"], @"debug off again, got %@", firstLabel(c));
    QTTestCancel(c, k);
    printf("PASS: #71 hidden debug display (defaults %s: source label after candidates, commit unchanged, off = plain)\n", QTDebugCandidateSourcesKey.UTF8String);
}

// ---------------------------------------------------------------- 耗时
static double NowMs(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec * 1e3 + t.tv_nsec / 1e6; }
static void latency(NSString *root, QTInputController *c, QTClient *k, NSString *inputsPath) {
    NSString *raw = [NSString stringWithContentsOfFile:inputsPath encoding:NSUTF8StringEncoding error:NULL];
    NSMutableArray<NSString *> *inputs = [NSMutableArray array];
    for (NSString *line in [raw componentsSeparatedByString:@"\n"]) if (line.length && line.length < 60) [inputs addObject:line];
    NSCAssert(inputs.count > 10, @"latency inputs");
    QTAccuracyMetrics *m = [[QTAccuracyMetrics alloc] initWithPath:[root stringByAppendingPathComponent:@"latency/accuracy_stats.json"]];
    [c activateServer:k];
    NSMutableArray<NSNumber *> *extra = [NSMutableArray array];
    for (NSString *input in inputs) {
        NSUInteger n = input.length + 1; // 字母 + 空格上屏
        double best[2][64];
        for (int mode = 0; mode < 2; ++mode) for (NSUInteger i = 0; i < n; ++i) best[mode][i] = 1e9;
        for (int rep = 0; rep < 3; ++rep) {
            for (int step = 0; step < 2; ++step) {
                int mode = (rep + step) % 2;
                [QTAccuracyMetrics setSharedMetrics:mode == 0 ? m : nil];
                for (NSUInteger i = 0; i < n; ++i) {
                    NSString *key = i < input.length ? [input substringWithRange:NSMakeRange(i, 1)] : @" ";
                    double t0 = NowMs();
                    sendKey(c, k, key, i < input.length ? kVK_ANSI_A : kVK_Space, 0);
                    double t = NowMs() - t0;
                    if (t < best[mode][i]) best[mode][i] = t;
                }
                QTTestCancel(c, k);
                [k.committed setString:@""];
            }
        }
        for (NSUInteger i = 0; i < n; ++i) [extra addObject:@(best[0][i] - best[1][i])];
    }
    [QTAccuracyMetrics setSharedMetrics:nil];
    [extra sortUsingSelector:@selector(compare:)];
    double p50 = extra[extra.count / 2].doubleValue, p95 = extra[(NSUInteger)(0.95 * (extra.count - 1))].doubleValue;
    printf("{\"accuracy_latency\":{\"inputs\":%lu,\"keys\":%lu,\"extra_p50_ms\":%.3f,\"extra_p95_ms\":%.3f,\"extra_max_ms\":%.3f}}\n",
           (unsigned long)inputs.count, (unsigned long)extra.count, p50, p95, extra.lastObject.doubleValue);
    NSCAssert(p95 <= 3.0, @"#70 per-key extra p95 %.3fms <= 3ms", p95);
    printf("PASS: #70 per-key extra time with metrics on (p95 %.3fms <= 3ms)\n", p95);
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        NSCAssert(argc >= 3, @"Usage: accuracy-metrics-test shared-dir disposable-profile [latency-inputs]");
        NSError *error;
        NSString *profile = @(argv[2]);
        NSCAssert([QTRimeEngine.sharedEngine startWithSharedDirectory:@(argv[1]) userDirectory:profile error:&error], @"%@", error);
        QTSecureInputEnabled = QTTestSecureEnabled;
        [QTGlossary setSharedGlossary:[[QTGlossary alloc] initWithEntries:@{}]];
        QTTestDate = [NSDate date];
        QTClient *client = [QTClient new];
        QTInputController *controller = [[QTInputController alloc] initWithServer:nil delegate:nil client:client];
        if (argc > 3) { latency(profile, controller, client, @(argv[3])); return 0; }
        modelTests(profile);
        hostTests(profile, controller, client);
        debugDisplayTests(controller, client);
        NSCAssert(QTAccuracyMetrics.sharedMetrics == nil, @"test leaves no shared metrics");
    }
    return 0;
}
