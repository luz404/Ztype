// #59 本地神经重排：给 lua/quiet_neural.lua 用的 Lua 模块（libquiet_neural.dylib）。Original code, MIT.
// 模型懒加载、上文缓存都在后台串行队列上做；打分在调用线程（Rime 的线程）同步做。
// 没加载好、上文缓存没算好、加载失败、缺文件、低电量 / 过热、最近打分偏慢时，score 返回 nil
// 和原因，过滤器照原顺序输出。不联网，不写文件。
#import <Foundation/Foundation.h>
#include <dispatch/dispatch.h>
#include <os/lock.h>
#include <time.h>
#include "QTNeuralModel.h"
#include "QTDecoder.h"
#include <math.h>
#include <sys/stat.h>

// ---- Lua 5.4 C API（librime-lua 内嵌 5.4.8，符号从 librime-lua.dylib 导出）。只声明用到的几个。
typedef struct lua_State lua_State;
typedef int (*lua_CFunction)(lua_State *L);
typedef double lua_Number;
typedef long long lua_Integer;
typedef unsigned long long lua_Unsigned;
extern int lua_gettop(lua_State *L);
extern void lua_settop(lua_State *L, int index);
extern void lua_createtable(lua_State *L, int narr, int nrec);
extern void lua_pushcclosure(lua_State *L, lua_CFunction fn, int n);
extern void lua_setfield(lua_State *L, int index, const char *k);
extern const char *lua_pushstring(lua_State *L, const char *s);
extern void lua_pushnumber(lua_State *L, lua_Number n);
extern void lua_pushinteger(lua_State *L, lua_Integer n);
extern void lua_pushboolean(lua_State *L, int b);
extern void lua_pushnil(lua_State *L);
extern const char *lua_tolstring(lua_State *L, int index, size_t *len);
extern int lua_type(lua_State *L, int index);
extern lua_Unsigned lua_rawlen(lua_State *L, int index);
extern int lua_rawgeti(lua_State *L, int index, lua_Integer n);
extern void lua_rawseti(lua_State *L, int index, lua_Integer n);
extern lua_Number lua_tonumberx(lua_State *L, int index, int *isnum);
extern int lua_getfield(lua_State *L, int index, const char *k);
extern int lua_toboolean(lua_State *L, int index);
enum { QT_LUA_TNIL = 0, QT_LUA_TNUMBER = 3, QT_LUA_TSTRING = 4, QT_LUA_TTABLE = 5 };

// ---- 状态
typedef NS_ENUM(int, QTNState) { QTNStateIdle = 0, QTNStateLoading, QTNStateReady, QTNStateFailed, QTNStateMissing };
enum {
    kMaxCandidates = 9,       // 每键最多给 9 条整句打分
    kMaxNodes = 160,          // 超过就从末尾去候选（长句 9 条时）
    kSlowProbeEvery = 32,     // 暂停期间每 32 次试一次，恢复了就继续
};
static const double kSlowMs = 8.0;          // 打分耗时的滑动平均超过这个就算「低性能」，暂停打分

static os_unfair_lock gLock = OS_UNFAIR_LOCK_INIT;
static dispatch_queue_t gQueue;
static QTNState gState = QTNStateIdle;
static NSString *gModelDirectory;           // 已经加载 / 正在加载的目录
static NSString *gFailure = @"";
static QTNeuralModel *gModel;
static NSDictionary<NSNumber *, NSNumber *> *gVocab;   // Unicode 码位 -> id
static int32_t *gVocabBMP;                  // #81：基本平面码位 -> id（-1 = 不在字表），整句解码每键要查几百个字
static int gBos = 2, gUnk = 1, gContextChars = 64;
static NSString *gContextWanted;            // 最近一次要的上文
static NSString *gContextReady;             // gCache 对应的上文
// 上文缓存带引用计数：打分时在锁外用，换新缓存时旧的等没人用了再释放。
typedef struct { QTNeuralCache *cache; int refs; int retired; long generation; } QTNCacheBox;
static long gCacheGeneration = 0;
static QTNCacheBox *gCache;
static void ReleaseBoxLocked(QTNCacheBox *box, QTNeuralCache **toFree) {
    if (box && box->retired && box->refs == 0) { *toFree = box->cache; free(box); }
}
static double gScoreEwma = 0, gLastScoreMs = 0, gLastContextMs = 0, gLoadMs = 0;
static long gScoreCalls = 0, gSlowSkips = 0;
static int gPendingJobs = 0;
static double gKeyMark = 0;                 // quiet_neural_clock 在这一键最开始记下的时刻

static double NowMs(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec * 1e3 + t.tv_nsec / 1e6; }
static dispatch_queue_t Queue(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ gQueue = dispatch_queue_create("ztype.neural-rerank", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0)); });
    return gQueue;
}

// 单个字（含扩展区的代理对）的码位；不是单个字返回 0。
static UTF32Char SingleCodePoint(NSString *s) {
    if (s.length == 1) return [s characterAtIndex:0];
    if (s.length == 2) {
        unichar high = [s characterAtIndex:0], low = [s characterAtIndex:1];
        if (CFStringIsSurrogateHighCharacter(high) && CFStringIsSurrogateLowCharacter(low))
            return CFStringGetLongCharacterForSurrogatePair(high, low);
    }
    return 0;
}

