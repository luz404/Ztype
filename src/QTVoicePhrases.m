#import "QTVoicePhrases.h"
#import "QTPinyinReading.h"

// 一个小句：在字池里的位置，属于哪一段（同一段的相邻小句可以连起来匹配），是不是成语。
typedef struct { uint32_t start; uint16_t length; uint32_t paragraph; uint8_t idiom; } QTPhraseClause;
typedef struct { uint32_t first; uint32_t last; } QTPhraseParagraph;

static BOOL QTIsHanUnit(unichar c) { return (c >= 0x4E00 && c <= 0x9FFF) || (c >= 0x3400 && c <= 0x4DBF); }

// 和生成工具 tools/voice-phrases/build.swift 同一套注音（#56：共用 QTPinyinReading，多音字按词注）。
static NSArray<NSString *> *QTPhrasePinyin(NSString *text) {
    return QTPinyinReadingSyllables(text);
}

static NSArray<NSString *> *QTInitials(void) {
    static NSArray *initials;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ initials = @[@"zh", @"ch", @"sh", @"b", @"p", @"m", @"f", @"d", @"t", @"n", @"l", @"g", @"k", @"h", @"j", @"q", @"x", @"r", @"z", @"c", @"s", @"y", @"w"]; });
    return initials;
}
static void QTSplitSyllable(NSString *s, NSString **initial, NSString **final) {
    for (NSString *i in QTInitials()) if ([s hasPrefix:i]) { *initial = i; *final = [s substringFromIndex:i.length]; return; }
    *initial = @""; *final = s;
}
static NSString *QTNasalBase(NSString *f) { return [f hasSuffix:@"ng"] ? [f substringToIndex:f.length - 1] : f; }
// 两个音节有多不像：0 一样，0.35 近音（平翘舌、前后鼻音、n/l、f/h…），0.65 只有声母或韵母一样，1 完全不同。
static float QTSyllableCost(NSString *a, NSString *b) {
    if ([a isEqualToString:b]) return 0;
    static NSSet *near;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ near = [NSSet setWithArray:@[@"zh|z", @"z|zh", @"ch|c", @"c|ch", @"sh|s", @"s|sh", @"n|l", @"l|n", @"f|h", @"h|f",
        @"b|p", @"p|b", @"d|t", @"t|d", @"g|k", @"k|g", @"b|w", @"w|b", @"y|", @"|y", @"w|", @"|w"]]; });
    NSString *ia, *fa, *ib, *fb;
    QTSplitSyllable(a, &ia, &fa); QTSplitSyllable(b, &ib, &fb);
    BOOL sameInitial = [ia isEqualToString:ib], nearInitial = [near containsObject:[NSString stringWithFormat:@"%@|%@", ia, ib]];
    BOOL sameFinal = [fa isEqualToString:fb], nearFinal = [QTNasalBase(fa) isEqualToString:QTNasalBase(fb)];
    if ((sameInitial && nearFinal) || (nearInitial && sameFinal)) return 0.35f;
    if (sameFinal || (sameInitial && ia.length)) return 0.65f;
    if (nearInitial && nearFinal) return 0.6f;
    return 1;
}

@implementation QTVoicePhraseMatcher {
    NSMutableDictionary<NSString *, NSNumber *> *_syllableIDs;
    NSMutableArray<NSString *> *_syllables;
    NSMutableData *_chars, *_sounds, *_clauses, *_paragraphs;
    NSMutableSet<NSString *> *_known;
    // 音节二元组 → 小句（CSR：_bigramStart[key]…_bigramStart[key+1]）
    NSMutableData *_bigramStart, *_bigramClauses;
    float *_cost;
    NSUInteger _syllableCapacity;
}

- (instancetype)initEmpty {
    if ((self = [super init])) {
        _syllableIDs = [NSMutableDictionary dictionary]; _syllables = [NSMutableArray array];
        _chars = [NSMutableData data]; _sounds = [NSMutableData data];
        _clauses = [NSMutableData data]; _paragraphs = [NSMutableData data];
        _known = [NSMutableSet set];
    }
    return self;
}
- (void)dealloc { free(_cost); }

