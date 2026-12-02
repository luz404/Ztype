#import "QTForeignDictionary.h"
#import "QTPinyinReading.h"
#import "QTRimeEngine.h"

NSString *const QTForeignSourceWeType = @"wetype";
NSString *const QTForeignSourceSogou = @"sogou";

static NSError *QTForeignError(NSInteger code, NSString *message) {
    return [NSError errorWithDomain:@"QuietType.ForeignDictionary" code:code userInfo:@{NSLocalizedDescriptionKey: message}];
}

@implementation QTForeignWord
- (instancetype)initWithText:(NSString *)text code:(NSString *)code count:(NSUInteger)count {
    if ((self = [super init])) { _text = [text copy]; _code = [code copy]; _count = count; }
    return self;
}
- (NSString *)description { return [NSString stringWithFormat:@"%@\t%@\t%lu", _text, _code, (unsigned long)_count]; }
@end

#pragma mark - 拼音和汉字

static NSRegularExpression *QTHanWordPattern(void) {
    static NSRegularExpression *pattern;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ pattern = [NSRegularExpression regularExpressionWithPattern:@"\\p{Han}{2,8}" options:0 error:NULL]; });
    return pattern;
}
static NSUInteger QTHanCount(NSString *text) {
    static NSRegularExpression *pattern;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ pattern = [NSRegularExpression regularExpressionWithPattern:@"\\p{Han}" options:0 error:NULL]; });
    return [pattern numberOfMatchesInString:text options:0 range:NSMakeRange(0, text.length)];
}
// 整个字符串都是 2–8 个汉字。
static BOOL QTIsHanWord(NSString *text) {
    NSRange range = [QTHanWordPattern() rangeOfFirstMatchInString:text options:0 range:NSMakeRange(0, text.length)];
    return range.location == 0 && range.length == text.length;
}
// 一个音节规范成 Ztype 词典的写法：小写，ü 写 v，lüe/nüe 写 lue/nue，jü/qü/xü/yü 写 ju/qu/xu/yu。
static NSString *QTNormalizeSyllable(NSString *raw) {
    NSMutableString *s = [raw.lowercaseString mutableCopy];
    [s replaceOccurrencesOfString:@"u:" withString:@"v" options:NSLiteralSearch range:NSMakeRange(0, s.length)];
    [s replaceOccurrencesOfString:@"ü" withString:@"v" options:NSLiteralSearch range:NSMakeRange(0, s.length)];
    if (!s.length || s.length > 6) return nil;
    for (NSUInteger i = 0; i < s.length; i++) {
        unichar c = [s characterAtIndex:i];
        if (c < 'a' || c > 'z') return nil;
    }
    if ([s isEqualToString:@"lve"]) return @"lue";
    if ([s isEqualToString:@"nve"]) return @"nue";
    unichar first = [s characterAtIndex:0];
    if (s.length > 1 && [s characterAtIndex:1] == 'v' && (first == 'j' || first == 'q' || first == 'x' || first == 'y'))
        [s replaceCharactersInRange:NSMakeRange(1, 1) withString:@"u"];
    return s;
}
static NSString *QTNormalizeCode(NSArray<NSString *> *syllables, NSUInteger expected) {
    NSMutableArray *result = [NSMutableArray array];
    for (NSString *raw in syllables) {
        if (!raw.length) continue;
        NSString *syllable = QTNormalizeSyllable(raw);
        if (!syllable) return nil;
        [result addObject:syllable];
    }
    return result.count == expected && expected > 0 ? [result componentsJoinedByString:@" "] : nil;
}
// 没有拼音时按汉字注音：多音字按词查表（#56：银行 yin hang），查不到的字用系统转写。
static NSString *QTGuessCode(NSString *text) {
    NSArray<NSString *> *syllables = QTPinyinReadingSyllables(text);
    return syllables ? QTNormalizeCode(syllables, QTHanCount(text)) : nil;
}

#pragma mark - LevelDB（只读，够读微信输入法的词库就行）

typedef struct { const uint8_t *bytes; size_t length; } QTSlice;

static BOOL QTVarint(const uint8_t *p, size_t length, size_t *offset, uint64_t *value) {
    uint64_t result = 0;
    for (int shift = 0; shift <= 63 && *offset < length; shift += 7) {
        uint8_t byte = p[(*offset)++];
        result |= (uint64_t)(byte & 0x7f) << shift;
        if (!(byte & 0x80)) { *value = result; return YES; }
    }
    return NO;
}

static NSData *QTSnappyDecompress(const uint8_t *p, size_t length) {
    size_t offset = 0; uint64_t expected = 0;
    if (!QTVarint(p, length, &offset, &expected) || expected > 64 * 1024 * 1024) return nil;
    NSMutableData *output = [NSMutableData dataWithCapacity:(NSUInteger)expected];
    while (offset < length) {
        uint8_t tag = p[offset++];
        size_t copyLength, distance;
        switch (tag & 3) {
            case 0: {
                size_t literal = tag >> 2;
                if (literal >= 60) {
                    size_t bytes = literal - 59;
                    if (offset + bytes > length) return nil;
                    literal = 0;
                    for (size_t i = 0; i < bytes; i++) literal |= (size_t)p[offset + i] << (8 * i);
                    offset += bytes;
                }
                literal += 1;
                if (offset + literal > length || output.length + literal > expected) return nil;
                [output appendBytes:p + offset length:literal];
                offset += literal;
                continue;
            }
            case 1:
                if (offset + 1 > length) return nil;
                copyLength = ((tag >> 2) & 7) + 4;
                distance = ((size_t)(tag >> 5) << 8) | p[offset]; offset += 1;
                break;
            case 2:
                if (offset + 2 > length) return nil;
                copyLength = (tag >> 2) + 1;
                distance = p[offset] | ((size_t)p[offset + 1] << 8); offset += 2;
                break;
            default:
                if (offset + 4 > length) return nil;
                copyLength = (tag >> 2) + 1;
                distance = p[offset] | ((size_t)p[offset + 1] << 8) | ((size_t)p[offset + 2] << 16) | ((size_t)p[offset + 3] << 24);
                offset += 4;
                break;
        }
        if (!distance || distance > output.length || output.length + copyLength > expected) return nil;
        size_t start = output.length - distance;
        [output setLength:output.length + copyLength];
        uint8_t *out = output.mutableBytes;
        for (size_t i = 0; i < copyLength; i++) out[start + distance + i] = out[start + i];
    }
    return output.length == expected ? output : nil;
}