static NSArray<NSNumber *> *IdsForText(NSString *text, BOOL withBos, NSUInteger limit) {
    NSMutableArray<NSNumber *> *ids = [NSMutableArray array];
    [text enumerateSubstringsInRange:NSMakeRange(0, text.length) options:NSStringEnumerationByComposedCharacterSequences
                          usingBlock:^(NSString *s, NSRange r, NSRange e, BOOL *stop) {
        UTF32Char c = SingleCodePoint(s);
        NSNumber *value = c ? gVocab[@(c)] : nil;
        [ids addObject:value ?: @(gUnk)];
    }];
    if (ids.count > limit) [ids removeObjectsInRange:NSMakeRange(0, ids.count - limit)];
    if (withBos) [ids insertObject:@(gBos) atIndex:0];
    return ids;
}

static void LoadModel(NSString *directory) {
    double t0 = NowMs();
    NSString *ort = [directory stringByAppendingPathComponent:@"lm_step.ort"];
    NSData *configData = [NSData dataWithContentsOfFile:[directory stringByAppendingPathComponent:@"model.json"]];
    NSData *vocabData = [NSData dataWithContentsOfFile:[directory stringByAppendingPathComponent:@"vocab.json"]];
    QTNState state = QTNStateFailed; NSString *failure = @"";
    QTNeuralModel *model = NULL; NSMutableDictionary *vocab = nil; int bos = 2, unk = 1, contextChars = 64;
    if (!configData || !vocabData || ![NSFileManager.defaultManager fileExistsAtPath:ort]) {
        state = QTNStateMissing; failure = @"model files missing";
    } else {
        NSDictionary *config = [NSJSONSerialization JSONObjectWithData:configData options:0 error:NULL];
        NSDictionary *vocabJSON = [NSJSONSerialization JSONObjectWithData:vocabData options:0 error:NULL];
        NSArray *tokens = [vocabJSON isKindOfClass:NSDictionary.class] ? vocabJSON[@"tokens"] : nil;
        NSDictionary *inner = [config isKindOfClass:NSDictionary.class] ? config[@"config"] : nil;
        if (![config isKindOfClass:NSDictionary.class] || ![tokens isKindOfClass:NSArray.class] || ![inner isKindOfClass:NSDictionary.class] ||
            ![config[@"self_normalized"] boolValue] || ![inner[@"gelu_tanh"] boolValue] || [inner[@"lm_term"] boolValue] ||
            [inner[@"ngram_buckets"] intValue] != 0) {
            failure = @"unsupported model.json";
        } else {
            char error[256] = {0};
            model = QTNeuralModelLoad(ort.fileSystemRepresentation, [config[@"layers"] intValue], [config[@"heads"] intValue],
                                      [config[@"head_dim"] intValue], [config[@"width"] intValue], [config[@"max_positions"] intValue],
                                      error, sizeof error);
            if (!model) failure = @(error);
            else if ((NSInteger)tokens.count != QTNeuralModelVocabSize(model)) { failure = @"vocab size mismatch"; QTNeuralModelFree(model); model = NULL; }
            else {
                vocab = [NSMutableDictionary dictionaryWithCapacity:tokens.count];
                [tokens enumerateObjectsUsingBlock:^(NSString *token, NSUInteger index, BOOL *stop) {
                    UTF32Char c = [token isKindOfClass:NSString.class] ? SingleCodePoint(token) : 0;
                    if (c && !vocab[@(c)]) vocab[@(c)] = @(index);
                }];
                bos = [config[@"bos"] intValue]; unk = [config[@"unk"] intValue]; contextChars = [config[@"context_chars"] intValue];
                if (contextChars <= 0 || contextChars > 128) contextChars = 64;
                state = QTNStateReady;
            }
        }
    }
    os_unfair_lock_lock(&gLock);
    if ([gModelDirectory isEqualToString:directory]) {
        gState = state; gFailure = failure; gModel = model; gVocab = vocab;
        if (vocab) {
            int32_t *bmp = malloc(sizeof(int32_t) * 65536);
            if (bmp) {
                for (int i = 0; i < 65536; i++) bmp[i] = -1;
                [vocab enumerateKeysAndObjectsUsingBlock:^(NSNumber *key, NSNumber *value, BOOL *stop) {
                    if (key.unsignedIntValue < 65536) bmp[key.unsignedIntValue] = value.intValue;
                }];
            }
            gVocabBMP = bmp;   // 旧表不释放（可能正被读；只在测试里换模型目录时出现）
        }
        gBos = bos; gUnk = unk; gContextChars = contextChars; gLoadMs = NowMs() - t0;
        model = NULL;
    }
    os_unfair_lock_unlock(&gLock);
    if (model) QTNeuralModelFree(model);
    if (state != QTNStateReady) NSLog(@"Ztype neural rerank disabled: %@", failure);
}