- (int)syllableID:(NSString *)syllable create:(BOOL)create {
    NSNumber *existing = _syllableIDs[syllable];
    if (existing) return existing.intValue;
    if (!create) return -1;
    int value = (int)_syllables.count;
    _syllableIDs[syllable] = @(value); [_syllables addObject:syllable];
    return value;
}

// 加一段：几个小句和它们的拼音（数量、长度都要对上）。
- (void)addParagraph:(NSArray<NSString *> *)clauses sounds:(NSArray<NSArray<NSString *> *> *)sounds idiom:(BOOL)idiom {
    QTPhraseParagraph paragraph = { (uint32_t)(_clauses.length / sizeof(QTPhraseClause)), 0 };
    for (NSUInteger i = 0; i < clauses.count; i++) {
        NSString *text = clauses[i]; NSArray *py = sounds[i];
        if (!text.length || text.length > 60 || py.count != text.length) continue;
        BOOL valid = YES;
        for (NSUInteger k = 0; k < text.length; k++) if (!QTIsHanUnit([text characterAtIndex:k])) valid = NO;
        if (!valid) continue;
        QTPhraseClause clause = { (uint32_t)(_chars.length / sizeof(unichar)), (uint16_t)text.length,
            (uint32_t)(_paragraphs.length / sizeof(QTPhraseParagraph)), idiom };
        unichar buffer[64]; [text getCharacters:buffer range:NSMakeRange(0, text.length)];
        [_chars appendBytes:buffer length:text.length * sizeof(unichar)];
        for (NSString *s in py) { uint16_t sid = (uint16_t)[self syllableID:s create:YES]; [_sounds appendBytes:&sid length:2]; }
        [_clauses appendBytes:&clause length:sizeof clause];
    }
    paragraph.last = (uint32_t)(_clauses.length / sizeof(QTPhraseClause));
    if (paragraph.last > paragraph.first) [_paragraphs appendBytes:&paragraph length:sizeof paragraph];
    else return;
    if (idiom) for (NSString *text in clauses) [_known addObject:text];
}

- (void)finish {
    NSUInteger n = _syllables.count + 1;   // 最后一个留给认不出的音节
    _syllableCapacity = n;
    _cost = malloc(n * n * sizeof(float));
    for (NSUInteger a = 0; a < n; a++) for (NSUInteger b = 0; b < n; b++)
        _cost[a * n + b] = (a == n - 1 || b == n - 1) ? (a == b ? 1 : 1) : QTSyllableCost(_syllables[a], _syllables[b]);
    NSUInteger clauseCount = _clauses.length / sizeof(QTPhraseClause), keys = n * n;
    const QTPhraseClause *clauses = _clauses.bytes; const uint16_t *sounds = _sounds.bytes;
    uint32_t *counts = calloc(keys + 1, sizeof(uint32_t));
    for (NSUInteger c = 0; c < clauseCount; c++)
        for (NSUInteger i = 0; i + 1 < clauses[c].length; i++) counts[sounds[clauses[c].start + i] * n + sounds[clauses[c].start + i + 1] + 1]++;
    for (NSUInteger k = 1; k <= keys; k++) counts[k] += counts[k - 1];
    _bigramStart = [NSMutableData dataWithBytes:counts length:(keys + 1) * sizeof(uint32_t)];
    _bigramClauses = [NSMutableData dataWithLength:counts[keys] * sizeof(uint32_t)];
    uint32_t *fill = counts, *out = _bigramClauses.mutableBytes;
    for (NSUInteger c = 0; c < clauseCount; c++)
        for (NSUInteger i = 0; i + 1 < clauses[c].length; i++) out[fill[sounds[clauses[c].start + i] * n + sounds[clauses[c].start + i + 1]]++] = (uint32_t)c;
    free(counts);
}