// 每个 key 只留序号最大的那一版；value 为 nil 表示被删了。
// 只收微信输入法个人词的 key（!v2u!），其他数据（联想、上报、缓存）连拷贝都不做，免得大词库吃内存。
@interface QTLevelDBEntry : NSObject
@property(nonatomic) uint64_t sequence;
@property(nonatomic, strong, nullable) NSData *value;
@end
@implementation QTLevelDBEntry
@end

static const char QTWeTypeWordPrefix[] = "!v2u!";
static BOOL QTWantedKey(const uint8_t *key, size_t length) { return length > 5 && !memcmp(key, QTWeTypeWordPrefix, 5); }

static void QTLevelDBPut(NSMutableDictionary<NSData *, QTLevelDBEntry *> *table, const uint8_t *keyBytes, size_t keyLength,
                         uint64_t sequence, const uint8_t *valueBytes, size_t valueLength, BOOL put) {
    if (!QTWantedKey(keyBytes, keyLength)) return;
    NSData *key = [NSData dataWithBytes:keyBytes length:keyLength];
    QTLevelDBEntry *entry = table[key];
    if (entry && entry.sequence >= sequence) return;
    if (!entry) { entry = [QTLevelDBEntry new]; table[key] = entry; }
    entry.sequence = sequence;
    entry.value = put ? [NSData dataWithBytes:valueBytes length:valueLength] : nil;
}

static void QTReadLevelDBLog(NSData *data, NSMutableDictionary *table, void (^progress)(double)) {
    const uint8_t *p = data.bytes; size_t length = data.length, offset = 0, reported = 0;
    NSMutableData *record = [NSMutableData data];
    const size_t block = 32768;
    while (offset + 7 <= length) {
        size_t left = block - offset % block;
        if (left < 7) { offset += left; continue; }
        uint16_t size = p[offset + 4] | (p[offset + 5] << 8);
        uint8_t type = p[offset + 6];
        offset += 7;
        if (type == 0 && size == 0) { offset += left - 7; continue; }
        if (offset + size > length || size > left - 7) break;   // 正在写的半截记录：到此为止
        if (type == 1 || type == 2) record.length = 0;
        [record appendBytes:p + offset length:size];
        offset += size;
        if (type != 1 && type != 4) continue;
        if (progress && offset - reported >= (1 << 20)) { reported = offset; progress(offset / (double)length); }
        const uint8_t *b = record.bytes; size_t n = record.length, i = 12;
        if (n < 12) continue;
        uint64_t sequence = 0; uint32_t count = 0;
        memcpy(&sequence, b, 8); memcpy(&count, b + 8, 4);
        @autoreleasepool {
            for (uint32_t k = 0; k < count && i < n; k++, sequence++) {
                uint8_t kind = b[i++]; uint64_t keyLength = 0, valueLength = 0;
                if (!QTVarint(b, n, &i, &keyLength) || i + keyLength > n) break;
                const uint8_t *key = b + i; i += keyLength;
                const uint8_t *value = NULL;
                if (kind == 1) {
                    if (!QTVarint(b, n, &i, &valueLength) || i + valueLength > n) break;
                    value = b + i; i += valueLength;
                } else if (kind != 0) break;
                QTLevelDBPut(table, key, (size_t)keyLength, sequence, value, (size_t)valueLength, kind == 1);
            }
        }
    }
}

static NSData *QTReadBlock(NSData *file, uint64_t offset, uint64_t size) {
    if (offset + size + 5 > file.length) return nil;
    const uint8_t *p = (const uint8_t *)file.bytes + offset;
    uint8_t compression = p[size];
    if (compression == 0) return [NSData dataWithBytesNoCopy:(void *)p length:(NSUInteger)size freeWhenDone:NO];
    if (compression == 1) return QTSnappyDecompress(p, (size_t)size);
    return nil;   // 不认识的压缩方式
}

typedef void (^QTBlockEntryHandler)(const uint8_t *key, size_t keyLength, const uint8_t *value, size_t valueLength);
static BOOL QTEachBlockEntry(NSData *block, QTBlockEntryHandler handler) {
    const uint8_t *p = block.bytes; size_t length = block.length;
    if (length < 4) return NO;
    uint32_t restarts; memcpy(&restarts, p + length - 4, 4);
    if ((uint64_t)restarts * 4 + 4 > length) return NO;
    size_t end = length - 4 - restarts * 4, offset = 0;
    uint8_t key[4096]; size_t keyLength = 0;
    while (offset < end) {
        uint64_t shared, unshared, valueLength;
        if (!QTVarint(p, end, &offset, &shared) || !QTVarint(p, end, &offset, &unshared) || !QTVarint(p, end, &offset, &valueLength)) return NO;
        if (shared > keyLength || shared + unshared > sizeof key || offset + unshared + valueLength > end) return NO;
        memcpy(key + shared, p + offset, (size_t)unshared); keyLength = (size_t)(shared + unshared); offset += unshared;
        handler(key, keyLength, p + offset, (size_t)valueLength); offset += valueLength;
    }
    return YES;
}