// 在队列上算上文缓存；只算最新要的那个。
static void ComputeContext(void) {
    os_unfair_lock_lock(&gLock);
    NSString *wanted = gContextWanted; QTNeuralModel *model = gState == QTNStateReady ? gModel : NULL;
    BOOL needed = model && wanted && ![wanted isEqualToString:gContextReady];
    NSArray<NSNumber *> *ids = needed ? IdsForText(wanted, YES, (NSUInteger)gContextChars) : nil;
    os_unfair_lock_unlock(&gLock);
    if (!needed) return;
    double t0 = NowMs();
    int32_t buffer[160]; int count = 0;
    for (NSNumber *value in ids) if (count < 160) buffer[count++] = value.intValue;
    QTNeuralCache *cache = QTNeuralContextCreate(model, buffer, count);
    double ms = NowMs() - t0;
    QTNeuralCache *stale = NULL;
    os_unfair_lock_lock(&gLock);
    if (cache && [wanted isEqualToString:gContextWanted]) {
        QTNCacheBox *box = calloc(1, sizeof *box);
        if (box) {
            box->cache = cache; cache = NULL; box->generation = ++gCacheGeneration;
            if (gCache) { gCache->retired = 1; ReleaseBoxLocked(gCache, &stale); }
            gCache = box; gContextReady = wanted; gLastContextMs = ms;
        }
    }
    os_unfair_lock_unlock(&gLock);
    QTNeuralCacheFree(stale);
    QTNeuralCacheFree(cache);
}

static void QTNEnqueue(void (^job)(void)) {
    os_unfair_lock_lock(&gLock); gPendingJobs++; os_unfair_lock_unlock(&gLock);
    dispatch_async(Queue(), ^{ @autoreleasepool { job(); } os_unfair_lock_lock(&gLock); gPendingJobs--; os_unfair_lock_unlock(&gLock); });
}

static const char *StateName(QTNState state) {
    switch (state) {
        case QTNStateIdle: return "idle";
        case QTNStateLoading: return "loading";
        case QTNStateReady: return "ready";
        case QTNStateFailed: return "failed";
        case QTNStateMissing: return "missing";
    }
    return "failed";
}

static QTNState StartLoad(NSString *directory) {
    os_unfair_lock_lock(&gLock);
    BOOL start = ![gModelDirectory isEqualToString:directory];
    if (start) {
        gModelDirectory = directory; gState = QTNStateLoading; gFailure = @"";
        gModel = NULL; gVocab = nil; gContextReady = nil; gScoreEwma = 0;
        if (gCache) { gCache->retired = 1; QTNeuralCache *stale = NULL; ReleaseBoxLocked(gCache, &stale); gCache = NULL; QTNeuralCacheFree(stale); }
    }
    QTNState state = gState;
    os_unfair_lock_unlock(&gLock);
    if (start) QTNEnqueue(^{ LoadModel(directory); ComputeContext(); });
    return state;
}

// 宿主在引擎就绪、设置是开的时候调（后台线程）：先把这个库和模型载进来，第一键就不用等。
__attribute__((visibility("default"))) void quiet_neural_preload(const char *model_dir) {
    if (model_dir && *model_dir) StartLoad(@(model_dir));
}

// load(model_dir) -> 状态字符串。目录变了就重新加载（旧模型不释放：可能正被用，几十 MB 只在测试里换目录时出现）。
static int LuaLoad(lua_State *L) {
    const char *dir = lua_type(L, 1) == QT_LUA_TSTRING ? lua_tolstring(L, 1, NULL) : NULL;
    if (!dir || !*dir) { lua_pushstring(L, "missing"); return 1; }
    QTNState state = StartLoad(@(dir));
    lua_pushstring(L, StateName(state));
    return 1;
}

// context(text) -> "ready" | "pending" | 模型状态。
static int LuaContextBody(lua_State *L) {
    size_t len = 0; const char *raw = lua_type(L, 1) == QT_LUA_TSTRING ? lua_tolstring(L, 1, &len) : "";
    NSString *text = [[NSString alloc] initWithBytes:raw length:len encoding:NSUTF8StringEncoding] ?: @"";
    os_unfair_lock_lock(&gLock);
    QTNState state = gState;
    BOOL ready = state == QTNStateReady && gCache && [gContextReady isEqualToString:text];
    BOOL changed = ![gContextWanted isEqualToString:text];
    if (changed) gContextWanted = text;
    os_unfair_lock_unlock(&gLock);
    if (changed && (state == QTNStateReady || state == QTNStateLoading)) QTNEnqueue(^{ ComputeContext(); });
    lua_pushstring(L, ready ? "ready" : (state == QTNStateReady || state == QTNStateLoading) ? "pending" : StateName(state));
    return 1;
}
// Rime 的线程上不一定有自动释放池（测试进程整段只有一个），这里自己包一层，免得临时对象攒着。
static int LuaContext(lua_State *L) { @autoreleasepool { return LuaContextBody(L); } }

static BOOL SystemConstrained(void) {
    NSProcessInfo *info = NSProcessInfo.processInfo;
    if (@available(macOS 12.0, iOS 9.0, *)) if (info.lowPowerModeEnabled) return YES;
    return info.thermalState >= NSProcessInfoThermalStateSerious;
}

