#import "QTSelectionMemory.h"

static const NSTimeInterval QTDay = 24 * 60 * 60;
// #73 学到的词按天衰减（纠错记忆 #57 还在用，公式见 QTStaleTime）：每条记录记「最后一次用的时间」和
// 「在几天里用过」（days，同一天里连着选多少次都只算 1 天）。热度 = days × e^(−(距上次使用 − Fresh) / Decay)，
// Fresh 以内不衰减；热度 ≥ 1 才交给 Lua，也就是距上次使用 < Fresh + Decay × ln(days) 时有效，最多 Retention。
//
// 最近选择：Fresh 7 天、Decay 7 天、最多 30 天（选过 1 天的 7 天，2 天的 11.9 天，3 天的 14.7 天，
// 5 天的 18.3 天，10 天的 23.1 天，26 天以上 30 天）。
// #94（用户 12-02 定：学过的词按热度排）：热度账本里有的（升级后选过的 6 字以内的词），常用字词位置上排不排第一改由
// 账本的热度决定（quiet_core_zone），别的位置（人名、自造词）选过就一直排第一，所以不再套这个有效期，
// 只按容量（512 条）和 365 天删。账本里没有的（升级前的记录、整句长串）照旧按上面的 #73 有效期。
static const NSTimeInterval QTRecentFresh = 7 * QTDay;
static const NSTimeInterval QTRecentDecay = 7 * QTDay;
static const NSTimeInterval QTRecentLegacyRetention = 30 * QTDay;
static const NSTimeInterval QTRecentRetention = 365 * QTDay;
static const NSUInteger QTRecentCapacity = 512;
static const NSUInteger QTRecentMaximumCount = 1000;
static const NSUInteger QTMaximumDays = 1000;
// #94 热度账本（见 docs/技术评估/94-学过的词照微信按热度排.md）：
// 每个「字母 + 词」一条 [h, t, n, s]：h = 最后一次选时的热度，t = 最后一次选的时间，n = 选过几次，
// s = 最后一次选时的突发热度。
//   再选：h = 旧 h × e^(−间隔 / 1 天) + 1，n + 1，s = 旧 s × e^(−间隔 / 10 秒) + 1（连按照样加热度和次数，
//   只是当下打折——突发热度高时 Lua 把它当「还没热」，几十秒后突发热度衰减完就不影响）。
//   现在的热度 = h × e^(−距上次 / 1 天)；> 0.9 算「热」，距上次 < 0.75 天 × (1 + ln n) 也算热
//   （0.75 天按 Ztype 自己的用户学习回放调，见 quiet_learned_heat.lua）。
// 交给 Lua（属性 quiet_learned_heat）：每行「字母\t词\th\tt\tn\ts」，现在的时间另给（属性 quiet_learned_now，
// 每次开始打字时宿主设），热不热、冷了几天由 Lua 现算（quiet_learned_heat.lua），所以热度变化不用改 revision。
// 只记 6 个字以内的词（和常用字词竞争的都是词；整句、长串不进账本，免得挤掉词）。
// 账本里没有的学过的词（升级前学的、只进了 librime 的）照 #48 的次数规则排（不惊动升级前的排序），所以账本不按
// 30 天删（删了就退回次数规则、可能又排第一），365 天没用才删；最多 1024 条，最旧的先删。
static const NSTimeInterval QTHeatDecay = QTDay;
static const NSTimeInterval QTHeatBurst = 10;   // 突发热度的时间常数（秒）
static const NSTimeInterval QTHeatRetention = 365 * QTDay;
static const NSUInteger QTHeatCapacity = 1024;
static const NSUInteger QTHeatMaximumLength = 6;

static NSTimeInterval QTSystemNow(void) { return NSDate.date.timeIntervalSince1970; }

// 本地日历的第几天（用来数「在几天里用过」）。
static long long QTLocalDay(NSTimeInterval time) {
    NSDate *date = [NSDate dateWithTimeIntervalSince1970:time];
    return (long long)floor((time + [NSTimeZone.localTimeZone secondsFromGMTForDate:date]) / QTDay);
}

// 这条记录到什么时候不再有效（见文件头的公式）。
static NSTimeInterval QTStaleTime(NSTimeInterval time, NSUInteger days, NSTimeInterval fresh, NSTimeInterval decay,
                                  NSTimeInterval retention) {
    return time + MIN(retention, fresh + decay * log((double)MAX(days, (NSUInteger)1)));
}

static NSUInteger QTStoredDays(id value) {
    // 0.16 以前的记录没有 days：按 1 天算（和以前一样 Fresh 以内有效）。
    return [value isKindOfClass:NSNumber.class] ? MAX((NSUInteger)1, MIN([value unsignedIntegerValue], QTMaximumDays)) : 1;
}