static BOOL QTReadLevelDBTable(NSData *file, NSMutableDictionary *table, void (^progress)(double)) {
    if (file.length < 48) return NO;
    const uint8_t *footer = (const uint8_t *)file.bytes + file.length - 48;
    uint64_t magic; memcpy(&magic, footer + 40, 8);
    if (magic != 0xdb4775248b80fb57ULL) return NO;
    size_t offset = 0; uint64_t metaOffset, metaSize, indexOffset, indexSize;
    if (!QTVarint(footer, 40, &offset, &metaOffset) || !QTVarint(footer, 40, &offset, &metaSize) ||
        !QTVarint(footer, 40, &offset, &indexOffset) || !QTVarint(footer, 40, &offset, &indexSize)) return NO;
    NSData *index = QTReadBlock(file, indexOffset, indexSize);
    if (!index) return NO;
    __block BOOL ok = YES;
    double total = MAX((double)indexOffset, 1);
    BOOL parsed = QTEachBlockEntry(index, ^(const uint8_t *unused, size_t unusedLength, const uint8_t *handle, size_t handleLength) {
        size_t i = 0; uint64_t blockOffset, blockSize;
        if (!QTVarint(handle, handleLength, &i, &blockOffset) || !QTVarint(handle, handleLength, &i, &blockSize)) { ok = NO; return; }
        @autoreleasepool {
            NSData *data = QTReadBlock(file, blockOffset, blockSize);
            if (!data) { ok = NO; return; }
            if (!QTEachBlockEntry(data, ^(const uint8_t *internalKey, size_t length, const uint8_t *value, size_t valueLength) {
                if (length < 8) return;
                uint64_t tag; memcpy(&tag, internalKey + length - 8, 8);
                uint8_t kind = tag & 0xff;
                if (kind > 1) return;
                QTLevelDBPut(table, internalKey, length - 8, tag >> 8, value, valueLength, kind == 1);
            })) ok = NO;
        }
        if (progress) progress(MIN(1.0, (blockOffset + blockSize) / total));
    });
    return parsed && ok;
}

// 读一个 LevelDB 目录里所有 .log / .ldb / .sst 里的个人词。返回 key → value（删掉的不在里面）。
// progress 报 0…1（按文件大小算）。
static NSDictionary<NSData *, NSData *> *QTReadLevelDB(NSString *directory, NSUInteger *unreadable, void (^progress)(double)) {
    NSMutableDictionary<NSData *, QTLevelDBEntry *> *table = [NSMutableDictionary dictionary];
    NSMutableArray *files = [NSMutableArray array]; unsigned long long total = 0;
    for (NSString *name in [[NSFileManager.defaultManager contentsOfDirectoryAtPath:directory error:NULL] sortedArrayUsingSelector:@selector(compare:)]) {
        NSString *extension = name.pathExtension;
        if (![@[@"log", @"ldb", @"sst"] containsObject:extension]) continue;
        NSString *path = [directory stringByAppendingPathComponent:name];
        unsigned long long size = [[NSFileManager.defaultManager attributesOfItemAtPath:path error:NULL] fileSize];
        [files addObject:@[path, @(size)]]; total += size;
    }
    __block unsigned long long done = 0;
    for (NSArray *file in files) {
        unsigned long long size = [file[1] unsignedLongLongValue];
        @autoreleasepool {
            NSData *data = [NSData dataWithContentsOfFile:file[0] options:NSDataReadingMappedAlways error:NULL];
            if (data) {   // 读不到的是刚被合并删掉的旧文件
                void (^part)(double) = ^(double fraction) { if (progress && total) progress((done + fraction * size) / (double)total); };
                if ([[file[0] pathExtension] isEqualToString:@"log"]) QTReadLevelDBLog(data, table, part);
                else if (!QTReadLevelDBTable(data, table, part) && unreadable) (*unreadable)++;
            }
        }
        done += size;
        if (progress && total) progress(done / (double)total);
    }
    NSMutableDictionary *result = [NSMutableDictionary dictionaryWithCapacity:table.count];
    [table enumerateKeysAndObjectsUsingBlock:^(NSData *key, QTLevelDBEntry *entry, BOOL *stop) {
        if (entry.value) result[key] = entry.value;
    }];
    return result;
}

#pragma mark - 微信输入法

// 自动拼起来的整句（刚才+我、抢夺+了）：头尾是这些虚字的不导入。
static BOOL QTIsFunctionChar(NSString *character) {
    static NSString *const characters = @"了的地得着过我你他她它是在有和就也都要吗呢吧啊呀哦么这那";
    return character.length == 1 && [characters rangeOfString:character].location != NSNotFound;
}

// #93 一个值 = 同一个拼音下的若干条记录首尾相接，再接 4 字节总长和 5a a5 5a a5；记录部分逐字节 +6 混淆。
// 每条记录（按真实词库文件逐字节核对过）：
//   [0] 0 | [1..2] 文字 UTF-8 字节数（u16 小端）| [3..6] 上屏次数（u32 小端）| [7..10] 最后上屏的 Unix 秒 |
//   [11..34] 6 个按输入方式分的次数 | [35..38] 热度 | [39] 上次输入方式 | [40] 标志 | [41..42] x26 |
//   [43..46] 突发热度 | [47..50] 未知 | [51..] 文字
// 标志 0x02 + x26 = ff ff：分段选出来拼成的词（人名常这样）或整句上屏顺带记的——只丢头尾是虚字的。
static NSArray<QTForeignWord *> *QTWeTypeWords(NSData *key, NSData *value) {
    static const char prefix[] = "!v2u!";
    if (key.length <= 5 || memcmp(key.bytes, prefix, 5)) return @[];
    const uint8_t *v = value.bytes; size_t length = value.length;
    static const uint8_t trailer[] = {0x5a, 0xa5, 0x5a, 0xa5};
    if (length < 8 + 51 || memcmp(v + length - 4, trailer, 4)) return @[];
    NSString *pinyin = [[NSString alloc] initWithBytes:(const uint8_t *)key.bytes + 5 length:key.length - 5 encoding:NSUTF8StringEncoding];
    NSArray<NSString *> *syllables = [pinyin componentsSeparatedByString:@","];
    if (!syllables) return @[];
    size_t n = length - 8;
    NSMutableData *plain = [NSMutableData dataWithLength:n];
    uint8_t *d = plain.mutableBytes;
    for (size_t i = 0; i < n; i++) d[i] = (uint8_t)(v[i] - 6);
    NSMutableArray<QTForeignWord *> *words = [NSMutableArray array];
    size_t i = 0;
    while (i + 51 <= n) {
        if (d[i] != 0) break;                                   // 不认识的结构：后面的不猜
        size_t textLength = (size_t)d[i + 1] | ((size_t)d[i + 2] << 8);
        if (!textLength || i + 51 + textLength > n) break;
        uint32_t count = (uint32_t)d[i + 3] | ((uint32_t)d[i + 4] << 8) | ((uint32_t)d[i + 5] << 16) | ((uint32_t)d[i + 6] << 24);
        BOOL joined = d[i + 41] == 0xff && d[i + 42] == 0xff;
        NSString *text = [[NSString alloc] initWithBytes:d + i + 51 length:textLength encoding:NSUTF8StringEncoding];
        i += 51 + textLength;
        if (!text || !QTIsHanWord(text)) continue;
        NSString *code = QTNormalizeCode(syllables, QTHanCount(text));
        if (!code) continue;
        if (joined && (QTIsFunctionChar([text substringToIndex:1]) || QTIsFunctionChar([text substringFromIndex:text.length - 1])))
            continue;
        [words addObject:[[QTForeignWord alloc] initWithText:text code:code count:MAX((NSUInteger)count, (NSUInteger)1)]];
    }
    return words;
}