// score({text, ...}) -> {score, ...} 或 nil, 原因。只认当前上文已经算好的缓存。
static int LuaScoreBody(lua_State *L) {
    if (lua_type(L, 1) != QT_LUA_TTABLE) { lua_pushnil(L); lua_pushstring(L, "args"); return 2; }
    if (SystemConstrained()) { lua_pushnil(L); lua_pushstring(L, "low_power"); return 2; }
    int count = (int)lua_rawlen(L, 1);
    if (count < 2) { lua_pushnil(L); lua_pushstring(L, "pool"); return 2; }
    if (count > kMaxCandidates) count = kMaxCandidates;
    NSMutableArray<NSString *> *texts = [NSMutableArray arrayWithCapacity:(NSUInteger)count];
    for (int i = 1; i <= count; i++) {
        lua_rawgeti(L, 1, i);
        size_t len = 0; const char *s = lua_type(L, -1) == QT_LUA_TSTRING ? lua_tolstring(L, -1, &len) : NULL;
        NSString *text = s ? [[NSString alloc] initWithBytes:s length:len encoding:NSUTF8StringEncoding] : nil;
        lua_settop(L, -2);
        if (!text.length) { lua_pushnil(L); lua_pushstring(L, "args"); return 2; }
        [texts addObject:text];
    }
    os_unfair_lock_lock(&gLock);
    QTNeuralModel *model = gState == QTNStateReady ? gModel : NULL;
    QTNCacheBox *box = gCache;
    BOOL contextOK = box && gContextReady && [gContextReady isEqualToString:gContextWanted];
    BOOL slow = gScoreEwma > kSlowMs && (++gSlowSkips % kSlowProbeEvery) != 0;
    NSMutableArray<NSArray<NSNumber *> *> *ids = [NSMutableArray array];
    if (model && contextOK && !slow) for (NSString *text in texts) [ids addObject:IdsForText(text, NO, 64)];
    QTNeuralCache *cache = box ? box->cache : NULL;
    int cacheLength = cache ? QTNeuralCacheLength(cache) : 0;
    BOOL use = model && contextOK && !slow;
    if (use) box->refs++;
    os_unfair_lock_unlock(&gLock);
    if (!model) { lua_pushnil(L); lua_pushstring(L, "model"); return 2; }
    if (!contextOK) { lua_pushnil(L); lua_pushstring(L, "context"); return 2; }
    if (slow) { lua_pushnil(L); lua_pushstring(L, "slow"); return 2; }

    int32_t storage[kMaxCandidates][64]; const int32_t *cands[kMaxCandidates]; int lengths[kMaxCandidates];
    int used = 0, nodes = 0;
    for (NSArray<NSNumber *> *list in ids) {
        int n = (int)list.count;
        if (n <= 0 || n > 64 || cacheLength + n >= 256) break;
        if (nodes + n - 1 > kMaxNodes && used >= 2) break;   // 只对前 K 条打分（K 由节点上限定）
        for (int k = 0; k < n; k++) storage[used][k] = list[(NSUInteger)k].intValue;
        cands[used] = storage[used]; lengths[used] = n; nodes += n - 1; used++;
    }
    float scores[kMaxCandidates]; int ran = 0, rc = -1;
    double t0 = NowMs();
    if (used >= 2) rc = QTNeuralScore(model, cache, cands, lengths, used, scores, &ran);
    double ms = NowMs() - t0;
    QTNeuralCache *stale = NULL;
    os_unfair_lock_lock(&gLock);
    box->refs--; ReleaseBoxLocked(box, &stale);
    if (used >= 2) {
        gLastScoreMs = ms; gScoreCalls++;
        // 暂停期间的试探这次够快，就直接恢复，不用等滑动平均慢慢降下来。
        if (gScoreEwma == 0 || (gScoreEwma > kSlowMs && ms < kSlowMs / 2)) gScoreEwma = ms;
        else gScoreEwma = gScoreEwma * 0.9 + ms * 0.1;
    }
    os_unfair_lock_unlock(&gLock);
    QTNeuralCacheFree(stale);
    if (used < 2) { lua_pushnil(L); lua_pushstring(L, "pool"); return 2; }
    if (rc) { lua_pushnil(L); lua_pushstring(L, "score"); return 2; }
    lua_createtable(L, used, 0);
    for (int i = 0; i < used; i++) { lua_pushnumber(L, scores[i]); lua_rawseti(L, -2, i + 1); }
    lua_pushnil(L);
    lua_pushnumber(L, ms);
    return 3;
}
// Rime 的线程上不一定有自动释放池（测试进程整段只有一个），这里自己包一层，免得临时对象攒着。
static int LuaScore(lua_State *L) { @autoreleasepool { return LuaScoreBody(L); } }

// wait(timeout_ms) -> bool：等后台加载 / 上文缓存做完。只给测试和评测用。
static int LuaWait(lua_State *L) {
    int isnum = 0; double timeout = lua_tonumberx(L, 1, &isnum);
    if (!isnum || timeout <= 0) timeout = 5000;
    double deadline = NowMs() + timeout;
    BOOL idle = NO;
    while (NowMs() < deadline) {
        dispatch_sync(Queue(), ^{});
        os_unfair_lock_lock(&gLock); idle = gPendingJobs == 0; os_unfair_lock_unlock(&gLock);
        if (idle) break;
    }
    lua_pushboolean(L, idle);
    return 1;
}

