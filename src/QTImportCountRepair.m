#import "QTImportCountRepair.h"
#import "QTForeignDictionary.h"
#import "QTRimeEngine.h"

static NSString *const QTRepairStateName = @"import-count-repair.json";
static NSString *const QTRepairTargetsName = @"import-count-repair-targets.tsv";
static NSString *const QTRepairBackupPrefix = @"quiet_pinyin-before-count-repair-";
static NSString *const QTForeignStateName = @"foreign-dictionary-import.json";

@implementation QTUserDBEntry
- (instancetype)initWithCount:(NSInteger)count tick:(unsigned long long)tick {
    if ((self = [super init])) { _count = count; _tick = tick; }
    return self;
}
@end

@implementation QTImportCountRepairStats
- (instancetype)init { if ((self = [super init])) _mode = @""; return self; }
@end

@implementation QTImportCountRepair

#pragma mark - 读数据

+ (NSDictionary<NSString *, QTUserDBEntry *> *)entriesFromSnapshotAtPath:(NSString *)path {
    NSString *text = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL];
    if (!text) return nil;
    NSMutableDictionary *entries = [NSMutableDictionary dictionary];
    for (NSString *line in [text componentsSeparatedByString:@"\n"]) @autoreleasepool {
        if (!line.length || [line hasPrefix:@"#"]) continue;
        NSRange tab = [line rangeOfString:@"\t" options:NSBackwardsSearch];
        if (tab.location == NSNotFound) continue;
        NSString *key = [line substringToIndex:tab.location];
        NSInteger count = 0; unsigned long long tick = 0; BOOL hasCount = NO;
        for (NSString *field in [[line substringFromIndex:NSMaxRange(tab)] componentsSeparatedByString:@" "]) {
            if ([field hasPrefix:@"c="]) { count = [field substringFromIndex:2].integerValue; hasCount = YES; }
            else if ([field hasPrefix:@"t="]) tick = strtoull([field substringFromIndex:2].UTF8String, NULL, 10);
        }
        // 键是「拼音 空格 Tab 词」；值没有 c= 的不是词条。
        if (hasCount && [key containsString:@" \t"]) entries[key] = [[QTUserDBEntry alloc] initWithCount:count tick:tick];
    }
    return entries;
}

+ (NSString *)baselineSnapshotInDirectory:(NSString *)backupDirectory {
    NSString *oldest = nil; NSDate *oldestDate = nil;
    for (NSString *name in [NSFileManager.defaultManager contentsOfDirectoryAtPath:backupDirectory error:NULL]) {
        if (![name hasPrefix:@"quiet_pinyin-"] || ![name hasSuffix:@".userdb.txt"] || [name hasPrefix:QTRepairBackupPrefix]) continue;
        NSString *path = [backupDirectory stringByAppendingPathComponent:name];
        NSDate *date = [NSFileManager.defaultManager attributesOfItemAtPath:path error:NULL].fileModificationDate;
        if (date && (!oldestDate || [date compare:oldestDate] == NSOrderedAscending)) { oldest = path; oldestDate = date; }
    }
    return oldest;
}

+ (NSDictionary<NSString *, NSNumber *> *)weTypeCountsFromDirectory:(NSString *)directory {
    NSArray<QTForeignWord *> *words = [QTForeignDictionary wordsFromWeTypeDirectory:directory error:NULL];
    if (!words.count) return nil;
    NSMutableDictionary *counts = [NSMutableDictionary dictionaryWithCapacity:words.count];
    for (QTForeignWord *word in words) {
        NSString *key = [NSString stringWithFormat:@"%@ \t%@", word.code, word.text];
        if ([counts[key] unsignedIntegerValue] < word.count) counts[key] = @(word.count);
    }
    return counts;
}

#pragma mark - 算新次数

// recount 只接受规范拼音（和 QTUserDictionary 的导入校验一致）；别的词条不碰，免得整批被拒。
static BOOL QTRepairableKey(NSString *key) {
    static NSRegularExpression *pattern;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ pattern = [NSRegularExpression regularExpressionWithPattern:@"^[a-zü]+(?: [a-zü]+)* \t[^\t\n]{1,512}$" options:0 error:NULL]; });
    return [pattern numberOfMatchesInString:key options:0 range:NSMakeRange(0, key.length)] == 1;
}

