#import "QTAccuracyMetrics.h"

const NSTimeInterval kQTAccuracyDropWindow = 3.0;
const NSUInteger kQTAccuracyMaxDays = 60;
const NSUInteger kQTAccuracyMaxGroups = 16;
NSString *const QTAccuracyMetricsDidChangeNotification = @"QTAccuracyMetricsDidChangeNotification";

static NSString *const QTAccuracyOtherGroup = @"其他";
static const NSUInteger QTAccuracyPositions = 10; // 第 1～9 个、10 以后
const NSUInteger kQTAccuracyMaxBytes = 512 * 1024;
static QTAccuracyMetrics *QTSharedAccuracyMetrics;

@implementation QTAccuracyMetrics {
    NSMutableDictionary<NSString *, NSMutableDictionary<NSString *, NSMutableDictionary *> *> *_days;
    // 这次组合
    NSUInteger _pendingKeys;
    NSMutableArray<NSArray<NSNumber *> *> *_pendingPicks; // @[序号, 首屏个数]
    // 上屏后删除的观察窗
    BOOL _dropOpen;
    NSTimeInterval _dropLast;
    NSUInteger _dropChars, _dropDeleted;
    NSString *_dropDay, *_dropGroup;
    BOOL _dirty, _saveScheduled;
}

+ (instancetype)sharedMetrics { return QTSharedAccuracyMetrics; }
+ (void)setSharedMetrics:(QTAccuracyMetrics *)metrics {
    if (QTSharedAccuracyMetrics && QTSharedAccuracyMetrics != metrics) [QTSharedAccuracyMetrics flush];
    QTSharedAccuracyMetrics = metrics;
}
+ (NSString *)defaultPathForUserDataDirectory:(NSString *)userDataDirectory {
    NSString *base = [userDataDirectory.lastPathComponent isEqualToString:@"rime"] ?
        userDataDirectory.stringByDeletingLastPathComponent : userDataDirectory;
    return [base stringByAppendingPathComponent:@"accuracy_stats.json"];
}

- (instancetype)initWithPath:(NSString *)path {
    self = [super init];
    if (!self) return nil;
    _path = [path copy];
    _uptime = ^NSTimeInterval { return NSProcessInfo.processInfo.systemUptime; };
    _now = ^NSDate * { return [NSDate date]; };
    _pendingPicks = [NSMutableArray array];
    _days = [NSMutableDictionary dictionary];
    [self load];
    return self;
}

#pragma mark - 存取

- (void)load {
    NSData *data = [NSData dataWithContentsOfFile:_path];
    if (!data || data.length > kQTAccuracyMaxBytes) return;
    NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    if (![json isKindOfClass:NSDictionary.class] || ![json[@"version"] isEqual:@1] || ![json[@"days"] isKindOfClass:NSDictionary.class]) return;
    NSDictionary *days = json[@"days"];
    for (NSString *day in days) {
        if (![day isKindOfClass:NSString.class] || ![days[day] isKindOfClass:NSDictionary.class]) continue;
        NSMutableDictionary *groups = [NSMutableDictionary dictionary];
        for (NSString *group in days[day]) {
            NSDictionary *counters = days[day][group];
            if (![group isKindOfClass:NSString.class] || ![counters isKindOfClass:NSDictionary.class]) continue;
            NSMutableDictionary *clean = [NSMutableDictionary dictionary];
            for (NSString *key in counters) {
                id value = counters[key];
                if ([value isKindOfClass:NSNumber.class]) clean[key] = value;
                else if ([key isEqualToString:@"positions"] && [value isKindOfClass:NSArray.class] && [value count] == QTAccuracyPositions)
                    clean[key] = [value mutableCopy];
            }
            groups[group] = clean;
        }
        _days[day] = groups;
    }
    [self prune];
}