static int LuaNow(lua_State *L) { lua_pushnumber(L, NowMs()); return 1; }
static int LuaMark(lua_State *L) { os_unfair_lock_lock(&gLock); gKeyMark = NowMs(); os_unfair_lock_unlock(&gLock); return 0; }
// 这一键前面已经用了多少毫秒（没记过就是 0）。
static int LuaSinceMark(lua_State *L) {
    os_unfair_lock_lock(&gLock); double mark = gKeyMark; os_unfair_lock_unlock(&gLock);
    lua_pushnumber(L, mark > 0 ? NowMs() - mark : 0);
    return 1;
}
static int LuaStats(lua_State *L) {
    os_unfair_lock_lock(&gLock);
    lua_createtable(L, 0, 10);
    lua_pushstring(L, StateName(gState)); lua_setfield(L, -2, "state");
    lua_pushstring(L, gFailure.UTF8String ?: ""); lua_setfield(L, -2, "failure");
    lua_pushnumber(L, gScoreEwma); lua_setfield(L, -2, "score_ewma_ms");
    lua_pushnumber(L, gLastScoreMs); lua_setfield(L, -2, "last_score_ms");
    lua_pushnumber(L, gLastContextMs); lua_setfield(L, -2, "last_context_ms");
    lua_pushnumber(L, gLoadMs); lua_setfield(L, -2, "load_ms");
    lua_pushinteger(L, gScoreCalls); lua_setfield(L, -2, "score_calls");
    lua_pushnumber(L, QTNeuralModelResidentBytes(gModel) / 1048576.0); lua_setfield(L, -2, "resident_mb");
    os_unfair_lock_unlock(&gLock);
    return 1;
}

// ---------------------------------------------------------------- #81 整句多路解码
// 解码器（词典映射 + octagram 实例）在后台队列上建；建好以后只在 Rime 的线程上用（decode 里），由 gDecoderLock 守着。
// 神经分走跨键前缀缓存（QTNeuralTrie）：同一上文下每个前缀只跑一次；上文缓存换了就按新上文重建。
typedef NS_ENUM(int, QTDState) { QTDStateIdle = 0, QTDStateLoading, QTDStateReady, QTDStateFailed, QTDStateMissing };
enum { kTrieCapacity = 512, kDecodeMaxTexts = 64 };
static const double kDecodeSlowMs = 8.0;    // 解码 + 打分的滑动平均超过这个就只停解码（#59 照常），隔 kSlowProbeEvery 次试一次
static QTDState gDecoderState = QTDStateIdle;
static NSString *gDecoderKey;               // table|schema
static NSString *gDecoderFailure = @"";
static QTDecoder *gDecoder;
static os_unfair_lock gDecoderLock = OS_UNFAIR_LOCK_INIT;   // 解码器和前缀树（Rime 线程上用）
static QTNeuralTrie *gTrie;
static long gTrieGeneration = -1;
static double gLastDecodeMs = 0, gDecoderLoadMs = 0, gDecodeEwma = 0;
static long gDecodeCalls = 0, gLastFresh = 0, gDecodeSlowSkips = 0;

static const char *DecoderStateName(QTDState state) {
    switch (state) {
        case QTDStateIdle: return "idle";
        case QTDStateLoading: return "loading";
        case QTDStateReady: return "ready";
        case QTDStateFailed: return "failed";
        case QTDStateMissing: return "missing";
    }
    return "failed";
}

// decoder(table_path, schema_path) -> 状态。路径变了就在后台重建（旧的不释放：可能正被用，只在测试里出现）。
static int LuaDecoder(lua_State *L) { @autoreleasepool {
    const char *table = lua_type(L, 1) == QT_LUA_TSTRING ? lua_tolstring(L, 1, NULL) : NULL;
    const char *schema = lua_type(L, 2) == QT_LUA_TSTRING ? lua_tolstring(L, 2, NULL) : NULL;
    if (!table || !*table || !schema || !*schema) { lua_pushstring(L, "missing"); return 1; }
    // 词典重新部署（librime 删旧文件写新文件）时路径不变：键里带上文件的 inode 和修改时间，变了就重建。
    struct stat st = {0};
    stat(table, &st);
    NSString *key = [NSString stringWithFormat:@"%s|%s|%llu|%ld", table, schema, (unsigned long long)st.st_ino, (long)st.st_mtimespec.tv_sec];
    NSString *tablePath = @(table), *schemaPath = @(schema);
    os_unfair_lock_lock(&gLock);
    BOOL start = ![gDecoderKey isEqualToString:key];
    if (start) { gDecoderKey = key; gDecoderState = QTDStateLoading; gDecoderFailure = @""; }
    QTDState state = gDecoderState;
    os_unfair_lock_unlock(&gLock);
    if (start) QTNEnqueue(^{
        double t0 = NowMs();
        char error[256] = {0};
        BOOL exists = [NSFileManager.defaultManager fileExistsAtPath:tablePath] && [NSFileManager.defaultManager fileExistsAtPath:schemaPath];
        QTDecoder *decoder = exists ? QTDecoderCreate(tablePath.fileSystemRepresentation, schemaPath.fileSystemRepresentation, error, sizeof error) : NULL;
        // 两把锁不嵌套：先装解码器（gDecoderLock），再改状态（gLock）。
        os_unfair_lock_lock(&gLock);
        BOOL current = [gDecoderKey isEqualToString:key];
        os_unfair_lock_unlock(&gLock);
        if (current && decoder) {
            os_unfair_lock_lock(&gDecoderLock);
            gDecoder = decoder; decoder = NULL;   // 旧解码器不释放（见上）
            os_unfair_lock_unlock(&gDecoderLock);
        }
        os_unfair_lock_lock(&gLock);
        if (current && [gDecoderKey isEqualToString:key]) {
            gDecoderState = !decoder && error[0] == 0 && exists ? QTDStateReady : exists ? QTDStateFailed : QTDStateMissing;
            gDecoderFailure = gDecoderState == QTDStateReady ? @"" : exists ? @(error) : @"files missing";
            gDecoderLoadMs = NowMs() - t0;
        }
        os_unfair_lock_unlock(&gLock);
        if (decoder) QTDecoderFree(decoder);
        if (!exists || error[0]) NSLog(@"Ztype sentence decoder disabled: %s", exists ? error : "files missing");
    });
    lua_pushstring(L, DecoderStateName(state));
    return 1;
}}