+ (NSDictionary<NSString *, NSNumber *> *)targetsForCurrent:(NSDictionary<NSString *, QTUserDBEntry *> *)current
                                                   baseline:(NSDictionary<NSString *, QTUserDBEntry *> *)baseline
                                                     weType:(NSDictionary<NSString *, NSNumber *> *)weType
                                                      stats:(QTImportCountRepairStats *)stats {
    NSMutableDictionary *targets = [NSMutableDictionary dictionary];
    stats.mode = baseline ? (weType ? @"baseline+wetype" : @"baseline") : @"no-baseline";
    [current enumerateKeysAndObjectsUsingBlock:^(NSString *key, QTUserDBEntry *entry, BOOL *stop) {
        stats.examined++;
        NSInteger c = entry.count;
        if (c <= 1 || !QTRepairableKey(key)) return;
        NSInteger target = c; BOOL untouched = NO;
        if (!baseline) {
            // 没有导入前备份：只有 t=0（在 Ztype 里从没选过）还有 ≥3 次的，一定是导入写进来的。
            if (entry.tick == 0 && c >= 3) { target = 1; untouched = YES; }
        } else {
            QTUserDBEntry *before = baseline[key];
            NSInteger b = MAX(before.count, (NSInteger)0);   // 备份里没有或是删掉的：0
            if (c <= b) return;
            NSInteger floor = MAX(b, (NSInteger)1);
            // t 没变：导入后没再选过（librime 导入不改 t，选一次 t 就变成当时的全局计数）。
            if (entry.tick == 0 || (before && entry.tick == before.tick)) { target = floor; untouched = YES; }
            else if (weType) {
                NSNumber *value = weType[key];
                if (!value) return;   // 微信词库里没有：不是导入来的，是真学的
                NSInteger imported = MIN(value.integerValue, (NSInteger)100);
                target = floor + MAX((NSInteger)0, c - MAX(b, imported));
            } else if (c >= 100 && b < 100) {
                target = floor + (c - 100);   // 导入最多写 100：超出的是导入后真选的
            }
        }
        if (target >= c) return;
        targets[key] = @(target);
        if (untouched) stats.untouched++; else stats.chosen++;
    }];
    return targets;
}

+ (NSString *)tsvForTargets:(NSDictionary<NSString *, NSNumber *> *)targets {
    NSMutableString *tsv = [NSMutableString string];
    for (NSString *key in [targets.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        NSRange tab = [key rangeOfString:@" \t"];
        [tsv appendFormat:@"%@\t%@\t%ld\n", [key substringFromIndex:NSMaxRange(tab)], [key substringToIndex:tab.location], (long)targets[key].integerValue];
    }
    return tsv;
}

#pragma mark - 启动时跑一次

static NSUInteger QTRepairBatch = 1000;
static NSTimeInterval QTRepairPause = 0.05, QTRepairDelay = 5;
static NSInteger (^QTRepairOperation)(NSString *, NSURL *, NSError **);
static BOOL QTRepairRunning;
+ (NSUInteger)batchSize { return QTRepairBatch; }
+ (void)setBatchSize:(NSUInteger)size { QTRepairBatch = MAX(size, (NSUInteger)1); }
+ (NSTimeInterval)pause { return QTRepairPause; }
+ (void)setPause:(NSTimeInterval)pause { QTRepairPause = pause; }
+ (NSTimeInterval)startDelay { return QTRepairDelay; }
+ (void)setStartDelay:(NSTimeInterval)delay { QTRepairDelay = delay; }
+ (NSInteger (^)(NSString *, NSURL *, NSError **))operation { return QTRepairOperation; }
+ (void)setOperation:(NSInteger (^)(NSString *, NSURL *, NSError **))operation { QTRepairOperation = [operation copy]; }

+ (NSInteger)perform:(NSString *)operation URL:(NSURL *)url error:(NSError **)error {
    if (QTRepairOperation) return QTRepairOperation(operation, url, error);
    return [QTRimeEngine.sharedEngine performDictionaryOperation:operation URL:url backupURL:nil error:error];
}
// 24：别的窗口还有没打完的拼音；5：引擎还没就绪。都等一会儿再试，不打断打字。
static BOOL QTShouldWait(NSError *error) { return [error.domain isEqualToString:@"QuietType.UserDictionary"] && (error.code == 24 || error.code == 5); }

+ (NSDictionary *)stateIn:(NSString *)directory {
    NSData *data = [NSData dataWithContentsOfFile:[directory stringByAppendingPathComponent:QTRepairStateName]];
    id state = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
    return [state isKindOfClass:NSDictionary.class] ? state : @{};
}
+ (void)writeState:(NSDictionary *)state to:(NSString *)directory {
    NSMutableDictionary *record = [state mutableCopy];
    record[@"version"] = @1;
    record[@"time"] = [NSISO8601DateFormatter stringFromDate:NSDate.date timeZone:NSTimeZone.localTimeZone formatOptions:NSISO8601DateFormatWithInternetDateTime];
    [NSFileManager.defaultManager createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:NULL];
    [[NSJSONSerialization dataWithJSONObject:record options:NSJSONWritingSortedKeys error:NULL]
        writeToFile:[directory stringByAppendingPathComponent:QTRepairStateName] atomically:YES];
}

+ (void)runIfNeededWithStateDirectory:(NSString *)stateDirectory backupDirectory:(NSString *)backupDirectory
                      weTypeDirectory:(NSString *)weTypeDirectory
                           completion:(void (^)(BOOL, NSUInteger, NSError *))completion {
    void (^finish)(BOOL, NSUInteger, NSError *) = ^(BOOL ran, NSUInteger changed, NSError *error) {
        QTRepairRunning = NO;
        if (completion) completion(ran, changed, error);
    };
    if (QTRepairRunning) { if (completion) completion(NO, 0, nil); return; }
    if ([[self stateIn:stateDirectory][@"status"] isEqual:@"done"]) { finish(NO, 0, nil); return; }
    QTRepairRunning = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(QTRepairDelay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self beginWithStateDirectory:stateDirectory backupDirectory:backupDirectory weTypeDirectory:weTypeDirectory waits:0 finish:finish];
    });
}