#pragma mark -

@implementation QTForeignDictionary

+ (NSArray<NSString *> *)installedSourcesWithInputMethodDirectories:(NSArray<NSString *> *)directories {
    NSDictionary *bundles = @{QTForeignSourceWeType: @[@"WeType.app"], QTForeignSourceSogou: @[@"SogouInput.app", @"SogouPinyin.app", @"Sogou.app"]};
    NSMutableArray *result = [NSMutableArray array];
    for (NSString *source in @[QTForeignSourceWeType, QTForeignSourceSogou]) {
        for (NSString *directory in directories) {
            BOOL found = NO;
            for (NSString *name in bundles[source])
                if ([NSFileManager.defaultManager fileExistsAtPath:[directory stringByAppendingPathComponent:name]]) found = YES;
            if (found) { [result addObject:source]; break; }
        }
    }
    return result;
}
+ (NSArray<NSString *> *)installedSources {
    return [self installedSourcesWithInputMethodDirectories:@[@"/Library/Input Methods",
        [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Input Methods"]]];
}
+ (NSString *)displayNameForSource:(NSString *)source {
    if ([source isEqualToString:QTForeignSourceWeType]) return @"微信输入法";
    if ([source isEqualToString:QTForeignSourceSogou]) return @"搜狗输入法";
    return source;
}
+ (BOOL)canReadDirectly:(NSString *)source { return [source isEqualToString:QTForeignSourceWeType]; }
+ (NSString *)defaultWeTypeDirectory {
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/WeType"];
}

+ (NSArray<QTForeignWord *> *)wordsFromWeTypeDirectory:(NSString *)directory error:(NSError **)error {
    return [self wordsFromWeTypeDirectory:directory progress:nil error:error];
}
+ (NSArray<QTForeignWord *> *)wordsFromWeTypeDirectory:(NSString *)directory progress:(void (^)(double))progress error:(NSError **)error {
    NSString *root = [directory stringByAppendingPathComponent:@"userDict/v5"];
    NSMutableArray *databases = [NSMutableArray array];
    for (NSString *name in [NSFileManager.defaultManager contentsOfDirectoryAtPath:root error:NULL]) {
        NSString *path = [root stringByAppendingPathComponent:name];
        if ([NSFileManager.defaultManager fileExistsAtPath:[path stringByAppendingPathComponent:@"CURRENT"]]) [databases addObject:path];
    }
    if (!databases.count) {
        if (error) *error = QTForeignError(1, @"没找到微信输入法的个人词库。请先用微信输入法打几个字再导入。");
        return nil;
    }
    NSUInteger unreadable = 0;
    NSMutableDictionary<NSString *, QTForeignWord *> *words = [NSMutableDictionary dictionary];
    for (NSUInteger d = 0; d < databases.count; d++) {
        NSDictionary *table = QTReadLevelDB(databases[d], &unreadable, ^(double part) {
            if (progress) progress((d + part) / databases.count);
        });
        [table enumerateKeysAndObjectsUsingBlock:^(NSData *key, NSData *value, BOOL *stop) {
            @autoreleasepool {
                for (QTForeignWord *word in QTWeTypeWords(key, value)) {
                    NSString *identity = [NSString stringWithFormat:@"%@\t%@", word.text, word.code];
                    if (!words[identity] || words[identity].count < word.count) words[identity] = word;
                }
            }
        }];
    }
    if (!words.count && unreadable) {
        if (error) *error = QTForeignError(2, @"这个版本的微信输入法词库格式读不了。");
        return nil;
    }
    return words.allValues;
}

+ (NSString *)decodeText:(NSData *)data {
    const uint8_t *p = data.bytes;
    if (data.length >= 2 && ((p[0] == 0xff && p[1] == 0xfe) || (p[0] == 0xfe && p[1] == 0xff)))
        return [[NSString alloc] initWithData:data encoding:NSUTF16StringEncoding];
    // 没有 BOM 的 UTF-16LE：ASCII 后面跟 0。
    if (data.length >= 4 && p[1] == 0 && p[3] == 0 && p[0] && p[2])
        return [[NSString alloc] initWithData:data encoding:NSUTF16LittleEndianStringEncoding];
    if (memchr(p, 0, data.length)) return nil;
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!text) text = [[NSString alloc] initWithData:data encoding:CFStringConvertEncodingToNSStringEncoding(kCFStringEncodingGB_18030_2000)];
    return text;
}

+ (NSArray<QTForeignWord *> *)wordsFromTextData:(NSData *)data error:(NSError **)error {
    if (data.length > 20 * 1024 * 1024) {
        if (error) *error = QTForeignError(3, @"词库文件超过 20 MB。");
        return nil;
    }
    NSString *text = [self decodeText:data];
    if (!text) {
        if (error) *error = QTForeignError(4, @"这不是文本词库。请在原输入法里把个人词库导出成 .txt 再导入。");
        return nil;
    }
    static NSRegularExpression *letters, *numbers;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        letters = [NSRegularExpression regularExpressionWithPattern:@"[A-Za-zÜü:]+" options:0 error:NULL];
        numbers = [NSRegularExpression regularExpressionWithPattern:@"(?<![0-9])[0-9]{1,9}(?![0-9])" options:0 error:NULL];
    });
    NSMutableDictionary<NSString *, QTForeignWord *> *words = [NSMutableDictionary dictionary];
    for (NSString *raw in [text componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
        NSString *line = [raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        if (!line.length || [line hasPrefix:@"#"] || [line hasPrefix:@";"]) continue;
        NSRange han = [QTHanWordPattern() rangeOfFirstMatchInString:line options:0 range:NSMakeRange(0, line.length)];
        if (han.location == NSNotFound) continue;
        NSString *word = [line substringWithRange:han];
        NSString *rest = [line stringByReplacingCharactersInRange:han withString:@" "];
        NSMutableArray *syllables = [NSMutableArray array];
        for (NSTextCheckingResult *match in [letters matchesInString:rest options:0 range:NSMakeRange(0, rest.length)])
            [syllables addObject:[rest substringWithRange:match.range]];
        NSString *code = QTNormalizeCode(syllables, QTHanCount(word)) ?: QTGuessCode(word);
        if (!code) continue;
        NSTextCheckingResult *number = [numbers matchesInString:rest options:0 range:NSMakeRange(0, rest.length)].lastObject;
        NSUInteger count = number ? (NSUInteger)[rest substringWithRange:number.range].longLongValue : 1;
        QTForeignWord *entry = [[QTForeignWord alloc] initWithText:word code:code count:MAX(count, 1)];
        NSString *identity = [NSString stringWithFormat:@"%@\t%@", word, code];
        if (!words[identity] || words[identity].count < entry.count) words[identity] = entry;
    }
    return words.allValues;
}

+ (NSString *)rimeTSVForWords:(NSArray<QTForeignWord *> *)words {
    NSArray *sorted = [words sortedArrayUsingComparator:^NSComparisonResult(QTForeignWord *a, QTForeignWord *b) {
        if (a.count != b.count) return a.count > b.count ? NSOrderedAscending : NSOrderedDescending;
        return [a.text compare:b.text];
    }];
    NSMutableString *tsv = [NSMutableString string];
    // #91 导入的词一律按「选过 1 次」写：能打出来，但不算用户在 Ztype 里选过的常用词。
    // 微信记录里的这个字段不是可信的使用次数：0.13～0.18 按它（最多 100）写进去后，「你门」「直道」都到了 100，
    // 压过用户真选过的「你们 94」「知道 49」，又因为 ≥3 次算强学习词（#48 金刚区）排到第 1，按空格上屏再 +1 越滚越高。
    // 次数只用来挑词（超过 20 万个时先留次数多的），不写进词库。合并取大（librime import），原来就有的词次数不变。
    for (QTForeignWord *word in sorted)
        [tsv appendFormat:@"%@\t%@\t1\n", word.text, word.code];
    return tsv;
}
@end

#pragma mark - 分批合并

@implementation QTForeignImportJob {
    NSArray<NSArray *> *_chunks;
    NSUInteger _next, _merged;
    NSString *_backupDirectory;
    BOOL _backedUp, _cancelled;
    NSUInteger _waits, _piecesPerBatch;
}
- (instancetype)initWithWords:(NSArray<QTForeignWord *> *)words backupDirectory:(NSString *)backupDirectory {
    if ((self = [super init])) {
        _backupDirectory = [backupDirectory copy];
        _batchSize = 1000; _pause = 0.05;
        _wordCount = words.count;
        _words = words;
    }
    return self;
}
- (void)cancel { _cancelled = YES; }

// 在后台把词排好序、切成批、转成文本；主线程上只做合并。
- (void)startWithProgress:(void (^)(NSUInteger merged, NSUInteger total))progress
               completion:(void (^)(NSUInteger merged, NSError *error, BOOL cancelled))completion {
    NSArray *words = _words; NSUInteger batch = MAX(_batchSize, (NSUInteger)1);
    _words = nil;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSArray *sorted = [words sortedArrayUsingComparator:^NSComparisonResult(QTForeignWord *a, QTForeignWord *b) {
            return a.count == b.count ? NSOrderedSame : (a.count > b.count ? NSOrderedAscending : NSOrderedDescending);
        }];
        // 一次最多导入用得最多的 20 万个词，免得把 Ztype 自己的词库撑得太大。
        if (sorted.count > 200000) sorted = [sorted subarrayWithRange:NSMakeRange(0, 200000)];
        // 切成小块（每块最多 250 个词）；主线程上每批合并几块，按上一批花的时间调整，让每批约 40 毫秒。
        NSUInteger piece = MIN(batch, (NSUInteger)250);
        NSMutableArray *chunks = [NSMutableArray array];
        for (NSUInteger i = 0; i < sorted.count; i += piece) @autoreleasepool {
            NSArray *slice = [sorted subarrayWithRange:NSMakeRange(i, MIN(piece, sorted.count - i))];
            [chunks addObject:@[[QTForeignDictionary rimeTSVForWords:slice], @(slice.count)]];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_chunks = chunks; self->_wordCount = sorted.count;
            [self runNext:progress completion:completion];
        });
    });
}