// UTF-8 → 模型字 id（不在字表的是 unk）；超过 64 字返回 0。
static int TextIds(const char *s, size_t len, int32_t *out, int cap) {
    int n = 0;
    for (size_t i = 0; i < len;) {
        unsigned char c = (unsigned char)s[i];
        uint32_t cp; size_t k;
        if (c < 0x80) { cp = c; k = 1; }
        else if (c < 0xE0) { cp = c & 0x1F; k = 2; }
        else if (c < 0xF0) { cp = c & 0x0F; k = 3; }
        else { cp = c & 0x07; k = 4; }
        if (i + k > len) return 0;
        for (size_t j = 1; j < k; j++) cp = (cp << 6) | ((unsigned char)s[i + j] & 0x3F);
        i += k;
        if (n >= cap) return 0;
        int32_t id = -1;
        if (cp < 65536 && gVocabBMP) id = gVocabBMP[cp];
        else if (cp >= 65536) { NSNumber *v = gVocab[@(cp)]; id = v ? v.intValue : -1; }
        out[n++] = id >= 0 ? id : gUnk;
    }
    return n;
}

static void PushNumberOrNil(lua_State *L, double value) { if (isnan(value)) lua_pushnil(L); else lua_pushnumber(L, value); }

// decode(input, {librime 候选文字…}, {topk=, compcap=, bmax=, bmin=}) ->
//   items（池子：{text, code, preedit, g, n, beam, completion, words}…）, lib（{g, n}…，和传进来的顺序一样）, 耗时 ms
//   或 nil, 原因（decoder 没建好、不是全拼、模型 / 上文缓存没好、低电量、最近偏慢…）。
// g：语法分（和 librime Sentence.weight 同尺度）；n：神经分（按字平均对数概率，带上文）。拼不出的 g、没打分的 n 是 nil。
static int LuaDecodeBody(lua_State *L) {
    size_t inputLength = 0;
    const char *input = lua_type(L, 1) == QT_LUA_TSTRING ? lua_tolstring(L, 1, &inputLength) : NULL;
    if (!input || !inputLength) { lua_pushnil(L); lua_pushstring(L, "args"); return 2; }
    if (SystemConstrained()) { lua_pushnil(L); lua_pushstring(L, "low_power"); return 2; }
    QTDecoderParams params; QTDecoderDefaults(&params);
    BOOL waitMode = NO;
    if (lua_type(L, 3) == QT_LUA_TTABLE) {
        struct { const char *name; int isInt; void *field; } fields[] = {
            {"topk", 1, &params.topk}, {"compcap", 1, &params.compcap}, {"compk", 1, &params.compk}, {"single", 1, &params.single}, {"multi", 1, &params.multi},
            {"bmax", 0, &params.bmax}, {"bmin", 0, &params.bmin}, {"decay", 0, &params.decay},
        };
        for (size_t i = 0; i < sizeof fields / sizeof *fields; i++) {
            lua_getfield(L, 3, fields[i].name);
            int isnum = 0; double value = lua_tonumberx(L, -1, &isnum);
            if (isnum && value > 0) { if (fields[i].isInt) *(int *)fields[i].field = (int)value; else *(double *)fields[i].field = value; }
            lua_settop(L, -2);
        }
        if (params.topk > kDecodeMaxTexts) params.topk = kDecodeMaxTexts;
        lua_getfield(L, 3, "wait");
        waitMode = lua_toboolean(L, -1) != 0;
        lua_settop(L, -2);
    }
    int nlib = lua_type(L, 2) == QT_LUA_TTABLE ? (int)lua_rawlen(L, 2) : 0;
    if (nlib > 16) nlib = 16;
    char *libStorage[16] = {0}; const char *lib[16]; double libG[16];
    for (int i = 0; i < nlib; i++) {
        lua_rawgeti(L, 2, i + 1);
        size_t len = 0; const char *t = lua_type(L, -1) == QT_LUA_TSTRING ? lua_tolstring(L, -1, &len) : "";
        libStorage[i] = strndup(t ? t : "", len); lib[i] = libStorage[i] ? libStorage[i] : "";
        lua_settop(L, -2);
    }
    // 模型、上文缓存、解码器都要好了才做。
    os_unfair_lock_lock(&gLock);
    QTNeuralModel *model = gState == QTNStateReady ? gModel : NULL;
    QTNCacheBox *box = gCache;
    BOOL contextOK = box && gContextReady && [gContextReady isEqualToString:gContextWanted];
    QTDState decoderState = gDecoderState;
    // 低性能降级：#59 打分已经判成慢（整机慢）就不解码；解码自己慢（滑动平均 > kDecodeSlowMs）只停解码，
    // 隔 kSlowProbeEvery 次试一次。opts.wait（评测、测试，整串 set_input、每串都从头解码）不看解码自己的慢。
    BOOL deviceSlow = gScoreEwma > kSlowMs;
    BOOL decodeSlow = !waitMode && gDecodeEwma > kDecodeSlowMs && (++gDecodeSlowSkips % kSlowProbeEvery) != 0;
    BOOL slow = deviceSlow || decodeSlow;
    BOOL use = model && contextOK && decoderState == QTDStateReady && !slow;
    if (use) box->refs++;
    os_unfair_lock_unlock(&gLock);
    const char *why = !model ? "model" : !contextOK ? "context" : decoderState != QTDStateReady ? "decoder" : slow ? "slow" : NULL;
    if (why) { for (int i = 0; i < nlib; i++) free(libStorage[i]); lua_pushnil(L); lua_pushstring(L, why); return 2; }

    double t0 = NowMs();
    os_unfair_lock_lock(&gDecoderLock);
    const QTDecoderItem *items = NULL;
    int count = gDecoder ? QTDecoderRun(gDecoder, input, &params, lib, nlib, libG, &items) : -1;
    int rc = -1, fresh = 0;
    float scores[kDecodeMaxTexts + 16];
    int libSlot[16];
    if (count > 0) {
        if (!gTrie || gTrieGeneration != box->generation) {
            QTNeuralTrieFree(gTrie);
            gTrie = QTNeuralTrieCreate(model, box->cache, kTrieCapacity);
            gTrieGeneration = gTrie ? box->generation : -1;
        }
        // 要打分的文字：池子 + librime 候选（去重）。
        int32_t storage[kDecodeMaxTexts + 16][64]; const int32_t *cands[kDecodeMaxTexts + 16]; int lengths[kDecodeMaxTexts + 16];
        const char *texts[kDecodeMaxTexts + 16]; int n = 0;
        for (int i = 0; i < count && n < kDecodeMaxTexts; i++) texts[n++] = items[i].text;
        for (int i = 0; i < nlib; i++) {
            libSlot[i] = -1;
            for (int j = 0; j < n; j++) if (!strcmp(texts[j], lib[i])) { libSlot[i] = j; break; }
            if (libSlot[i] < 0 && lib[i][0]) { libSlot[i] = n; texts[n++] = lib[i]; }
        }
        int ok = gTrie != NULL;
        for (int j = 0; ok && j < n; j++) {
            lengths[j] = TextIds(texts[j], strlen(texts[j]), storage[j], 64);
            cands[j] = storage[j];
            if (lengths[j] <= 0) ok = 0;
        }
        if (ok) rc = QTNeuralTrieScore(model, gTrie, cands, lengths, n, scores, &fresh);
        if (rc && gTrie) {  // 装不下（长句、很多候选）：清空再来一次在 QTNeuralTrieScore 里已经做过；还不行就放弃
            rc = -1;
        }
    }
    os_unfair_lock_unlock(&gDecoderLock);
    double ms = NowMs() - t0;
    QTNeuralCache *stale = NULL;
    os_unfair_lock_lock(&gLock);
    box->refs--; ReleaseBoxLocked(box, &stale);
    if (count > 0) {
        gLastDecodeMs = ms; gDecodeCalls++; gLastFresh = fresh;
        if (gDecodeEwma == 0 || (gDecodeEwma > kDecodeSlowMs && ms < kDecodeSlowMs / 2)) gDecodeEwma = ms;
        else gDecodeEwma = gDecodeEwma * 0.9 + ms * 0.1;
    }
    os_unfair_lock_unlock(&gLock);
    QTNeuralCacheFree(stale);
    if (count <= 0 || rc) {
        for (int i = 0; i < nlib; i++) free(libStorage[i]);
        lua_pushnil(L); lua_pushstring(L, count <= 0 ? "pinyin" : "score"); return 2;
    }
    lua_createtable(L, count, 0);
    for (int i = 0; i < count; i++) {
        lua_createtable(L, 0, 8);
        lua_pushstring(L, items[i].text); lua_setfield(L, -2, "text");
        lua_pushstring(L, items[i].code); lua_setfield(L, -2, "code");
        lua_pushstring(L, items[i].preedit); lua_setfield(L, -2, "preedit");
        lua_pushnumber(L, items[i].g); lua_setfield(L, -2, "g");
        PushNumberOrNil(L, i < kDecodeMaxTexts ? scores[i] : NAN); lua_setfield(L, -2, "n");
        lua_pushinteger(L, items[i].beam); lua_setfield(L, -2, "beam");
        lua_pushinteger(L, items[i].completion); lua_setfield(L, -2, "completion");
        lua_pushinteger(L, items[i].words); lua_setfield(L, -2, "words");
        lua_rawseti(L, -2, i + 1);
    }
    lua_createtable(L, nlib, 0);
    for (int i = 0; i < nlib; i++) {
        lua_createtable(L, 0, 2);
        PushNumberOrNil(L, libG[i]); lua_setfield(L, -2, "g");
        PushNumberOrNil(L, libSlot[i] >= 0 ? scores[libSlot[i]] : NAN); lua_setfield(L, -2, "n");
        lua_rawseti(L, -2, i + 1);
        free(libStorage[i]);
    }
    lua_pushnumber(L, ms);
    return 3;
}
static int LuaDecode(lua_State *L) { @autoreleasepool { return LuaDecodeBody(L); } }