+ (void)beginWithStateDirectory:(NSString *)stateDirectory backupDirectory:(NSString *)backupDirectory
                weTypeDirectory:(NSString *)weTypeDirectory waits:(NSUInteger)waits
                         finish:(void (^)(BOOL, NSUInteger, NSError *))finish {
    NSDictionary *state = [self stateIn:stateDirectory];
    NSString *targetsPath = [stateDirectory stringByAppendingPathComponent:QTRepairTargetsName];
    // 上次改到一半（退出、出错）：照算好的目标接着改。目标是绝对值，重复改不会越改越小。
    if ([state[@"status"] isEqual:@"applying"]) {
        NSString *tsv = [NSString stringWithContentsOfFile:targetsPath encoding:NSUTF8StringEncoding error:NULL];
        if (tsv) { [self applyLines:[self linesOf:tsv] index:0 waits:0 state:state stateDirectory:stateDirectory finish:finish]; return; }
    }
    NSString *baseline = [self baselineSnapshotInDirectory:backupDirectory];
    BOOL imported = [NSFileManager.defaultManager fileExistsAtPath:[stateDirectory stringByAppendingPathComponent:QTForeignStateName]];
    if (!baseline && !imported) {
        // 从没导入过别的输入法的词库：不用修。以后导入的都按 1 次写。
        [self writeState:@{@"status": @"done", @"mode": @"none", @"changed": @0} to:stateDirectory];
        finish(NO, 0, nil);
        return;
    }
    // 动词库前先完整备份（同时就是这次计算用的快照）。
    NSError *error = nil;
    if (![NSFileManager.defaultManager createDirectoryAtPath:backupDirectory withIntermediateDirectories:YES
                                                  attributes:@{NSFilePosixPermissions: @0700} error:&error]) { finish(YES, 0, error); return; }
    NSDateFormatter *formatter = [NSDateFormatter new];
    formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"]; formatter.dateFormat = @"yyyyMMdd-HHmmss";
    NSString *name = [NSString stringWithFormat:@"%@%@.userdb.txt", QTRepairBackupPrefix, [formatter stringFromDate:NSDate.date]];
    NSURL *backupURL = [NSURL fileURLWithPath:[backupDirectory stringByAppendingPathComponent:name]];
    [NSFileManager.defaultManager removeItemAtURL:backupURL error:NULL];
    if ([self perform:@"backup" URL:backupURL error:&error] < 0) {
        if (QTShouldWait(error) && waits < 600) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                [self beginWithStateDirectory:stateDirectory backupDirectory:backupDirectory weTypeDirectory:weTypeDirectory waits:waits + 1 finish:finish];
            });
            return;
        }
        finish(YES, 0, error ?: [NSError errorWithDomain:@"QuietType.ImportCountRepair" code:1 userInfo:@{NSLocalizedDescriptionKey: @"备份失败，没有改词库。"}]);
        return;
    }
    // 读快照、读微信词库、算目标都在后台；主线程上只做分批改。
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSDictionary *current = [self entriesFromSnapshotAtPath:backupURL.path];
        NSDictionary *before = baseline ? [self entriesFromSnapshotAtPath:baseline] : nil;
        NSDictionary *weType = baseline && weTypeDirectory ? [self weTypeCountsFromDirectory:weTypeDirectory] : nil;
        QTImportCountRepairStats *stats = [QTImportCountRepairStats new];
        NSDictionary *targets = current ? [self targetsForCurrent:current baseline:before weType:weType stats:stats] : nil;
        NSString *tsv = targets ? [self tsvForTargets:targets] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!tsv) {
                finish(YES, 0, [NSError errorWithDomain:@"QuietType.ImportCountRepair" code:2 userInfo:@{NSLocalizedDescriptionKey: @"读不了词库快照。"}]);
                return;
            }
            NSMutableDictionary *record = [@{@"mode": stats.mode, @"backup": name, @"baseline": baseline.lastPathComponent ?: @"",
                @"examined": @(stats.examined), @"untouched": @(stats.untouched), @"chosen": @(stats.chosen), @"changed": @(targets.count)} mutableCopy];
            if (!targets.count) {
                record[@"status"] = @"done";
                [self writeState:record to:stateDirectory];
                finish(YES, 0, nil);
                return;
            }
            NSError *writeError = nil;
            if (![tsv writeToFile:targetsPath atomically:YES encoding:NSUTF8StringEncoding error:&writeError]) { finish(YES, 0, writeError); return; }
            [NSFileManager.defaultManager setAttributes:@{NSFilePosixPermissions: @0600} ofItemAtPath:targetsPath error:NULL];
            record[@"status"] = @"applying";
            [self writeState:record to:stateDirectory];
            [self applyLines:[self linesOf:tsv] index:0 waits:0 state:record stateDirectory:stateDirectory finish:finish];
        });
    });
}