- (void)runNext:(void (^)(NSUInteger, NSUInteger))progress completion:(void (^)(NSUInteger, NSError *, BOOL))completion {
    if (_cancelled || _next >= _chunks.count) { completion(_merged, nil, _cancelled); return; }
    NSUInteger piece = MAX([_chunks.firstObject[1] unsignedIntegerValue], (NSUInteger)1);
    NSUInteger pieces = MAX((NSUInteger)1, MIN(_batchSize / piece, _chunks.count - _next));
    if (_piecesPerBatch) pieces = MIN(_piecesPerBatch, _chunks.count - _next);
    NSMutableString *tsv = [NSMutableString string]; NSUInteger words = 0;
    for (NSUInteger k = 0; k < pieces; k++) { [tsv appendString:_chunks[_next + k][0]]; words += [_chunks[_next + k][1] unsignedIntegerValue]; }
    NSError *error = nil;
    CFAbsoluteTime begin = CFAbsoluteTimeGetCurrent();
    NSInteger result = self.merge ? self.merge(tsv, !_backedUp, &error) : [self mergeChunk:tsv backup:!_backedUp error:&error];
    double spent = CFAbsoluteTimeGetCurrent() - begin;
    __weak QTForeignImportJob *weakSelf = self;
    if (result < 0) {
        // 用户正在别的窗口打拼音（或引擎还没就绪）：等一会儿再合并这一批，不打断打字。
        if ((error.code == 24 || error.code == 5) && ++_waits < 600) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                [weakSelf runNext:progress completion:completion];
            });
            return;
        }
        completion(_merged, error ?: QTForeignError(6, @"导入没完成。"), NO);
        return;
    }
    // 第一批含备份，不拿来估算；之后按 40 毫秒一批调整块数。
    if (_backedUp && !self.merge) {
        double perPiece = spent / pieces;
        _piecesPerBatch = (NSUInteger)MAX(1.0, MIN(20.0, 0.04 / MAX(perPiece, 1e-4)));
    }
    _backedUp = YES; _waits = 0;
    _merged = MIN(_wordCount, _merged + words);
    _next += pieces;
    progress(_merged, _wordCount);
    // 批和批之间把主线程让出来，按键照常处理。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(_pause * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [weakSelf runNext:progress completion:completion];
    });
}