static NSString *QTChoiceKey(NSString *input) {
    NSString *key = [[input lowercaseString] stringByReplacingOccurrencesOfString:@"'" withString:@""];
    key = [key stringByReplacingOccurrencesOfString:@" " withString:@""];
    NSCharacterSet *invalid = [[NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyz;"] invertedSet];
    if (!key.length || key.length > 48 || [key rangeOfCharacterFromSet:invalid].location != NSNotFound) return nil;
    return key;
}

// #66：带切分的键「字母|音节长度」（zhegejingdian|3,2,4,4）。长度要加起来正好等于字母数，
// 否则返回 nil（调用方退回只用字母的旧键）。
static NSString *QTPatternKey(NSString *letters, NSString *pattern) {
    if (!letters.length || ![pattern isKindOfClass:NSString.class] || !pattern.length || pattern.length > 64) return nil;
    NSUInteger total = 0;
    for (NSString *piece in [pattern componentsSeparatedByString:@","]) {
        if (!piece.length || piece.length > 2 ||
            [piece rangeOfCharacterFromSet:NSCharacterSet.decimalDigitCharacterSet.invertedSet].location != NSNotFound) return nil;
        NSUInteger n = (NSUInteger)piece.integerValue;
        if (!n) return nil;
        total += n;
    }
    if (total != letters.length) return nil;
    return [NSString stringWithFormat:@"%@|%@", letters, pattern];
}

static NSString *QTKeyLetters(NSString *key) {
    NSRange bar = [key rangeOfString:@"|"];
    return bar.location == NSNotFound ? key : [key substringToIndex:bar.location];
}

// 存盘的键：旧的纯字母键，或 #66 的「字母|长度」键。
static BOOL QTStoredKeyValid(id key) {
    if (![key isKindOfClass:NSString.class]) return NO;
    NSRange bar = [key rangeOfString:@"|"];
    if (bar.location == NSNotFound) return [QTChoiceKey(key) isEqualToString:key];
    NSString *letters = [key substringToIndex:bar.location];
    return [QTChoiceKey(letters) isEqualToString:letters] &&
        [QTPatternKey(letters, [key substringFromIndex:bar.location + 1]) isEqualToString:key];
}

static BOOL QTChoiceTextValid(id text) {
    return [text isKindOfClass:NSString.class] && [text length] && [text length] <= 64 &&
        [text rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location == NSNotFound;
}

@interface QTSelectionMemorySnapshot ()
@property(nonatomic, weak) QTSelectionMemory *owner;
@property(nonatomic, copy) NSDictionary<NSString *, NSDictionary *> *choices;
@property(nonatomic, copy) NSDictionary<NSString *, NSArray *> *heat;
@property(nonatomic, copy, readwrite) NSString *revision;
@end
@implementation QTSelectionMemorySnapshot
@end

// #94 热度账本的键：「字母\t词」（字母同最近选择的纯字母键，不带 #66 的切分）。
static NSString *QTHeatKey(NSString *letters, NSString *text) { return [NSString stringWithFormat:@"%@\t%@", letters, text]; }

// 一条账本记录存成 [h, t, n, s]（数组比字典写盘快，满 1024 条时每次选词省约 1 毫秒）。
static double QTHeatH(NSArray *entry) { return [entry[0] doubleValue]; }
static NSTimeInterval QTHeatT(NSArray *entry) { return [entry[1] doubleValue]; }
static NSUInteger QTHeatN(NSArray *entry) { return [entry[2] unsignedIntegerValue]; }
static double QTHeatS(NSArray *entry) { return entry.count > 3 ? [entry[3] doubleValue] : 0; }
// 现在的热度。
static double QTHeatNow(NSArray *entry, NSTimeInterval now) {
    return QTHeatH(entry) * exp(-MAX(0, now - QTHeatT(entry)) / QTHeatDecay);
}

@implementation QTSelectionMemory {
    NSString *_path;
    NSMutableDictionary<NSString *, NSDictionary *> *_choices;
    NSMutableDictionary<NSString *, NSArray *> *_heat;
    NSMutableDictionary<NSString *, NSString *> *_heatLines;
    // 最近选择每条的那一行，按「记录对象本身」缓存（记录是不可变字典，换了就重算）。
    NSMutableDictionary<NSString *, NSArray *> *_choiceLines;
    NSTimeInterval _nextExpiry;
    NSTimeInterval (^_clock)(void);
}
@synthesize revision = _revision;
@synthesize serializedChoices = _serializedChoices;
@synthesize serializedHeat = _serializedHeat;
- (instancetype)initWithPath:(NSString *)path {
    return [self initWithPath:path clock:nil];
}
- (NSTimeInterval)now { return _clock ? _clock() : QTSystemNow(); }
- (instancetype)initWithPath:(NSString *)path clock:(NSTimeInterval (^)(void))clock {
    self = [super init];
    if (!self) return nil;
    _clock = [clock copy];
    _path = [path copy];
    _choices = [NSMutableDictionary dictionary];
    _heat = [NSMutableDictionary dictionary];
    _heatLines = [NSMutableDictionary dictionary];
    _choiceLines = [NSMutableDictionary dictionary];
    NSDictionary *attributes = [NSFileManager.defaultManager attributesOfItemAtPath:path error:NULL];
    if ([attributes[NSFileSize] unsignedLongLongValue] <= 1024 * 1024) {
        NSData *data = [NSData dataWithContentsOfFile:path];
        id saved = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
        if ([saved isKindOfClass:NSDictionary.class] && [saved[@"entries"] isKindOfClass:NSDictionary.class]) {
            NSTimeInterval now = [self now];
            NSDictionary *entries = saved[@"entries"];
            // Size bounds apply before sorting or copying untrusted local data.
            if (entries.count <= QTRecentCapacity) for (id key in entries) {
                id value = entries[key];
                if (!QTStoredKeyValid(key) ||
                    ![value isKindOfClass:NSDictionary.class] || !QTChoiceTextValid(value[@"text"]) ||
                    ![value[@"time"] isKindOfClass:NSNumber.class]) continue;
                NSTimeInterval time = [value[@"time"] doubleValue];
                if (!isfinite(time) || time > now || now - time >= QTRecentRetention) continue;
                // #48: optional pick count; files written before it have none (= 1).
                NSUInteger count = [value[@"count"] isKindOfClass:NSNumber.class] ?
                    MIN([value[@"count"] unsignedIntegerValue], QTRecentMaximumCount) : 1;
                NSMutableDictionary *choice = [@{@"text": value[@"text"], @"time": @(time)} mutableCopy];
                if (count > 1) choice[@"count"] = @(count);
                // #73：旧文件没有 days，原样不补（读的时候当 1 天），撤销放回时和原来一模一样。
                if ([value[@"days"] isKindOfClass:NSNumber.class]) choice[@"days"] = @(QTStoredDays(value[@"days"]));
                _choices[key] = [choice copy];
            }
            id heat = saved[@"heat"];
            if ([heat isKindOfClass:NSDictionary.class]) {
                if ([heat count] <= QTHeatCapacity) for (id key in heat) {
                    id value = heat[key];
                    if (![key isKindOfClass:NSString.class] || ![value isKindOfClass:NSArray.class] || [value count] < 3 || [value count] > 4) continue;
                    NSArray *parts = [key componentsSeparatedByString:@"\t"];
                    if (parts.count != 2 || ![QTChoiceKey(parts[0]) isEqualToString:parts[0]] || !QTChoiceTextValid(parts[1]) ||
                        [parts[1] length] > QTHeatMaximumLength) continue;
                    if (![value[0] isKindOfClass:NSNumber.class] || ![value[1] isKindOfClass:NSNumber.class] ||
                        ![value[2] isKindOfClass:NSNumber.class] || ([value count] > 3 && ![value[3] isKindOfClass:NSNumber.class])) continue;
                    double h = QTHeatH(value), t = QTHeatT(value);
                    if (!isfinite(h) || h < 0 || !isfinite(t) || t > now || now - t >= QTHeatRetention) continue;
                    double spur = QTHeatS(value);
                    if (!isfinite(spur) || spur < 0) continue;
                    _heat[key] = @[@(MIN(h, 1e6)), @(t), @(MAX((NSUInteger)1, MIN(QTHeatN(value), QTRecentMaximumCount))), @(MIN(spur, 1e6))];
                }
            }
        }
    }
    [self rebuild];
    return self;
}
- (void)rebuild {
    NSTimeInterval now = [self now];
    _nextExpiry = DBL_MAX;
    // #94 热度账本：过期的删掉、超出容量删最旧的。每条的那一行缓存着（_heatLines），这里只拼起来。
    for (NSString *key in _heat.allKeys)
        if (now - QTHeatT(_heat[key]) >= QTHeatRetention) { [_heat removeObjectForKey:key]; [_heatLines removeObjectForKey:key]; }
    if (_heat.count > QTHeatCapacity) {
        NSArray *oldest = [_heat.allKeys sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
            return [self->_heat[a][1] compare:self->_heat[b][1]];
        }];
        for (NSUInteger i = 0; i + QTHeatCapacity < oldest.count; ++i) { [_heat removeObjectForKey:oldest[i]]; [_heatLines removeObjectForKey:oldest[i]]; }
    }
    NSMutableString *heat = [NSMutableString stringWithCapacity:_heat.count * 32];
    for (NSString *key in _heat) {
        NSString *line = _heatLines[key];
        if (!line) {
            NSArray *entry = _heat[key];
            line = [NSString stringWithFormat:@"%@\t%.4f\t%.1f\t%lu\t%.4f\n", key, QTHeatH(entry), QTHeatT(entry), (unsigned long)QTHeatN(entry),
                    QTHeatS(entry)];
            _heatLines[key] = line;
        }
        [heat appendString:line];
        _nextExpiry = MIN(_nextExpiry, QTHeatT(_heat[key]) + QTHeatRetention);
    }
    for (NSString *key in _choices.allKeys)
        if (now - [_choices[key][@"time"] doubleValue] >= QTRecentRetention) [_choices removeObjectForKey:key];
    if (_choices.count > QTRecentCapacity) {
        NSArray *newest = [_choices.allKeys sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
            return [self->_choices[b][@"time"] compare:self->_choices[a][@"time"]];
        }];
        for (NSUInteger i = QTRecentCapacity; i < newest.count; ++i) [_choices removeObjectForKey:newest[i]];
    }
    NSMutableArray *lines = [NSMutableArray array];
    for (NSString *key in [_choices.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        NSDictionary *choice = _choices[key];
        NSTimeInterval time = [choice[@"time"] doubleValue];
        // #94：账本里没有的照 #73：热度不够的留着记账、不交给 Lua，30 天删。
        if (!_heat[QTHeatKey(QTKeyLetters(key), choice[@"text"])]) {
            if (now - time >= QTRecentLegacyRetention) { [_choices removeObjectForKey:key]; continue; }
            NSTimeInterval stale = QTStaleTime(time, QTStoredDays(choice[@"days"]), QTRecentFresh, QTRecentDecay, QTRecentLegacyRetention);
            if (now >= stale) { _nextExpiry = MIN(_nextExpiry, time + QTRecentLegacyRetention); continue; }
            _nextExpiry = MIN(_nextExpiry, stale);
        }
        NSArray *cached = _choiceLines[key];
        if (cached.firstObject != choice) {
            // #48: third column (pick count) only when chosen more than once, so a
            // single pick keeps the old two-column record; quiet_recent_choices.lua reads both.
            NSUInteger count = [choice[@"count"] unsignedIntegerValue];
            cached = @[choice, count > 1 ? [NSString stringWithFormat:@"%@\t%@\t%lu", key, choice[@"text"], (unsigned long)count]
                                         : [NSString stringWithFormat:@"%@\t%@", key, choice[@"text"]]];
            _choiceLines[key] = cached;
        }
        [lines addObject:cached[1]];
        _nextExpiry = MIN(_nextExpiry, time + QTRecentRetention);
    }
    if (_choiceLines.count > _choices.count)
        for (NSString *key in _choiceLines.allKeys) if (!_choices[key]) [_choiceLines removeObjectForKey:key];
    _serializedChoices = lines.count ? [[lines componentsJoinedByString:@"\n"] stringByAppendingString:@"\n"] : @"";
    _serializedHeat = [heat copy];
    _revision = NSUUID.UUID.UUIDString;
}
- (NSString *)revision {
    if ([self now] >= _nextExpiry) [self rebuild];
    return _revision;
}
- (NSString *)serializedChoices {
    if ([self now] >= _nextExpiry) [self rebuild];
    return _serializedChoices;
}
- (NSString *)serializedHeat {
    if ([self now] >= _nextExpiry) [self rebuild];
    return _serializedHeat;
}
// 同一串字母的所有记录（旧键和各种切分的 #66 键）。
- (NSArray<NSString *> *)keysForLetters:(NSString *)letters {
    NSMutableArray *keys = [NSMutableArray array];
    for (NSString *key in _choices) if ([QTKeyLetters(key) isEqualToString:letters]) [keys addObject:key];
    return keys;
}
- (void)recordText:(NSString *)text input:(NSString *)input {
    [self recordText:text input:input pattern:nil];
}
- (void)recordText:(NSString *)text input:(NSString *)input pattern:(NSString *)pattern {
    [self recordText:text input:input pattern:pattern heat:YES];
}
- (void)recordText:(NSString *)text input:(NSString *)input pattern:(NSString *)pattern heat:(BOOL)recordHeat {
    NSString *letters = QTChoiceKey(input);
    if (!letters || !QTChoiceTextValid(text)) return;
    NSString *key = (pattern ? QTPatternKey(letters, pattern) : nil) ?: letters;
    // #66：同一串字母只留一条：改选别的词（或同一个词换了切分）就替换掉旧的，
    // 旧的不再排第一（被推翻就降级）。
    // #48: count consecutive picks of the same text for this input.
    NSDictionary *old = nil;
    for (NSString *existing in [self keysForLetters:letters]) {
        if ([_choices[existing][@"text"] isEqualToString:text] &&
            ([existing isEqualToString:key] || [existing isEqualToString:letters])) old = _choices[existing];
        [_choices removeObjectForKey:existing];
    }
    NSUInteger count = old ? MAX([old[@"count"] unsignedIntegerValue], (NSUInteger)1) + 1 : 1;
    count = MIN(count, QTRecentMaximumCount);
    NSTimeInterval now = [self now];
    // #73：换了一天再选才多算一天；同一天里刷多少次都是 1 天。
    NSUInteger days = old ? QTStoredDays(old[@"days"]) : 0;
    if (!old || QTLocalDay(now) > QTLocalDay([old[@"time"] doubleValue])) days = MIN(days + 1, QTMaximumDays);
    NSNumber *time = @(now);
    _choices[key] = count > 1 ? @{@"text": [text copy], @"time": time, @"count": @(count), @"days": @(days)}
                              : @{@"text": [text copy], @"time": time, @"days": @(days)};
    // #94 热度：旧热度按天衰减再 +1，突发热度按 10 秒衰减再 +1（连按照样加）。改选别的词不动别的词的热度。
    if (recordHeat && text.length <= QTHeatMaximumLength) {
        NSString *heatKey = QTHeatKey(letters, text);
        NSArray *entry = _heat[heatKey];
        double h = entry ? QTHeatNow(entry, now) : 0;
        double spur = entry ? QTHeatS(entry) * exp(-MAX(0, now - QTHeatT(entry)) / QTHeatBurst) : 0;
        NSUInteger picks = MIN((entry ? QTHeatN(entry) : 0) + 1, QTRecentMaximumCount);
        _heat[heatKey] = @[@(h + 1), time, @(picks), @(spur + 1)];
        [_heatLines removeObjectForKey:heatKey];
    }
    [self rebuild];
    [self persist];
}
- (void)removeText:(NSString *)text input:(NSString *)input {
    NSString *letters = QTChoiceKey(input);
    if (!letters) return;
    BOOL removed = NO;
    for (NSString *key in [self keysForLetters:letters])
        if ([_choices[key][@"text"] isEqualToString:text]) { [_choices removeObjectForKey:key]; removed = YES; }
    if (_heat[QTHeatKey(letters, text)]) {
        [_heat removeObjectForKey:QTHeatKey(letters, text)];
        [_heatLines removeObjectForKey:QTHeatKey(letters, text)];
        removed = YES;
    }
    if (removed) { [self rebuild]; [self persist]; }
}
- (QTSelectionMemorySnapshot *)snapshot {
    QTSelectionMemorySnapshot *snapshot = [QTSelectionMemorySnapshot new];
    snapshot.owner = self;
    snapshot.revision = self.revision; // Apply normal expiry before capturing.
    snapshot.choices = _choices;
    snapshot.heat = _heat;
    return snapshot;
}
- (BOOL)restoreSnapshot:(QTSelectionMemorySnapshot *)snapshot ifCurrentRevision:(NSString *)revision {
    if (![snapshot isKindOfClass:QTSelectionMemorySnapshot.class] || snapshot.owner != self ||
        !revision.length || ![self.revision isEqualToString:revision]) return NO;
    NSMutableDictionary *currentChoices = _choices, *currentHeat = _heat;
    NSString *currentRevision = _revision, *currentSerialized = _serializedChoices, *currentHeatText = _serializedHeat;
    NSTimeInterval currentExpiry = _nextExpiry;
    _choices = [snapshot.choices mutableCopy];
    _heat = [snapshot.heat mutableCopy] ?: [NSMutableDictionary dictionary];
    NSMutableDictionary *currentLines = _heatLines;
    _heatLines = [NSMutableDictionary dictionary];
    [self rebuild]; // Never revive an entry that has already expired.
    if ([self persist]) return YES;
    _choices = currentChoices;
    _heat = currentHeat;
    _heatLines = currentLines;
    _revision = currentRevision;
    _serializedChoices = currentSerialized;
    _serializedHeat = currentHeatText;
    _nextExpiry = currentExpiry;
    return NO;
}
- (BOOL)persist {
    NSData *data = [NSJSONSerialization dataWithJSONObject:@{@"version": @1, @"entries": _choices, @"heat": _heat} options:0 error:NULL];
    if ([data writeToFile:_path options:NSDataWritingAtomic error:NULL]) {
        [NSFileManager.defaultManager setAttributes:@{NSFilePosixPermissions: @0600} ofItemAtPath:_path error:NULL];
        return YES;
    }
    return NO;
}
@end

#pragma mark - #45 英文常用词

static const NSUInteger QTEnglishCapacity = 1000;
static const NSUInteger QTEnglishStreakCapacity = 512;
static const NSTimeInterval QTEnglishRetention = 180 * 24 * 60 * 60;
// 选过 2 次才在前缀下提前；同一前缀连选 2 次才排第 1。
static const NSUInteger QTEnglishMinimumCount = 2;
static const NSUInteger QTEnglishLeadStreak = 2;

static NSString *QTEnglishKey(NSString *text) {
    return [[text lowercaseString] stringByReplacingOccurrencesOfString:@" " withString:@""];
}

static NSString *QTEnglishInputKey(NSString *input) {
    NSString *key = [[input lowercaseString] stringByReplacingOccurrencesOfString:@"'" withString:@""];
    key = [key stringByReplacingOccurrencesOfString:@" " withString:@""];
    NSCharacterSet *invalid = [[NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyz"] invertedSet];
    if (key.length < 2 || key.length > 32 || [key rangeOfCharacterFromSet:invalid].location != NSNotFound) return nil;
    return key;
}

@implementation QTEnglishMemory {
    NSString *_path;
    // text（原样大小写）→ {count, last, raw}
    NSMutableDictionary<NSString *, NSDictionary *> *_words;
    // 前缀 → {text, streak, time}
    NSMutableDictionary<NSString *, NSDictionary *> *_streaks;
}
@synthesize revision = _revision;
@synthesize serialized = _serialized;

+ (BOOL)isEnglishWord:(NSString *)text {
    if (![text isKindOfClass:NSString.class] || text.length < 2 || text.length > 32) return NO;
    unichar first = [text characterAtIndex:0];
    if (!((first >= 'a' && first <= 'z') || (first >= 'A' && first <= 'Z'))) return NO;
    unichar previous = 0;
    for (NSUInteger i = 0; i < text.length; ++i) {
        unichar c = [text characterAtIndex:i];
        BOOL ok = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') ||
            c == '.' || c == '+' || c == '-' || c == '#' || (c == ' ' && previous != ' ');
        if (!ok) return NO;
        previous = c;
    }
    return [text characterAtIndex:text.length - 1] != ' ';
}

- (NSTimeInterval)now { return _clock ? _clock() : NSDate.date.timeIntervalSince1970; }

- (instancetype)initWithPath:(NSString *)path {
    if (!(self = [super init])) return nil;
    _path = [path copy];
    _words = [NSMutableDictionary dictionary];
    _streaks = [NSMutableDictionary dictionary];
    NSDictionary *attributes = [NSFileManager.defaultManager attributesOfItemAtPath:path error:NULL];
    if ([attributes[NSFileSize] unsignedLongLongValue] <= 1024 * 1024) {
        NSData *data = [NSData dataWithContentsOfFile:path];
        id saved = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
        if ([saved isKindOfClass:NSDictionary.class]) {
            id words = saved[@"words"], streaks = saved[@"streaks"];
            if ([words isKindOfClass:NSDictionary.class] && [words count] <= QTEnglishCapacity * 2) for (id text in words) {
                id value = words[text];
                if (![QTEnglishMemory isEnglishWord:text] || ![value isKindOfClass:NSDictionary.class] ||
                    ![value[@"count"] isKindOfClass:NSNumber.class] || ![value[@"last"] isKindOfClass:NSNumber.class]) continue;
                NSUInteger count = MIN([value[@"count"] unsignedIntegerValue], (NSUInteger)100000);
                double last = [value[@"last"] doubleValue];
                if (!count || !isfinite(last)) continue;
                _words[text] = @{@"count": @(count), @"last": @(last), @"raw": @([value[@"raw"] boolValue])};
            }
            if ([streaks isKindOfClass:NSDictionary.class] && [streaks count] <= QTEnglishStreakCapacity * 2) for (id prefix in streaks) {
                id value = streaks[prefix];
                if (![prefix isKindOfClass:NSString.class] || ![QTEnglishInputKey(prefix) isEqualToString:prefix] ||
                    ![value isKindOfClass:NSDictionary.class] || ![QTEnglishMemory isEnglishWord:value[@"text"]] ||
                    ![value[@"streak"] isKindOfClass:NSNumber.class] || ![value[@"time"] isKindOfClass:NSNumber.class]) continue;
                _streaks[prefix] = @{@"text": value[@"text"], @"streak": @(MIN([value[@"streak"] unsignedIntegerValue], (NSUInteger)1000)),
                                     @"time": @([value[@"time"] doubleValue])};
            }
        }
    }
    [self rebuild];
    return self;
}

- (void)rebuild {
    NSTimeInterval now = [self now];
    for (NSString *text in _words.allKeys)
        if (now - [_words[text][@"last"] doubleValue] >= QTEnglishRetention) [_words removeObjectForKey:text];
    if (_words.count > QTEnglishCapacity) {
        NSArray *oldest = [_words.allKeys sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
            return [self->_words[a][@"last"] compare:self->_words[b][@"last"]];
        }];
        for (NSUInteger i = 0; i < oldest.count - QTEnglishCapacity; ++i) [_words removeObjectForKey:oldest[i]];
    }
    for (NSString *prefix in _streaks.allKeys)
        if (!_words[_streaks[prefix][@"text"]] || now - [_streaks[prefix][@"time"] doubleValue] >= QTEnglishRetention)
            [_streaks removeObjectForKey:prefix];
    if (_streaks.count > QTEnglishStreakCapacity) {
        NSArray *oldest = [_streaks.allKeys sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
            return [self->_streaks[a][@"time"] compare:self->_streaks[b][@"time"]];
        }];
        for (NSUInteger i = 0; i < oldest.count - QTEnglishStreakCapacity; ++i) [_streaks removeObjectForKey:oldest[i]];
    }
    NSMutableString *wire = [NSMutableString string];
    for (NSString *text in [_words.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        NSDictionary *word = _words[text];
        if ([word[@"count"] unsignedIntegerValue] < QTEnglishMinimumCount) continue;
        [wire appendFormat:@"W\t%@\t%@\t%@\t%d\n", QTEnglishKey(text), text, word[@"count"], [word[@"raw"] boolValue] ? 1 : 0];
    }
    for (NSString *prefix in [_streaks.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        NSDictionary *streak = _streaks[prefix];
        if ([streak[@"streak"] unsignedIntegerValue] < QTEnglishLeadStreak) continue;
        [wire appendFormat:@"S\t%@\t%@\t%@\n", prefix, streak[@"text"], streak[@"streak"]];
    }
    _serialized = [wire copy];
    _revision = NSUUID.UUID.UUIDString;
}

- (BOOL)persist {
    NSData *data = [NSJSONSerialization dataWithJSONObject:@{@"version": @1, @"words": _words, @"streaks": _streaks} options:0 error:NULL];
    if (![data writeToFile:_path options:NSDataWritingAtomic error:NULL]) return NO;
    [NSFileManager.defaultManager setAttributes:@{NSFilePosixPermissions: @0600} ofItemAtPath:_path error:NULL];
    return YES;
}

- (BOOL)recordWord:(NSString *)text input:(NSString *)input raw:(BOOL)raw {
    if (![QTEnglishMemory isEnglishWord:text]) return NO;
    NSString *typed = QTEnglishInputKey(input);
    if (raw) {
        // 原样上屏只认纯小写字母，而且必须就是打的那串字母。
        if (!typed || ![typed isEqualToString:text]) return NO;
    }
    NSTimeInterval now = [self now];
    NSDictionary *old = _words[text];
    NSUInteger count = [old[@"count"] unsignedIntegerValue] + 1;
    BOOL wasRaw = old ? [old[@"raw"] boolValue] : YES;
    _words[text] = @{@"count": @(count), @"last": @(now), @"raw": @(wasRaw && raw)};
    NSString *key = QTEnglishKey(text);
    if (typed && typed.length < key.length && [key hasPrefix:typed]) {
        NSDictionary *streak = _streaks[typed];
        NSUInteger value = [streak[@"text"] isEqualToString:text] ? [streak[@"streak"] unsignedIntegerValue] + 1 : 1;
        _streaks[typed] = @{@"text": text, @"streak": @(value), @"time": @(now)};
    } else if (typed) {
        [_streaks removeObjectForKey:typed];
    }
    [self rebuild];
    [self persist];
    return YES;
}

- (void)clearStreakForInput:(NSString *)input {
    NSString *typed = QTEnglishInputKey(input);
    if (!typed || !_streaks[typed]) return;
    [_streaks removeObjectForKey:typed];
    [self rebuild];
    [self persist];
}

- (void)removeWord:(NSString *)text {
    if (!_words[text]) return;
    [_words removeObjectForKey:text];
    [self rebuild];
    [self persist];
}
@end

#pragma mark - #57 记住改过的错

// #73 纠错记忆也按天衰减（公式见文件头）：Fresh 30 天、Decay 30 天、最多 90 天。
// 改过 1 天的 30 天有效，2 天的 50.8 天，3 天的 63 天，5 天以上 90 天。0.15 是一律 90 天。
static const NSTimeInterval QTCorrectionFresh = 30 * QTDay;
static const NSTimeInterval QTCorrectionDecay = 30 * QTDay;
static const NSTimeInterval QTCorrectionRetention = 90 * QTDay;
static const NSUInteger QTCorrectionCapacity = 512;

@implementation QTCorrectionMemory {
    NSString *_path;
    NSMutableDictionary<NSString *, NSDictionary *> *_entries;
    NSTimeInterval _nextExpiry;
    NSTimeInterval (^_clock)(void);
}
@synthesize revision = _revision;
@synthesize serialized = _serialized;

- (instancetype)initWithPath:(NSString *)path {
    return [self initWithPath:path clock:nil];
}
- (NSTimeInterval)now { return _clock ? _clock() : QTSystemNow(); }
- (NSString *)revision {
    if ([self now] >= _nextExpiry) [self rebuild];
    return _revision;
}
- (NSString *)serialized {
    if ([self now] >= _nextExpiry) [self rebuild];
    return _serialized;
}

- (instancetype)initWithPath:(NSString *)path clock:(NSTimeInterval (^)(void))clock {
    if (!(self = [super init])) return nil;
    _clock = [clock copy];
    _path = [path copy];
    _entries = [NSMutableDictionary dictionary];
    NSDictionary *attributes = [NSFileManager.defaultManager attributesOfItemAtPath:path error:NULL];
    if ([attributes[NSFileSize] unsignedLongLongValue] <= 1024 * 1024) {
        NSData *data = [NSData dataWithContentsOfFile:path];
        id saved = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
        id entries = [saved isKindOfClass:NSDictionary.class] ? saved[@"entries"] : nil;
        if ([entries isKindOfClass:NSDictionary.class] && [entries count] <= QTCorrectionCapacity * 2) {
            NSTimeInterval now = [self now];
            for (id key in entries) {
                id value = entries[key];
                if (!QTStoredKeyValid(key) ||
                    ![value isKindOfClass:NSDictionary.class] || !QTChoiceTextValid(value[@"text"]) ||
                    ![value[@"time"] isKindOfClass:NSNumber.class]) continue;
                NSTimeInterval time = [value[@"time"] doubleValue];
                if (!isfinite(time) || time > now || now - time >= QTCorrectionRetention) continue;
                NSUInteger count = [value[@"count"] isKindOfClass:NSNumber.class] ?
                    MAX((NSUInteger)1, MIN([value[@"count"] unsignedIntegerValue], (NSUInteger)1000)) : 1;
                NSMutableDictionary *entry = [@{@"text": value[@"text"], @"time": @(time), @"count": @(count)} mutableCopy];
                if ([value[@"days"] isKindOfClass:NSNumber.class]) entry[@"days"] = @(QTStoredDays(value[@"days"]));
                _entries[key] = [entry copy];
            }
        }
    }
    [self rebuild];
    return self;
}

- (void)rebuild {
    NSTimeInterval now = [self now];
    for (NSString *key in _entries.allKeys)
        if (now - [_entries[key][@"time"] doubleValue] >= QTCorrectionRetention) [_entries removeObjectForKey:key];
    NSArray *newest = [_entries.allKeys sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        return [self->_entries[b][@"time"] compare:self->_entries[a][@"time"]];
    }];
    for (NSUInteger i = QTCorrectionCapacity; i < newest.count; ++i) [_entries removeObjectForKey:newest[i]];
    NSMutableString *wire = [NSMutableString string];
    _nextExpiry = DBL_MAX;
    for (NSString *key in [_entries.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        NSDictionary *entry = _entries[key];
        NSTimeInterval time = [entry[@"time"] doubleValue];
        NSTimeInterval stale = QTStaleTime(time, QTStoredDays(entry[@"days"]), QTCorrectionFresh, QTCorrectionDecay,
                                           QTCorrectionRetention);
        if (now >= stale) { _nextExpiry = MIN(_nextExpiry, time + QTCorrectionRetention); continue; }
        _nextExpiry = MIN(_nextExpiry, stale);
        [wire appendFormat:@"%@\t%@\n", key, entry[@"text"]];
    }
    _serialized = [wire copy];
    _revision = NSUUID.UUID.UUIDString;
}

- (BOOL)persist {
    NSData *data = [NSJSONSerialization dataWithJSONObject:@{@"version": @1, @"entries": _entries} options:0 error:NULL];
    if (![data writeToFile:_path options:NSDataWritingAtomic error:NULL]) return NO;
    [NSFileManager.defaultManager setAttributes:@{NSFilePosixPermissions: @0600} ofItemAtPath:_path error:NULL];
    return YES;
}

- (BOOL)recordText:(NSString *)text input:(NSString *)input {
    NSString *key = QTChoiceKey(input);
    if (!key || !QTChoiceTextValid(text)) return NO;
    NSDictionary *old = _entries[key];
    BOOL same = [old[@"text"] isEqualToString:text];
    NSUInteger count = same ? MIN([old[@"count"] unsignedIntegerValue] + 1, (NSUInteger)1000) : 1;
    NSTimeInterval now = [self now];
    NSUInteger days = same ? QTStoredDays(old[@"days"]) : 0;
    if (!same || QTLocalDay(now) > QTLocalDay([old[@"time"] doubleValue])) days = MIN(days + 1, QTMaximumDays);
    _entries[key] = @{@"text": [text copy], @"time": @(now), @"count": @(count), @"days": @(days)};
    [self rebuild];
    [self persist];
    return YES;
}

- (void)removeText:(NSString *)text input:(NSString *)input {
    NSString *key = QTChoiceKey(input);
    if (!key || ![_entries[key][@"text"] isEqualToString:text]) return;
    [_entries removeObjectForKey:key];
    [self rebuild];
    [self persist];
}

- (NSDictionary *)entriesSnapshot { return [_entries copy]; }

- (BOOL)restoreEntries:(NSDictionary *)entries ifCurrentRevision:(NSString *)revision {
    if (![entries isKindOfClass:NSDictionary.class] || !revision.length || ![_revision isEqualToString:revision]) return NO;
    NSMutableDictionary *current = _entries;
    NSString *currentRevision = _revision, *currentSerialized = _serialized;
    _entries = [entries mutableCopy];
    [self rebuild];
    if ([self persist]) return YES;
    _entries = current; _revision = currentRevision; _serialized = currentSerialized;
    return NO;
}
@end