static int LuaDecoderStats(lua_State *L) {
    long codes = 0, queries = 0, nodes = 0, computed = 0, reused = 0, resets = 0; size_t trieBytes = 0;
    os_unfair_lock_lock(&gDecoderLock);
    QTDecoderStats(gDecoder, &codes, &queries);
    QTNeuralTrieStats(gTrie, &nodes, &computed, &reused, &resets);
    QTNeuralTrie *trie = gTrie;
    os_unfair_lock_unlock(&gDecoderLock);
    os_unfair_lock_lock(&gLock);
    trieBytes = QTNeuralTrieBytes(trie, gModel);
    lua_createtable(L, 0, 14);
    lua_pushstring(L, DecoderStateName(gDecoderState)); lua_setfield(L, -2, "state");
    lua_pushstring(L, gDecoderFailure.UTF8String ?: ""); lua_setfield(L, -2, "failure");
    lua_pushnumber(L, gScoreEwma); lua_setfield(L, -2, "score_ewma_ms");
    lua_pushnumber(L, gDecodeEwma); lua_setfield(L, -2, "decode_ewma_ms");
    lua_pushnumber(L, gLastDecodeMs); lua_setfield(L, -2, "last_decode_ms");
    lua_pushnumber(L, gDecoderLoadMs); lua_setfield(L, -2, "load_ms");
    lua_pushinteger(L, gDecodeCalls); lua_setfield(L, -2, "decode_calls");
    lua_pushinteger(L, gLastFresh); lua_setfield(L, -2, "last_fresh_nodes");
    os_unfair_lock_unlock(&gLock);
    lua_pushinteger(L, codes); lua_setfield(L, -2, "cached_codes");
    lua_pushinteger(L, queries); lua_setfield(L, -2, "grammar_queries");
    lua_pushinteger(L, nodes); lua_setfield(L, -2, "trie_nodes");
    lua_pushinteger(L, computed); lua_setfield(L, -2, "trie_computed");
    lua_pushinteger(L, reused); lua_setfield(L, -2, "trie_reused");
    lua_pushinteger(L, resets); lua_setfield(L, -2, "trie_resets");
    lua_pushnumber(L, trieBytes / 1048576.0); lua_setfield(L, -2, "trie_mb");
    return 1;
}