- (NSInteger)mergeChunk:(NSString *)tsv backup:(BOOL)backup error:(NSError **)error {
    QTRimeEngine *engine = QTRimeEngine.sharedEngine;
    if (!engine.isReady) { if (error) *error = QTForeignError(5, @"输入引擎还没准备好，请稍后再试。"); return -1; }
    NSURL *backupURL = nil;
    if (backup) {
        if (![NSFileManager.defaultManager createDirectoryAtPath:_backupDirectory withIntermediateDirectories:YES
                                                      attributes:@{NSFilePosixPermissions: @0700} error:error]) return -1;
        backupURL = [NSURL fileURLWithPath:[_backupDirectory stringByAppendingPathComponent:
            [NSString stringWithFormat:@"quiet_pinyin-%@.userdb.txt", NSUUID.UUID.UUIDString]]];
    }
    NSURL *temp = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:
        [NSString stringWithFormat:@"ztype-import-%@.txt", NSUUID.UUID.UUIDString]]];
    if (![[tsv dataUsingEncoding:NSUTF8StringEncoding] writeToURL:temp options:NSDataWritingAtomic error:error]) return -1;
    [NSFileManager.defaultManager setAttributes:@{NSFilePosixPermissions: @0600} ofItemAtPath:temp.path error:NULL];
    NSInteger result = [engine performDictionaryOperation:@"merge" URL:temp backupURL:backupURL error:error];
    [NSFileManager.defaultManager removeItemAtURL:temp error:NULL];
    return result;
}
@end

#pragma mark - 提示和进度窗口（不抢焦点：点按钮不会把正在打字的窗口切走）

@interface QTForeignImportPanel : NSPanel
@property(nonatomic, strong) NSTextField *titleLabel, *detailLabel;
@property(nonatomic, strong) NSProgressIndicator *bar;
@property(nonatomic, strong) NSButton *primary, *secondary;
@property(nonatomic, copy) void (^onPrimary)(void), (^onSecondary)(void);
@end

@implementation QTForeignImportPanel
- (instancetype)init {
    self = [super initWithContentRect:NSMakeRect(0, 0, 420, 168)
                            styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskNonactivatingPanel | NSWindowStyleMaskUtilityWindow
                              backing:NSBackingStoreBuffered defer:NO];
    if (!self) return nil;
    self.title = @"Ztype 词库导入";
    self.floatingPanel = YES; self.level = NSFloatingWindowLevel;
    self.hidesOnDeactivate = NO; self.becomesKeyOnlyIfNeeded = YES; self.releasedWhenClosed = NO;
    NSView *content = self.contentView;
    _titleLabel = [NSTextField labelWithString:@""]; _titleLabel.font = [NSFont boldSystemFontOfSize:14];
    _titleLabel.frame = NSMakeRect(20, 128, 380, 20); [content addSubview:_titleLabel];
    _detailLabel = [NSTextField wrappingLabelWithString:@""]; _detailLabel.frame = NSMakeRect(20, 64, 380, 60);
    _detailLabel.font = [NSFont systemFontOfSize:12]; [content addSubview:_detailLabel];
    _bar = [[NSProgressIndicator alloc] initWithFrame:NSMakeRect(20, 52, 380, 12)];
    _bar.style = NSProgressIndicatorStyleBar; _bar.minValue = 0; _bar.maxValue = 1; _bar.hidden = YES; [content addSubview:_bar];
    _primary = [NSButton buttonWithTitle:@"" target:self action:@selector(primaryClicked:)];
    _primary.frame = NSMakeRect(300, 12, 100, 30); _primary.keyEquivalent = @""; [content addSubview:_primary];
    _secondary = [NSButton buttonWithTitle:@"" target:self action:@selector(secondaryClicked:)];
    _secondary.frame = NSMakeRect(192, 12, 100, 30); _secondary.keyEquivalent = @""; [content addSubview:_secondary];
    return self;
}
- (BOOL)canBecomeKeyWindow { return NO; }   // 键盘输入留在用户原来的窗口
- (void)primaryClicked:(id)sender { void (^block)(void) = self.onPrimary; if (block) block(); }
- (void)secondaryClicked:(id)sender { void (^block)(void) = self.onSecondary; if (block) block(); }
- (void)showTitle:(NSString *)title detail:(NSString *)detail progress:(double)progress
          primary:(NSString *)primary secondary:(NSString *)secondary {
    _titleLabel.stringValue = title; _detailLabel.stringValue = detail;
    _bar.hidden = progress < 0; if (progress >= 0) { _bar.indeterminate = NO; _bar.doubleValue = progress; }
    _primary.title = primary ?: @""; _primary.hidden = !primary;
    _secondary.title = secondary ?: @""; _secondary.hidden = !secondary;
    _secondary.frame = NSMakeRect(primary ? 192 : 300, 12, 100, 30);
    if (!self.visible) {
        NSRect screen = NSScreen.mainScreen.visibleFrame;
        [self setFrameOrigin:NSMakePoint(NSMaxX(screen) - self.frame.size.width - 20, NSMaxY(screen) - self.frame.size.height - 20)];
        [self orderFrontRegardless];
    }
}
@end