- (instancetype)initWithContentsOfFile:(NSString *)path {
    NSString *content = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL];
    if (!content || !(self = [self initEmpty])) return nil;
    for (NSString *line in [content componentsSeparatedByString:@"\n"]) {
        NSArray *cols = [line componentsSeparatedByString:@"\t"];
        if (cols.count == 3 && [cols[0] isEqualToString:@"P"]) {
            NSArray *texts = [cols[1] componentsSeparatedByString:@"|"], *pys = [cols[2] componentsSeparatedByString:@"|"];
            if (texts.count != pys.count) continue;
            NSMutableArray *sounds = [NSMutableArray array];
            for (NSString *p in pys) [sounds addObject:[p componentsSeparatedByString:@" "]];
            [self addParagraph:texts sounds:sounds idiom:NO];
        } else if (cols.count == 3 && [cols[0] isEqualToString:@"I"]) {
            [self addParagraph:@[cols[1]] sounds:@[[cols[2] componentsSeparatedByString:@" "]] idiom:YES];
        } else if (cols.count == 2 && [cols[0] isEqualToString:@"K"]) {
            [_known addObject:cols[1]];
        }
    }
    if (!_clauses.length) return nil;
    [self finish];
    return self;
}

- (instancetype)initWithPhrases:(NSArray<NSString *> *)phrases {
    if ((self = [self initEmpty])) {
        for (NSString *phrase in phrases) {
            if (phrase.length < 6 || phrase.length > 28) continue;
            NSArray *py = QTPhrasePinyin(phrase);
            if (py) [self addParagraph:@[phrase] sounds:@[py] idiom:NO];
        }
        [self finish];
    }
    return self;
}

- (NSUInteger)unitCount { return _clauses.length / sizeof(QTPhraseClause); }

// 加权编辑距离：返回距离，same 带回对齐后一样的字数。
static float QTAlign(const unichar *a, const int *ap, NSUInteger n, const unichar *b, const uint16_t *bp, NSUInteger m,
                     const float *cost, NSUInteger stride, NSUInteger *same) {
    float d[32][32]; uint8_t s[32][32];
    for (NSUInteger i = 0; i <= n; i++) { d[i][0] = i; s[i][0] = 0; }
    for (NSUInteger j = 0; j <= m; j++) { d[0][j] = j; s[0][j] = 0; }
    for (NSUInteger i = 1; i <= n; i++) for (NSUInteger j = 1; j <= m; j++) {
        float sub = d[i - 1][j - 1] + cost[ap[i - 1] * stride + bp[j - 1]];
        float del = d[i - 1][j] + 1, ins = d[i][j - 1] + 1;
        if (sub <= del && sub <= ins) { d[i][j] = sub; s[i][j] = s[i - 1][j - 1] + (a[i - 1] == b[j - 1]); }
        else if (del <= ins) { d[i][j] = del; s[i][j] = s[i - 1][j]; }
        else { d[i][j] = ins; s[i][j] = s[i][j - 1]; }
    }
    *same = s[n][m];
    return d[n][m];
}

typedef struct { NSUInteger start, end; uint32_t first, last; float score; NSUInteger length; } QTPhraseHit;