+ (NSArray<NSString *> *)linesOf:(NSString *)tsv {
    NSMutableArray *lines = [NSMutableArray array];
    for (NSString *line in [tsv componentsSeparatedByString:@"\n"]) if (line.length) [lines addObject:line];
    return lines;
}

+ (void)applyLines:(NSArray<NSString *> *)lines index:(NSUInteger)index waits:(NSUInteger)waits state:(NSDictionary *)state
    stateDirectory:(NSString *)stateDirectory finish:(void (^)(BOOL, NSUInteger, NSError *))finish {
    if (index >= lines.count) {
        NSMutableDictionary *record = [state mutableCopy];
        record[@"status"] = @"done"; record[@"changed"] = @(lines.count);
        [self writeState:record to:stateDirectory];
        [NSFileManager.defaultManager removeItemAtPath:[stateDirectory stringByAppendingPathComponent:QTRepairTargetsName] error:NULL];
        finish(YES, lines.count, nil);
        return;
    }
    NSUInteger count = MIN(QTRepairBatch, lines.count - index);
    NSString *chunk = [[[lines subarrayWithRange:NSMakeRange(index, count)] componentsJoinedByString:@"\n"] stringByAppendingString:@"\n"];
    NSURL *temp = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:
        [NSString stringWithFormat:@"ztype-recount-%@.txt", NSUUID.UUID.UUIDString]]];
    NSError *error = nil;
    NSInteger result = -1;
    if ([chunk writeToURL:temp atomically:YES encoding:NSUTF8StringEncoding error:&error]) {
        [NSFileManager.defaultManager setAttributes:@{NSFilePosixPermissions: @0600} ofItemAtPath:temp.path error:NULL];
        result = [self perform:@"recount" URL:temp error:&error];
    }
    [NSFileManager.defaultManager removeItemAtURL:temp error:NULL];
    if (result < 0) {
        if (QTShouldWait(error) && waits < 600) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                [self applyLines:lines index:index waits:waits + 1 state:state stateDirectory:stateDirectory finish:finish];
            });
            return;
        }
        // 状态留在 applying，下次启动接着改。
        finish(YES, index, error ?: [NSError errorWithDomain:@"QuietType.ImportCountRepair" code:3 userInfo:@{NSLocalizedDescriptionKey: @"改次数没完成。"}]);
        return;
    }
    // 批和批之间把主线程让出来，按键照常处理。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(QTRepairPause * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self applyLines:lines index:index + count waits:0 state:state stateDirectory:stateDirectory finish:finish];
    });
}
@end