// 测试钩子（C 导出，测试进程 dlopen 同一个路径拿到同一份状态）：把打分耗时的滑动平均设成给定值，模拟低性能。
__attribute__((visibility("default"))) void quiet_neural_test_set_score_ewma(double value) {
    os_unfair_lock_lock(&gLock); gScoreEwma = value; gSlowSkips = 0; os_unfair_lock_unlock(&gLock);
}
// #81 测试钩子：解码耗时的滑动平均（模拟解码偏慢：只停解码，#59 照常）；读最近一次解码的耗时 / 新算的前缀节点数。
__attribute__((visibility("default"))) void quiet_neural_test_set_decode_ewma(double value) {
    os_unfair_lock_lock(&gLock); gDecodeEwma = value; gDecodeSlowSkips = 0; os_unfair_lock_unlock(&gLock);
}
__attribute__((visibility("default"))) void quiet_neural_test_decode_stats(double *last_ms, long *fresh, long *calls) {
    os_unfair_lock_lock(&gLock);
    if (last_ms) *last_ms = gLastDecodeMs;
    if (fresh) *fresh = gLastFresh;
    if (calls) *calls = gDecodeCalls;
    os_unfair_lock_unlock(&gLock);
}

__attribute__((visibility("default"))) int luaopen_quiet_neural(lua_State *L) {
    lua_createtable(L, 0, 16);
    lua_pushcclosure(L, LuaLoad, 0); lua_setfield(L, -2, "load");
    lua_pushcclosure(L, LuaContext, 0); lua_setfield(L, -2, "context");
    lua_pushcclosure(L, LuaScore, 0); lua_setfield(L, -2, "score");
    lua_pushcclosure(L, LuaWait, 0); lua_setfield(L, -2, "wait");
    lua_pushcclosure(L, LuaNow, 0); lua_setfield(L, -2, "now");
    lua_pushcclosure(L, LuaMark, 0); lua_setfield(L, -2, "mark");
    lua_pushcclosure(L, LuaSinceMark, 0); lua_setfield(L, -2, "since_mark");
    lua_pushcclosure(L, LuaStats, 0); lua_setfield(L, -2, "stats");
    lua_pushcclosure(L, LuaDecoder, 0); lua_setfield(L, -2, "decoder");
    lua_pushcclosure(L, LuaDecode, 0); lua_setfield(L, -2, "decode");
    lua_pushcclosure(L, LuaDecoderStats, 0); lua_setfield(L, -2, "decoder_stats");
    return 1;
}