- (NSString *)dayKey:(NSDate *)date {
    NSDateComponents *parts = [NSCalendar.currentCalendar components:NSCalendarUnitYear | NSCalendarUnitMonth | NSCalendarUnitDay fromDate:date];
    return [NSString stringWithFormat:@"%04ld-%02ld-%02ld", (long)parts.year, (long)parts.month, (long)parts.day];
}

- (NSString *)dayKeyDaysAgo:(NSUInteger)ago {
    NSDate *date = [NSCalendar.currentCalendar dateByAddingUnit:NSCalendarUnitDay value:-(NSInteger)ago toDate:self.now() options:0];
    return [self dayKey:date];
}

- (void)prune {
    NSString *oldest = [self dayKeyDaysAgo:kQTAccuracyMaxDays - 1];
    for (NSString *day in _days.allKeys) if ([day compare:oldest] == NSOrderedAscending) [_days removeObjectForKey:day];
}

- (NSMutableDictionary *)countersForDay:(NSString *)day group:(NSString *)group {
    NSMutableDictionary *groups = _days[day];
    if (!groups) { groups = [NSMutableDictionary dictionary]; _days[day] = groups; [self prune]; }
    if (!group.length || group.length > 64) group = QTAccuracyOtherGroup;
    // 每天最多 kQTAccuracyMaxGroups 组（含「其他」）。
    if (!groups[group] && groups.count >= kQTAccuracyMaxGroups - (groups[QTAccuracyOtherGroup] ? 0 : 1)) group = QTAccuracyOtherGroup;
    NSMutableDictionary *counters = groups[group];
    if (!counters) { counters = [NSMutableDictionary dictionary]; groups[group] = counters; }
    return counters;
}

static void QTAdd(NSMutableDictionary *counters, NSString *key, NSUInteger value) {
    counters[key] = @([counters[key] unsignedLongLongValue] + value);
}

- (void)changed {
    _dirty = YES;
    [NSNotificationCenter.defaultCenter postNotificationName:QTAccuracyMetricsDidChangeNotification object:self];
    if (_saveScheduled) return;
    _saveScheduled = YES;
    __weak QTAccuracyMetrics *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        QTAccuracyMetrics *metrics = weakSelf;
        if (!metrics) return;
        metrics->_saveScheduled = NO;
        [metrics flush];
    });
}

- (BOOL)flush {
    if (!_dirty) return YES;
    NSData *data = [NSJSONSerialization dataWithJSONObject:@{@"version": @1, @"days": _days} options:NSJSONWritingSortedKeys error:NULL];
    // 文件上限：超了从最早的一天删起（正常 60 天 × 16 组远到不了）。
    while (data.length > kQTAccuracyMaxBytes && _days.count > 1) {
        NSString *oldest = [_days.allKeys sortedArrayUsingSelector:@selector(compare:)].firstObject;
        [_days removeObjectForKey:oldest];
        data = [NSJSONSerialization dataWithJSONObject:@{@"version": @1, @"days": _days} options:NSJSONWritingSortedKeys error:NULL];
    }
    if (!data || data.length > kQTAccuracyMaxBytes) return NO;
    [NSFileManager.defaultManager createDirectoryAtPath:_path.stringByDeletingLastPathComponent withIntermediateDirectories:YES
                                             attributes:@{NSFilePosixPermissions: @0700} error:NULL];
    if (![data writeToFile:_path options:NSDataWritingAtomic error:NULL]) return NO;
    [NSFileManager.defaultManager setAttributes:@{NSFilePosixPermissions: @0600} ofItemAtPath:_path error:NULL];
    _dirty = NO;
    return YES;
}

- (void)clear {
    [_days removeAllObjects];
    [self discardComposition];
    [self closeDropWindow];
    _dirty = YES;
    [self flush];
    [NSFileManager.defaultManager removeItemAtPath:_path error:NULL];
    _dirty = NO;
    [NSNotificationCenter.defaultCenter postNotificationName:QTAccuracyMetricsDidChangeNotification object:self];
}