#pragma mark - 导入流程

@implementation QTForeignImport

static NSString *QTCount(NSUInteger n) {
    static NSNumberFormatter *formatter;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ formatter = [NSNumberFormatter new]; formatter.numberStyle = NSNumberFormatterDecimalStyle; });
    return [formatter stringFromNumber:@(n)];
}
static QTForeignImportPanel *QTActivePanel;
static QTForeignImportJob *QTActiveJob;
static BOOL QTImportRunning;

+ (NSString *)statePath:(NSString *)directory { return [directory stringByAppendingPathComponent:@"foreign-dictionary-import.json"]; }
+ (NSArray<NSString *> *)askedSources:(NSString *)directory {
    NSData *data = [NSData dataWithContentsOfFile:[self statePath:directory]];
    NSDictionary *state = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
    NSArray *asked = [state isKindOfClass:NSDictionary.class] ? state[@"asked"] : nil;
    return [asked isKindOfClass:NSArray.class] ? asked : @[];
}
+ (void)recordAsked:(NSArray<NSString *> *)sources directory:(NSString *)directory {
    NSMutableOrderedSet *asked = [NSMutableOrderedSet orderedSetWithArray:[self askedSources:directory]];
    [asked addObjectsFromArray:sources];
    NSData *data = [NSJSONSerialization dataWithJSONObject:@{@"asked": asked.array} options:0 error:NULL];
    [NSFileManager.defaultManager createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:NULL];
    [data writeToFile:[self statePath:directory] atomically:YES];
}
+ (NSString *)namesOf:(NSArray<NSString *> *)sources {
    NSMutableArray *names = [NSMutableArray array];
    for (NSString *source in sources) [names addObject:[QTForeignDictionary displayNameForSource:source]];
    return [names componentsJoinedByString:@"、"];
}
+ (QTForeignImportPanel *)panel {
    if (!QTActivePanel) QTActivePanel = [QTForeignImportPanel new];
    return QTActivePanel;
}
+ (void)closePanel { [QTActivePanel orderOut:nil]; QTActivePanel.onPrimary = nil; QTActivePanel.onSecondary = nil; }

+ (void)offerImportIfNeededWithStateDirectory:(NSString *)stateDirectory backupDirectory:(NSString *)backupDirectory {
    NSArray *asked = [self askedSources:stateDirectory];
    NSMutableArray *pending = [NSMutableArray array];
    for (NSString *source in QTForeignDictionary.installedSources) if (![asked containsObject:source]) [pending addObject:source];
    if (!pending.count) return;
    // 启动后先让输入法把整句模型等后台准备做完（约十几秒），再问；问的时候不抢焦点、不挡打字。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(self.offerDelay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (QTImportRunning) return;
        QTForeignImportPanel *panel = [self panel];
        NSString *names = [self namesOf:pending];
        [panel showTitle:[NSString stringWithFormat:@"要把%@的词库导入 Ztype 吗？", names]
                  detail:[NSString stringWithFormat:@"导入后，你在%@里常用的词，在 Ztype 里也能直接打出来。只读取，不改动它的词库；导入前先备份 Ztype 的词库。以后也可以在 Ztype 设置 › 本地学习词库里导入。", names]
                progress:-1 primary:@"导入" secondary:@"不用了"];
        panel.onPrimary = ^{ [self recordAsked:pending directory:stateDirectory]; [self importSources:pending backupDirectory:backupDirectory]; };
        panel.onSecondary = ^{ [self recordAsked:pending directory:stateDirectory]; [self closePanel]; };
    });
}
static NSTimeInterval QTOfferDelay = 15;
+ (NSTimeInterval)offerDelay { return QTOfferDelay; }
+ (void)setOfferDelay:(NSTimeInterval)delay { QTOfferDelay = delay; }

+ (void)runImportFlowWithBackupDirectory:(NSString *)backupDirectory window:(NSWindow *)window {
    if (QTImportRunning) { [[self panel] orderFrontRegardless]; return; }
    NSArray *installed = QTForeignDictionary.installedSources;
    NSAlert *alert = [NSAlert new];
    alert.messageText = @"从其他输入法导入词库";
    NSMutableString *info = [NSMutableString stringWithString:@"只读取，不改动对方的词库；导入前会先备份 Ztype 现有的词库。导入在后台进行，右上角会显示进度。"];
    if ([installed containsObject:QTForeignSourceSogou])
        [info appendString:@"\n\n搜狗输入法：请先在搜狗的设置 › 词库里把个人词库导出成文件，再点「选择导出的文件…」。"];
    alert.informativeText = info;
    BOOL wetype = [installed containsObject:QTForeignSourceWeType];
    if (wetype) [alert addButtonWithTitle:@"导入微信输入法的词库"];
    [alert addButtonWithTitle:@"选择导出的文件…"];
    [alert addButtonWithTitle:@"取消"];
    NSInteger index = [alert runModal] - NSAlertFirstButtonReturn;
    if (wetype && index == 0) [self importSources:@[QTForeignSourceWeType] backupDirectory:backupDirectory];
    else if (index == (wetype ? 1 : 0)) [self importSources:@[@"file"] backupDirectory:backupDirectory];
}

