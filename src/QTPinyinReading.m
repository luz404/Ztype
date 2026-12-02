#import "QTPinyinReading.h"

static BOOL QTReadingIsHan(unichar c) { return (c >= 0x4E00 && c <= 0x9FFF) || (c >= 0x3400 && c <= 0x4DBF); }

// 带声调的拉丁拼音 → 数字声调（lüè → lve4，轻声不带数字）；不是一个合法音节返回 nil。
// 必须和 tools/pinyin-readings/build.swift 的 numbered() 一样。
static NSString *QTReadingNumbered(NSString *raw) {
    NSString *text = [[raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet].lowercaseString decomposedStringWithCanonicalMapping];
    NSMutableString *out = [NSMutableString stringWithCapacity:7];
    int tone = 0;
    for (NSUInteger i = 0; i < text.length; ++i) {
        unichar c = [text characterAtIndex:i];
        if (c >= 'a' && c <= 'z') [out appendFormat:@"%C", c];
        else if (c == 0x308) {
            if (![out hasSuffix:@"u"]) return nil;
            [out replaceCharactersInRange:NSMakeRange(out.length - 1, 1) withString:@"v"];
        }
        else if (c == 0x304) tone = 1;
        else if (c == 0x301) tone = 2;
        else if (c == 0x30C) tone = 3;
        else if (c == 0x300) tone = 4;
        else return nil;
    }
    if (!out.length || out.length > 6) return nil;
    if (tone) [out appendFormat:@"%d", tone];
    return out;
}

static NSString *QTReadingPlain(NSString *numbered) {
    NSUInteger last = numbered.length;
    while (last && [numbered characterAtIndex:last - 1] >= '0' && [numbered characterAtIndex:last - 1] <= '9') --last;
    return last == numbered.length ? numbered : [numbered substringToIndex:last];
}

// 系统逐字转写（数字声调），结果缓存；注不出音返回 nil。
static NSString *QTReadingFallback(unichar c) {
    static NSCache<NSNumber *, id> *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSCache new]; cache.countLimit = 30000; });
    id hit = [cache objectForKey:@(c)];
    if (hit) return hit == NSNull.null ? nil : hit;
    NSMutableString *latin = [NSMutableString stringWithCharacters:&c length:1];
    NSString *result = CFStringTransform((__bridge CFMutableStringRef)latin, NULL, kCFStringTransformMandarinLatin, false) ? QTReadingNumbered(latin) : nil;
    [cache setObject:result ?: NSNull.null forKey:@(c)];
    return result;
}

#pragma mark - 词表（第一次用到时加载）

static NSLock *QTReadingLock(void) {
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSLock new]; });
    return lock;
}
static NSDictionary<NSString *, NSArray<NSString *> *> *gReadingTable;
static NSUInteger gReadingLongest;
static NSString *gReadingPath;
static BOOL gReadingPathSet;

static NSDictionary *QTReadingLoad(NSString *path, NSUInteger *longest) {
    NSString *content = path.length ? [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL] : nil;
    NSMutableDictionary *table = [NSMutableDictionary dictionaryWithCapacity:content ? 50000 : 0];
    __block NSUInteger maxLength = 0;
    [content enumerateLinesUsingBlock:^(NSString *line, BOOL *stop) {
        (void)stop;
        if (!line.length || [line hasPrefix:@"#"]) return;
        NSRange tab = [line rangeOfString:@"\t"];
        if (tab.location == NSNotFound) return;
        NSString *word = [line substringToIndex:tab.location];
        NSArray *syllables = [[line substringFromIndex:NSMaxRange(tab)] componentsSeparatedByString:@" "];
        if (word.length < 2 || syllables.count != word.length) return;
        table[word] = syllables;
        maxLength = MAX(maxLength, word.length);
    }];
    *longest = maxLength;
    return table;
}

static NSDictionary<NSString *, NSArray<NSString *> *> *QTReadingTable(NSUInteger *longest) {
    NSLock *lock = QTReadingLock();
    [lock lock];
    if (!gReadingTable) {
        NSString *path = gReadingPathSet ? gReadingPath
            : [NSBundle.mainBundle pathForResource:@"phrase_readings" ofType:@"txt" inDirectory:@"Pinyin"];
        gReadingTable = QTReadingLoad(path, &gReadingLongest);
    }
    NSDictionary *table = gReadingTable;
    *longest = gReadingLongest;
    [lock unlock];
    return table;
}

void QTPinyinReadingSetTablePath(NSString *path) {
    NSLock *lock = QTReadingLock();
    [lock lock];
    gReadingPath = [path copy];
    gReadingPathSet = YES;
    gReadingTable = nil;
    gReadingLongest = 0;
    [lock unlock];
}

void QTPinyinReadingPreload(void) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSUInteger longest;
        (void)QTReadingTable(&longest);
    });
}

#pragma mark - 注音

static NSArray<NSString *> *QTReadingNumberedSyllables(NSString *text) {
    NSUInteger n = text.length;
    if (!n) return nil;
    for (NSUInteger i = 0; i < n; ++i) if (!QTReadingIsHan([text characterAtIndex:i])) return nil;
    NSUInteger longest = 0;
    NSDictionary<NSString *, NSArray<NSString *> *> *table = QTReadingTable(&longest);
    NSMutableArray<NSString *> *out = [NSMutableArray arrayWithCapacity:n];
    NSUInteger i = 0;
    while (i < n) {
        NSArray<NSString *> *hit = nil;
        NSUInteger length = MIN(longest, n - i);
        for (; length >= 2 && !hit; --length) hit = table[[text substringWithRange:NSMakeRange(i, length)]];
        if (hit) { [out addObjectsFromArray:hit]; i += hit.count; continue; }
        NSString *syllable = QTReadingFallback([text characterAtIndex:i]);
        if (!syllable) return nil;
        [out addObject:syllable];
        ++i;
    }
    return out;
}

NSArray<NSString *> *QTPinyinReadingTonedSyllables(NSString *text) {
    return QTReadingNumberedSyllables(text);
}

NSArray<NSString *> *QTPinyinReadingSyllables(NSString *text) {
    NSArray<NSString *> *toned = QTReadingNumberedSyllables(text);
    if (!toned) return nil;
    NSMutableArray<NSString *> *out = [NSMutableArray arrayWithCapacity:toned.count];
    for (NSString *s in toned) [out addObject:QTReadingPlain(s)];
    return out;
}