- (NSString *)correctRun:(NSString *)run log:(NSMutableArray *)log {
    NSUInteger n = run.length;
    if (n < 4 || n > 400) return run;
    NSArray *py = QTPhrasePinyin(run);
    if (!py) return run;
    unichar *chars = malloc(n * sizeof(unichar)); int *ids = malloc(n * sizeof(int));
    [run getCharacters:chars range:NSMakeRange(0, n)];
    NSUInteger stride = _syllableCapacity;
    for (NSUInteger i = 0; i < n; i++) { int sid = [self syllableID:py[i] create:NO]; ids[i] = sid < 0 ? (int)stride - 1 : sid; }

    const QTPhraseClause *clauses = _clauses.bytes; const QTPhraseParagraph *paragraphs = _paragraphs.bytes;
    const unichar *pool = _chars.bytes; const uint16_t *sounds = _sounds.bytes;
    const uint32_t *starts = _bigramStart.bytes, *index = _bigramClauses.bytes;
    NSMutableDictionary<NSNumber *, NSNumber *> *counts = [NSMutableDictionary dictionary];
    for (NSUInteger i = 0; i + 1 < n; i++) {
        if (ids[i] == (int)stride - 1 || ids[i + 1] == (int)stride - 1) continue;
        NSUInteger key = ids[i] * stride + ids[i + 1];
        NSMutableSet *once = [NSMutableSet set];
        for (uint32_t k = starts[key]; k < starts[key + 1]; k++) {
            NSNumber *c = @(index[k]);
            if ([once containsObject:c]) continue;
            [once addObject:c]; counts[c] = @(counts[c].unsignedIntegerValue + 1);
        }
    }
    NSMutableArray<NSValue *> *hits = [NSMutableArray array];
    unichar unitChars[32]; uint16_t unitSounds[32];
    for (NSNumber *touched in counts) {
        uint32_t c = touched.unsignedIntValue;
        QTPhraseParagraph paragraph = paragraphs[clauses[c].paragraph];
        BOOL idiom = clauses[c].idiom;
        // 包含这个小句的单元：往前、往后各最多连两句。每个单元只从它最前面那个被命中的小句算一次。
        uint32_t lowest = idiom ? c : (c >= paragraph.first + 2 ? c - 2 : paragraph.first);
        for (uint32_t first = lowest; first <= c; first++) {
            BOOL earlier = NO;
            for (uint32_t k = first; k < c; k++) if (counts[@(k)]) earlier = YES;
            if (earlier) continue;
            for (uint32_t last = c; last < paragraph.last && last <= first + 2 && (!idiom || last == c); last++) {
                NSUInteger L = 0, shared = 0;
                for (uint32_t k = first; k <= last; k++) { L += clauses[k].length; shared += counts[@(k)].unsignedIntegerValue; }
                if (L > 28 || (idiom ? L != 4 : L < 6)) continue;
                if ((double)shared < MAX(1.0, (L - 1) * 0.3)) continue;
                NSUInteger p = 0;
                for (uint32_t k = first; k <= last; k++) {
                    memcpy(unitChars + p, pool + clauses[k].start, clauses[k].length * sizeof(unichar));
                    memcpy(unitSounds + p, sounds + clauses[k].start, clauses[k].length * sizeof(uint16_t));
                    p += clauses[k].length;
                }
                QTPhraseHit best = {0, 0, 0, 0, INFINITY, 0};
                NSUInteger lo = MAX((NSUInteger)4, L > 2 ? L - 2 : 0), hi = MIN(n, L + 2);
                for (NSUInteger len = lo; len <= hi; len++) {
                    if (idiom && len != L) continue;
                    for (NSUInteger s = 0; s + len <= n; s++) {
                        if (len == L && !memcmp(chars + s, unitChars, L * sizeof(unichar))) continue;
                        NSUInteger same = 0;
                        float dist = QTAlign(chars + s, ids + s, len, unitChars, unitSounds, L, _cost, stride, &same);
                        if (same == len) continue;   // 识别出的字全对，只是少半句：不补
                        if (len == 4 && [_known containsObject:[run substringWithRange:NSMakeRange(s, 4)]]) continue;
                        // 窗口两头没到句子边界时，两头读音要对得上，别把旁边对的字吃进来。
                        if (s > 0 && _cost[ids[s] * stride + unitSounds[0]] > 0.35f) continue;
                        if (s + len < n && _cost[ids[s + len - 1] * stride + unitSounds[L - 1]] > 0.35f) continue;
                        BOOL ok = idiom ? (dist <= 0.351f && same >= L / 2)
                                        : (dist <= 0.25f * L + 1e-4f && same * 2 >= L);
                        if (ok && dist < best.score) best = (QTPhraseHit){ s, s + len, first, last, dist, L };
                    }
                }
                if (best.length) [hits addObject:[NSValue valueWithBytes:&best objCType:@encode(QTPhraseHit)]];
            }
        }
    }
    // 长的优先、距离小的优先，不重叠
    [hits sortUsingComparator:^NSComparisonResult(NSValue *x, NSValue *y) {
        QTPhraseHit a, b; [x getValue:&a]; [y getValue:&b];
        if (a.length != b.length) return a.length > b.length ? NSOrderedAscending : NSOrderedDescending;
        return a.score < b.score ? NSOrderedAscending : (a.score > b.score ? NSOrderedDescending : NSOrderedSame);
    }];
    BOOL *taken = calloc(n, sizeof(BOOL));
    NSMutableArray<NSValue *> *chosen = [NSMutableArray array];
    for (NSValue *value in hits) {
        QTPhraseHit h; [value getValue:&h];
        BOOL overlap = NO;
        for (NSUInteger i = h.start; i < h.end; i++) if (taken[i]) overlap = YES;
        if (overlap) continue;
        for (NSUInteger i = h.start; i < h.end; i++) taken[i] = YES;
        [chosen addObject:value];
    }
    [chosen sortUsingComparator:^NSComparisonResult(NSValue *x, NSValue *y) {
        QTPhraseHit a, b; [x getValue:&a]; [y getValue:&b];
        return a.start > b.start ? NSOrderedAscending : NSOrderedDescending;
    }];
    NSMutableString *result = [run mutableCopy];
    for (NSValue *value in chosen) {
        QTPhraseHit h; [value getValue:&h];
        NSMutableString *replacement = [NSMutableString string];
        for (uint32_t k = h.first; k <= h.last; k++)
            [replacement appendString:[NSString stringWithCharacters:pool + clauses[k].start length:clauses[k].length]];
        NSRange range = NSMakeRange(h.start, h.end - h.start);
        [log addObject:[NSString stringWithFormat:@"%@ → %@", [run substringWithRange:range], replacement]];
        [result replaceCharactersInRange:range withString:replacement];
    }
    free(taken); free(chars); free(ids);
    return result;
}