// 一个一个来源导：读（后台）→ 分批合并（主线程，批间让出）→ 下一个。最后显示结果。
+ (void)importSources:(NSArray<NSString *> *)sources backupDirectory:(NSString *)backupDirectory {
    QTImportRunning = YES;
    [self importSources:sources index:0 lines:[NSMutableArray array] failed:NO backupDirectory:backupDirectory];
}
+ (void)importSources:(NSArray *)sources index:(NSUInteger)index lines:(NSMutableArray *)lines failed:(BOOL)failed backupDirectory:(NSString *)backupDirectory {
    QTForeignImportPanel *panel = [self panel];
    if (index >= sources.count) {
        QTImportRunning = NO; QTActiveJob = nil;
        if (!lines.count) { [self closePanel]; return; }
        [panel showTitle:failed ? @"词库导入没有全部完成" : @"词库导入好了"
                  detail:[[lines componentsJoinedByString:@"\n"] stringByAppendingString:failed ? @"\n可以稍后在 Ztype 设置 › 本地学习词库里再导入。" : @"\n导入前的 Ztype 词库已经备份。"]
                progress:-1 primary:@"好" secondary:nil];
        panel.onPrimary = ^{ [self closePanel]; };
        return;
    }
    NSString *source = sources[index];
    void (^next)(NSString *, BOOL) = ^(NSString *line, BOOL bad) {
        if (line) [lines addObject:line];
        [self importSources:sources index:index + 1 lines:lines failed:failed || bad backupDirectory:backupDirectory];
    };
    NSString *label = [QTForeignDictionary displayNameForSource:source];
    __block BOOL cancelled = NO;
    panel.onSecondary = ^{ cancelled = YES; [QTActiveJob cancel]; };
    void (^merge)(NSArray *) = ^(NSArray *words) {
        if (cancelled) { next([NSString stringWithFormat:@"%@：已取消。", label], NO); return; }
        if (!words.count) { next([NSString stringWithFormat:@"%@：没找到可以导入的词。", label], NO); return; }
        QTForeignImportJob *job = [[QTForeignImportJob alloc] initWithWords:words backupDirectory:backupDirectory];
        QTActiveJob = job;
        [panel showTitle:[NSString stringWithFormat:@"正在导入%@的词库", label]
                  detail:[NSString stringWithFormat:@"合并 0 / %@ 个词…", QTCount(words.count)] progress:0 primary:nil secondary:@"取消"];
        [job startWithProgress:^(NSUInteger merged, NSUInteger total) {
            [panel showTitle:[NSString stringWithFormat:@"正在导入%@的词库", label]
                      detail:[NSString stringWithFormat:@"合并 %@ / %@ 个词…", QTCount(merged), QTCount(total)]
                    progress:total ? 0.3 + 0.7 * merged / (double)total : 1 primary:nil secondary:@"取消"];
        } completion:^(NSUInteger merged, NSError *error, BOOL wasCancelled) {
            if (error) next([NSString stringWithFormat:@"%@：%@（已导入 %@ 个词）", label, error.localizedDescription, QTCount(merged)], YES);
            else if (wasCancelled) next([NSString stringWithFormat:@"%@：已取消，已导入 %@ 个词。", label, QTCount(merged)], NO);
            else next([NSString stringWithFormat:@"%@：导入了 %@ 个词。", label, QTCount(merged)], NO);
        }];
    };
    if ([source isEqualToString:QTForeignSourceWeType]) {
        [panel showTitle:[NSString stringWithFormat:@"正在读取%@的词库", label] detail:@"读取中…" progress:0 primary:nil secondary:@"取消"];
        NSString *directory = QTForeignDictionary.defaultWeTypeDirectory;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            __block CFAbsoluteTime last = 0;
            NSError *error = nil;
            NSArray *words = [QTForeignDictionary wordsFromWeTypeDirectory:directory progress:^(double fraction) {
                CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
                if (now - last < 0.1) return;
                last = now;
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (!cancelled) [panel showTitle:[NSString stringWithFormat:@"正在读取%@的词库", label]
                                              detail:[NSString stringWithFormat:@"读取中… %.0f%%", fraction * 100] progress:0.3 * fraction primary:nil secondary:@"取消"];
                });
            } error:&error];
            dispatch_async(dispatch_get_main_queue(), ^{
                if (!words) { next([NSString stringWithFormat:@"%@：%@", label, error.localizedDescription ?: @"读取失败。"], YES); return; }
                merge(words);
            });
        });
        return;
    }
    // 搜狗 / 其他：用户选导出的文件（这一步要把 Ztype 放到前台）。
    NSOpenPanel *open = [NSOpenPanel openPanel];
    open.canChooseDirectories = NO; open.allowsMultipleSelection = NO;
    open.message = [source isEqualToString:QTForeignSourceSogou]
        ? @"选择从搜狗输入法导出的个人词库文件（搜狗设置 › 词库 › 导出）。"
        : @"选择其他输入法导出的文本词库（每行一个词，可以带拼音和次数）。";
    [NSApp activateIgnoringOtherApps:YES];
    if ([open runModal] != NSModalResponseOK) { next(nil, NO); return; }
    NSURL *url = open.URL;
    if (![source isEqualToString:QTForeignSourceSogou]) label = url.lastPathComponent;
    [panel showTitle:[NSString stringWithFormat:@"正在读取%@", label] detail:@"读取中…" progress:0 primary:nil secondary:@"取消"];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSError *error = nil;
        NSData *data = [NSData dataWithContentsOfURL:url options:NSDataReadingMappedIfSafe error:&error];
        NSArray *words = data ? [QTForeignDictionary wordsFromTextData:data error:&error] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!words) { next([NSString stringWithFormat:@"%@：%@", label, error.localizedDescription ?: @"读取失败。"], YES); return; }
            merge(words);
        });
    });
}
@end