#pragma mark - 宿主钩子

- (void)noteCompositionKey { if (_pendingKeys < 100000) ++_pendingKeys; }

- (void)notePickAtIndex:(NSUInteger)index firstScreenCount:(NSUInteger)firstScreen {
    if (_pendingPicks.count < 64) [_pendingPicks addObject:@[@(index), @(MIN(firstScreen, (NSUInteger)9))]];
}

- (BOOL)hasPendingPick { return _pendingPicks.count > 0; }

- (void)discardComposition { _pendingKeys = 0; [_pendingPicks removeAllObjects]; }

- (void)noteCommitText:(NSString *)text group:(NSString *)group {
    __block NSUInteger chars = 0;
    [text enumerateSubstringsInRange:NSMakeRange(0, text.length) options:NSStringEnumerationByComposedCharacterSequences
                          usingBlock:^(NSString *s, NSRange r, NSRange e, BOOL *stop) { ++chars; }];
    if (!chars) { [self discardComposition]; return; }
    NSString *day = [self dayKey:self.now()];
    NSMutableDictionary *counters = [self countersForDay:day group:group];
    QTAdd(counters, @"commits", 1);
    QTAdd(counters, @"chars", chars);
    NSMutableArray *positions = counters[@"positions"];
    if (!positions) {
        positions = [NSMutableArray array];
        for (NSUInteger i = 0; i < QTAccuracyPositions; ++i) [positions addObject:@0];
        counters[@"positions"] = positions;
    }
    for (NSArray<NSNumber *> *pick in _pendingPicks) {
        NSUInteger index = pick[0].unsignedIntegerValue, screen = pick[1].unsignedIntegerValue;
        QTAdd(counters, @"picks", 1);
        if (index == 0) QTAdd(counters, @"first", 1);
        if (index < MAX(screen, (NSUInteger)1)) QTAdd(counters, @"screen", 1);
        NSUInteger slot = MIN(index, QTAccuracyPositions - 1);
        positions[slot] = @([positions[slot] unsignedLongLongValue] + 1);
    }
    if (_pendingKeys) { QTAdd(counters, @"keys", _pendingKeys); QTAdd(counters, @"key_chars", chars); }
    [self discardComposition];
    // 打开「上屏后删除」观察窗。
    _dropOpen = YES; _dropLast = self.uptime(); _dropChars = chars; _dropDeleted = 0;
    _dropDay = day; _dropGroup = [group copy];
    [self changed];
}

- (void)noteIdleKey:(BOOL)backspace {
    if (!_dropOpen) return;
    NSTimeInterval now = self.uptime();
    if (!backspace || now - _dropLast > kQTAccuracyDropWindow) { [self closeDropWindow]; return; }
    _dropLast = now;
    ++_dropDeleted;
    NSMutableDictionary *counters = [self countersForDay:_dropDay group:_dropGroup];
    if (_dropDeleted == 1) QTAdd(counters, @"dropped", 1);
    if (_dropDeleted <= _dropChars) QTAdd(counters, @"dropped_chars", 1);
    if (_dropDeleted == _dropChars) QTAdd(counters, @"dropped_all", 1);
    if (_dropDeleted >= _dropChars) [self closeDropWindow];
    [self changed];
}

- (void)closeDropWindow { _dropOpen = NO; _dropDeleted = 0; _dropChars = 0; }

#pragma mark - 汇总