- (NSString *)correctText:(NSString *)text log:(NSMutableArray<NSString *> *)log {
    if (!self.unitCount || text.length < 4) return text;
    NSMutableString *output = [NSMutableString string];
    NSUInteger i = 0, n = text.length;
    while (i < n) {
        NSUInteger j = i;
        while (j < n && QTIsHanUnit([text characterAtIndex:j])) j++;
        if (j > i) { [output appendString:[self correctRun:[text substringWithRange:NSMakeRange(i, j - i)] log:log]]; i = j; continue; }
        [output appendString:[text substringWithRange:NSMakeRange(i, 1)]]; i++;
    }
    return output;
}

static QTVoicePhraseMatcher *QTSharedPhraseMatcher;
+ (QTVoicePhraseMatcher *)sharedMatcher { @synchronized (self) { return QTSharedPhraseMatcher; } }
+ (void)setSharedMatcher:(QTVoicePhraseMatcher *)matcher { @synchronized (self) { QTSharedPhraseMatcher = matcher; } }
+ (void)loadSharedInBackground {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            NSString *path = [NSBundle.mainBundle pathForResource:@"voice_phrases" ofType:@"txt" inDirectory:@"Voice"];
            QTVoicePhraseMatcher *matcher = path ? [[QTVoicePhraseMatcher alloc] initWithContentsOfFile:path] : nil;
            if (matcher) [self setSharedMatcher:matcher];
        });
    });
}
@end

NSString *QTVoiceFixPhrases(NSString *text, NSArray<NSString *> *lexicon) {
    NSString *result = [QTVoicePhraseMatcher.sharedMatcher correctText:text log:nil] ?: text;
    // 词库里的长词每次现建一个小匹配器（最多几千个词，很快）；同一份词库复用。
    static NSArray *cachedLexicon; static QTVoicePhraseMatcher *cachedMatcher;
    NSMutableArray *longWords = [NSMutableArray array];
    for (NSString *word in lexicon) if (word.length >= 6) [longWords addObject:word];
    if (!longWords.count) return result;
    @synchronized ([QTVoicePhraseMatcher class]) {
        if (![cachedLexicon isEqualToArray:longWords]) { cachedLexicon = [longWords copy]; cachedMatcher = [[QTVoicePhraseMatcher alloc] initWithPhrases:longWords]; }
        return [cachedMatcher correctText:result log:nil];
    }
}