- (NSDictionary *)summaryForDays:(NSUInteger)days {
    NSMutableDictionary<NSString *, NSMutableDictionary *> *result = [NSMutableDictionary dictionary];
    NSString *oldest = [self dayKeyDaysAgo:days ? days - 1 : 0];
    for (NSString *day in _days) {
        if ([day compare:oldest] == NSOrderedAscending) continue;
        for (NSString *group in _days[day]) {
            for (NSString *target in @[group, @""]) {
                NSMutableDictionary *sum = result[target];
                if (!sum) { sum = [NSMutableDictionary dictionary]; result[target] = sum; }
                NSDictionary *counters = _days[day][group];
                for (NSString *key in counters) {
                    if ([key isEqualToString:@"positions"]) {
                        NSMutableArray *positions = sum[key];
                        if (!positions) {
                            positions = [NSMutableArray array];
                            for (NSUInteger i = 0; i < QTAccuracyPositions; ++i) [positions addObject:@0];
                            sum[key] = positions;
                        }
                        NSArray *values = counters[key];
                        for (NSUInteger i = 0; i < QTAccuracyPositions; ++i)
                            positions[i] = @([positions[i] unsignedLongLongValue] + [values[i] unsignedLongLongValue]);
                    } else QTAdd(sum, key, [counters[key] unsignedLongLongValue]);
                }
            }
        }
    }
    return result;
}

+ (NSDictionary<NSString *, NSNumber *> *)ratesForSummary:(NSDictionary *)sum {
    double (^ratio)(NSString *, NSString *) = ^double(NSString *part, NSString *whole) {
        double denominator = [sum[whole] doubleValue];
        return denominator > 0 ? [sum[part] doubleValue] / denominator : NAN;
    };
    return @{@"commits": @([sum[@"commits"] unsignedLongLongValue]), @"picks": @([sum[@"picks"] unsignedLongLongValue]),
             @"first_rate": @(ratio(@"first", @"picks")), @"screen_rate": @(ratio(@"screen", @"picks")),
             @"drop_rate": @(ratio(@"dropped", @"commits")), @"drop_char_rate": @(ratio(@"dropped_chars", @"chars")),
             @"keys_per_char": @(ratio(@"keys", @"key_chars"))};
}

static NSString *QTPercent(NSDictionary *sum, NSString *part, NSString *whole) {
    double denominator = [sum[whole] doubleValue];
    if (denominator <= 0) return @"—";
    return [NSString stringWithFormat:@"%.1f%%", 100.0 * [sum[part] doubleValue] / denominator];
}

static NSString *QTLine(NSDictionary *sum) {
    double keyChars = [sum[@"key_chars"] doubleValue];
    NSString *keys = keyChars > 0 ? [NSString stringWithFormat:@"%.2f", [sum[@"keys"] doubleValue] / keyChars] : @"—";
    return [NSString stringWithFormat:@"上屏 %llu 次 / %llu 字；首选命中 %@，首屏命中 %@，上屏后删除 %@（删掉的字 %@），每字按键 %@",
        [sum[@"commits"] unsignedLongLongValue], [sum[@"chars"] unsignedLongLongValue],
        QTPercent(sum, @"first", @"picks"), QTPercent(sum, @"screen", @"picks"),
        QTPercent(sum, @"dropped", @"commits"), QTPercent(sum, @"dropped_chars", @"chars"), keys];
}

- (NSString *)reportText {
    NSMutableArray *lines = [NSMutableArray array];
    for (NSNumber *span in @[@7, @30]) {
        NSDictionary *summary = [self summaryForDays:span.unsignedIntegerValue];
        if (!summary[@""]) { [lines addObject:[NSString stringWithFormat:@"最近 %@ 天：还没有记录。", span]]; continue; }
        [lines addObject:[NSString stringWithFormat:@"最近 %@ 天　%@", span, QTLine(summary[@""])]];
        NSArray *groups = [[summary.allKeys filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"length > 0"]]
            sortedArrayUsingSelector:@selector(compare:)];
        if (groups.count > 1 || (groups.count == 1 && ![groups[0] isEqualToString:QTAccuracyOtherGroup]))
            for (NSString *group in groups) [lines addObject:[NSString stringWithFormat:@"　· %@：%@", group, QTLine(summary[group])]];
    }
    return [lines componentsJoinedByString:@"\n"];
}

@end
