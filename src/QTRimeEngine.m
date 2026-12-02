#import "QTRimeEngine.h"
#import "QTGlossary.h"
#import "QTSelectionMemory.h"
#import "QTUserDictionary.h"
#import <CommonCrypto/CommonDigest.h>
#import <os/log.h>
#import <os/lock.h>
#include <mach/mach_time.h>
#include <sys/sysctl.h>
#include <sys/time.h>
#include <fcntl.h>
#include <unistd.h>

NSNotificationName const QTRimeEngineDidBecomeReadyNotification = @"QTRimeEngineDidBecomeReadyNotification";
NSNotificationName const QTRimeEngineDidFailNotification = @"QTRimeEngineDidFailNotification";

#pragma mark - #35 启动打点

static os_unfair_lock QTStartupLock = OS_UNFAIR_LOCK_INIT;
static uint64_t QTStartupOrigin;
static NSMutableDictionary<NSString *, NSNumber *> *QTStartupValues;

static os_log_t QTStartupOSLog(void) {
    static os_log_t log;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ log = os_log_create("com.quiettype.inputmethod", "startup"); });
    return log;
}

static double QTMachMilliseconds(uint64_t delta) {
    static mach_timebase_info_data_t timebase;
    if (!timebase.denom) mach_timebase_info(&timebase);
    return (double)delta * timebase.numer / timebase.denom / 1e6;
}

void QTStartupBegin(void) {
    os_unfair_lock_lock(&QTStartupLock);
    if (!QTStartupOrigin) QTStartupOrigin = mach_absolute_time();
    os_unfair_lock_unlock(&QTStartupLock);
    // 进程真正开始（含 dyld、Gatekeeper 校验）到 main 第一行的时间。
    struct kinfo_proc info;
    size_t size = sizeof(info);
    int mib[] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()};
    struct timeval now;
    gettimeofday(&now, NULL);
    if (sysctl(mib, 4, &info, &size, NULL, 0) == 0 && size) {
        struct timeval start = info.kp_proc.p_starttime;
        double ms = (now.tv_sec - start.tv_sec) * 1000.0 + (now.tv_usec - start.tv_usec) / 1000.0;
        if (ms >= 0 && ms < 600000) QTStartupRecord(@"process_to_main_ms", ms);
    }
}

double QTStartupElapsedMilliseconds(void) {
    os_unfair_lock_lock(&QTStartupLock);
    if (!QTStartupOrigin) QTStartupOrigin = mach_absolute_time();
    uint64_t origin = QTStartupOrigin;
    os_unfair_lock_unlock(&QTStartupLock);
    return QTMachMilliseconds(mach_absolute_time() - origin);
}

void QTStartupRecord(NSString *name, double value) {
    double rounded = round(value * 10) / 10;
    os_unfair_lock_lock(&QTStartupLock);
    if (!QTStartupValues) QTStartupValues = [NSMutableDictionary dictionary];
    QTStartupValues[name] = @(rounded);
    os_unfair_lock_unlock(&QTStartupLock);
    os_log(QTStartupOSLog(), "%{public}@ = %{public}.1f", name, rounded);
}

void QTStartupMarkNow(NSString *name) { QTStartupRecord(name, QTStartupElapsedMilliseconds()); }

NSDictionary<NSString *, NSNumber *> *QTStartupSnapshot(void) {
    os_unfair_lock_lock(&QTStartupLock);
    NSDictionary *copy = [QTStartupValues copy] ?: @{};
    os_unfair_lock_unlock(&QTStartupLock);
    return copy;
}

void QTStartupAppendLog(NSString *userDirectory, NSDictionary<NSString *, id> *record) {
    NSData *json = [NSJSONSerialization dataWithJSONObject:record options:NSJSONWritingSortedKeys error:NULL];
    NSString *line = json ? [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding] : nil;
    if (!line.length) return;
    os_log(QTStartupOSLog(), "%{public}@", line);
    if (!userDirectory.length) return;
    // 放在 logs/ 子目录：写它不会刷新 rime 用户目录本身的修改时间（否则又触发维护）。
    NSString *directory = [userDirectory stringByAppendingPathComponent:@"logs"];
    NSString *path = [directory stringByAppendingPathComponent:@"startup.log"];
    @synchronized (QTRimeEngine.class) {
        [NSFileManager.defaultManager createDirectoryAtPath:directory withIntermediateDirectories:YES
            attributes:@{NSFilePosixPermissions: @0700} error:NULL];
        NSString *existing = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL] ?: @"";
        NSMutableArray *lines = [[existing componentsSeparatedByString:@"\n"] mutableCopy];
        [lines removeObject:@""];
        [lines addObject:line];
        if (lines.count > 40) [lines removeObjectsInRange:NSMakeRange(0, lines.count - 40)];
        [[[lines componentsJoinedByString:@"\n"] stringByAppendingString:@"\n"]
            writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    }
}

static dispatch_block_t QTPreparationTestHook;

// Teaching a short, confirmed phrase must not walk an unbounded candidate list.
static size_t QTTrainingCandidateIndex(RimeApi *api, RimeSessionId session,
                                      NSString *text, NSTimeInterval deadline) {
    RimeCandidateListIterator iterator = {0};
    size_t selected = SIZE_MAX;
    if (api->candidate_list_begin(session, &iterator)) {
        for (NSUInteger count = 0; count < 256 &&
             NSProcessInfo.processInfo.systemUptime < deadline; ++count) {
            if (!api->candidate_list_next(&iterator)) break;
            if (iterator.candidate.text &&
                strcmp(iterator.candidate.text, text.UTF8String) == 0) {
                selected = iterator.index;
                break;
            }
        }
        api->candidate_list_end(&iterator);
    }
    return selected;
}

static BOOL QTTrainingIsChinese(NSString *text) {
    if (!text.length) return NO;
    for (NSUInteger index = 0; index < text.length; ++index) {
        unichar c = [text characterAtIndex:index];
        if (!((c >= 0x3400 && c <= 0x4DBF) || (c >= 0x4E00 && c <= 0x9FFF)))
            return NO;
    }
    return YES;
}

static void QTResetTeachingSession(RimeApi *api, RimeSessionId session) {
    api->clear_composition(session);
    // A teaching session never forwards commits to the user's text client.
    // Discard a pending result even after an unsuccessful partial replay.
    RIME_STRUCT(RimeCommit, commit);
    if (api->get_commit(session, &commit)) api->free_commit(&commit);
}

@interface QTRimeEngine ()
@property(nonatomic, readwrite) QTRimeEngineState state;
@end

@interface QTRecentSelectionUndo ()
@property(nonatomic, weak) QTRimeEngine *owner;
@property(nonatomic, strong) QTSelectionMemory *memory;
@property(nonatomic, strong) QTSelectionMemorySnapshot *snapshot;
@property(nonatomic, copy) NSString *afterRevision;
@property(nonatomic, strong) QTCorrectionMemory *correctionMemory;
@property(nonatomic, copy) NSDictionary *correctionEntries;
@property(nonatomic, copy) NSString *correctionBefore;
@property(nonatomic, copy) NSString *correctionAfter;
@property(nonatomic) RimeSessionId session;
@property(nonatomic) uint64_t generation;
@property(nonatomic) BOOL finished;
@property(nonatomic) BOOL consumed;
@property(nonatomic, copy) NSString *committedText;    // #92
@property(nonatomic, copy) NSString *nativeEntry;      // #92 文字\t拼音\t上屏前次数
@property(nonatomic) uint64_t teachingSerial;          // #92 上屏时私有教学会话的学习序号
@end
@implementation QTRecentSelectionUndo
@end

// #86 本机补充词表：用户目录里的这个文件就是 quiet_pinyin 的 pack（translator/packs: quiet_local）。
// 只在用户本机生成，不随包；没有这个文件时引擎不加载任何东西。
static NSString *const QTLocalSupplementSource = @"quiet_local.dict.yaml";
static NSString *const QTLocalSupplementTable = @"quiet_local.table.bin";

@implementation QTRimeEngine {
    BOOL _initialized;
    NSString *_sharedDirectory;
    NSString *_logDirectory;
    NSString *_prebuiltDirectory;
    NSString *_stagingDirectory;
    NSString *_syncDirectory;
    QTSelectionMemory *_selectionMemory;
    QTEnglishMemory *_englishMemory;
    QTCorrectionMemory *_correctionMemory;
    NSMutableDictionary<NSString *, QTSelectionMemory *> *_schemeMemories;
    RimeSessionId _teachingSession;
    uint64_t _teachingSerial; // #92 私有教学会话每往 librime 用户词库里选一次就 +1
    NSMutableArray<NSString *> *_pendingNativeRollbacks; // #92 等用户停手再改的 librime 回滚（上屏先后）
    NSTimeInterval _lastUserActivity;
    BOOL _nativeRollbackScheduled;
    uint64_t _nativeRollbackToken;
    NSUInteger _nativeRollbackAttempts;
    NSMutableSet<NSNumber *> *_clientSessions;
    dispatch_queue_t _prepareQueue;
    NSUInteger _prepareToken;
    RimeSessionId _preparedProbe;
}

- (instancetype)init {
    if ((self = [super init])) {
        _sessionGeneration = 1; // Zero is reserved for a controller without a session.
        _clientSessions = [NSMutableSet set];
        _prepareQueue = dispatch_queue_create("com.quiettype.engine.prepare", DISPATCH_QUEUE_SERIAL);
    }
    return self;
}

+ (instancetype)sharedEngine {
    static QTRimeEngine *engine;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ engine = [[self alloc] init]; });
    return engine;
}

- (BOOL)isPreparing { return _state == QTRimeEngineStatePreparing; }

+ (void)setPreparationTestHook:(dispatch_block_t)hook { QTPreparationTestHook = [hook copy]; }

// 打包数据指纹：版本号 + 共享数据目录里每个文件的名字、大小、修改时间。只 stat，不读内容。
- (NSString *)deploymentFingerprint {
    NSFileManager *files = NSFileManager.defaultManager;
    NSDictionary *info = NSBundle.mainBundle.infoDictionary;
    NSMutableString *text = [NSMutableString stringWithFormat:@"%@\n%@\n%s\n",
        info[@"CFBundleShortVersionString"] ?: @"", info[@"CFBundleVersion"] ?: @"",
        _api->get_version ? _api->get_version() : ""];
    for (NSString *sub in @[@"", @"build", @"lua", @"cn_dicts", @"en_dicts"]) {
        NSString *directory = sub.length ? [_sharedDirectory stringByAppendingPathComponent:sub] : _sharedDirectory;
        NSArray *names = [[files contentsOfDirectoryAtPath:directory error:NULL] sortedArrayUsingSelector:@selector(compare:)];
        for (NSString *name in names) {
            NSDictionary *attributes = [files attributesOfItemAtPath:[directory stringByAppendingPathComponent:name] error:NULL];
            [text appendFormat:@"%@/%@:%llu:%.0f\n", sub, name, attributes.fileSize,
                attributes.fileModificationDate.timeIntervalSince1970];
        }
    }
    // #86 本机补充词表（schema 的 translator/packs）：放进、换掉、删掉都要重新部署一次。
    NSDictionary *local = [files attributesOfItemAtPath:[_userDataDirectory stringByAppendingPathComponent:QTLocalSupplementSource] error:NULL];
    [text appendFormat:@"user/%@:%llu:%.0f\n", QTLocalSupplementSource, local.fileSize, local.fileModificationDate.timeIntervalSince1970];
    NSData *data = [text dataUsingEncoding:NSUTF8StringEncoding];
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *hex = [NSMutableString string];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; ++i) [hex appendFormat:@"%02x", digest[i]];
    return hex;
}

// Maintenance is local schema/dictionary compilation. No downloader or sync
// action is invoked. User dictionaries remain inside user_data_dir.
- (void)runMaintenance {
    uint64_t begin = mach_absolute_time();
    // full_check：不靠目录修改时间判断，逐个方案检查（只在版本或打包数据变了时走到这里）。
    BOOL started = _api->start_maintenance(True);
    QTStartupRecord(@"maintenance_started", started ? 1 : 0);
    _api->join_maintenance_thread();
    QTStartupRecord(@"maintenance_ms", QTMachMilliseconds(mach_absolute_time() - begin));
    begin = mach_absolute_time();
    NSString *pausedSchema = [_sharedDirectory stringByAppendingPathComponent:@"quiet_pinyin_paused.schema.yaml"];
    if ([NSFileManager.defaultManager fileExistsAtPath:pausedSchema]) _api->deploy_schema(pausedSchema.fileSystemRepresentation);
    QTStartupRecord(@"paused_schema_ms", QTMachMilliseconds(mach_absolute_time() - begin));
}

- (RimeSessionId)createProbeSession {
    uint64_t begin = mach_absolute_time();
    RimeSessionId probe = _api->create_session();
    BOOL valid = probe && _api->select_schema(probe, "quiet_pinyin");
    QTStartupRecord(@"session_ms", QTMachMilliseconds(mach_absolute_time() - begin));
    if (!valid && probe) { _api->destroy_session(probe); probe = 0; }
    return probe;
}

// 在准备队列上跑。不碰只属于主线程的状态（_ready、_state、_clientSessions、
// _sessionGeneration）；就绪由主线程在 finishPreparation 里宣布。
- (BOOL)prepareNativeWithSharedDirectory:(NSString *)sharedDirectory
                           userDirectory:(NSString *)userDirectory
                                   error:(NSError **)error {
    uint64_t prepareBegin = mach_absolute_time();
    NSFileManager *files = NSFileManager.defaultManager;
    NSString *schema = [sharedDirectory stringByAppendingPathComponent:@"quiet_pinyin.schema.yaml"];
    if (![files fileExistsAtPath:schema]) {
        if (error) *error = [NSError errorWithDomain:@"QuietType" code:1
            userInfo:@{NSLocalizedDescriptionKey: @"Bundled quiet_pinyin schema is missing."}];
        return NO;
    }
    NSString *model = [sharedDirectory stringByAppendingPathComponent:@"wanxiang-lts-zh-hans.gram"];
    if (![files fileExistsAtPath:model]) {
        if (error) *error = [NSError errorWithDomain:@"QuietType" code:3
            userInfo:@{NSLocalizedDescriptionKey: @"Bundled offline sentence model is missing."}];
        return NO;
    }
    _sharedDirectory = [sharedDirectory copy];
    _userDataDirectory = [userDirectory copy];
    _logDirectory = [userDirectory stringByAppendingPathComponent:@"logs"];
    _stagingDirectory = [userDirectory stringByAppendingPathComponent:@"build"];
    _syncDirectory = [userDirectory stringByAppendingPathComponent:@"sync"];
    _prebuiltDirectory = [sharedDirectory stringByAppendingPathComponent:@"build"];
    for (NSString *directory in @[_userDataDirectory, _logDirectory, _stagingDirectory, _syncDirectory]) {
        if (![files createDirectoryAtPath:directory withIntermediateDirectories:YES
            attributes:@{NSFilePosixPermissions: @0700} error:error]) return NO;
    }

    _api = rime_get_api();
    RIME_STRUCT(RimeTraits, traits);
    traits.shared_data_dir = _sharedDirectory.fileSystemRepresentation;
    traits.user_data_dir = _userDataDirectory.fileSystemRepresentation;
    traits.distribution_name = "Ztype";
    traits.distribution_code_name = "quiettype";
    // Outlives this method: Rime keeps the pointer for the session lifetime.
    static char version[32];
    NSString *bundleVersion = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
    strlcpy(version, (bundleVersion ?: @"0.9.0").UTF8String, sizeof(version));
    traits.distribution_version = version;
    traits.app_name = "rime.quiettype";
    traits.log_dir = _logDirectory.fileSystemRepresentation;
    traits.min_log_level = 2; // Errors only; never log keystrokes or candidate content.
    traits.prebuilt_data_dir = _prebuiltDirectory.fileSystemRepresentation;
    traits.staging_dir = _stagingDirectory.fileSystemRepresentation;
    static const char *modules[] = {"default", "lua", "octagram", NULL};
    traits.modules = modules;
    uint64_t begin = mach_absolute_time();
    _api->setup(&traits);
    _api->initialize(&traits);
    _initialized = YES;
    QTStartupRecord(@"engine_setup_ms", QTMachMilliseconds(mach_absolute_time() - begin));

    // #86：补充词表删掉以后，编好的 pack 也删掉（librime 有编好的 pack 就会加载，不管源文件还在不在）。
    if (![files fileExistsAtPath:[_userDataDirectory stringByAppendingPathComponent:QTLocalSupplementSource]])
        [files removeItemAtPath:[_stagingDirectory stringByAppendingPathComponent:QTLocalSupplementTable] error:NULL];

    // #35：Rime 自己按目录修改时间判断要不要维护，而 Ztype 每次记录选词都会
    // 原子写 quiettype_choices.json，刷新用户目录的修改时间，于是每次启动都全量
    // 维护一遍（秒级）。改成只在版本号或打包数据变了时维护；暂停学习方案的部署
    // 也并进这一步。标记放在 build/（不在用户目录顶层，写它不会刷新目录时间）。
    NSString *marker = [_stagingDirectory stringByAppendingPathComponent:@"quiettype_deployed.json"];
    NSString *fingerprint = [self deploymentFingerprint];
    NSData *markerData = [NSData dataWithContentsOfFile:marker];
    NSDictionary *deployed = markerData ? [NSJSONSerialization JSONObjectWithData:markerData options:0 error:NULL] : nil;
    BOOL maintain = !([deployed isKindOfClass:NSDictionary.class] && [deployed[@"fingerprint"] isEqual:fingerprint]);
    // 暂停学习方案只在维护时部署；它的编译结果没了（用户删过 build/）也要补。
    NSString *pausedName = @"quiet_pinyin_paused.schema.yaml";
    if (!maintain && [files fileExistsAtPath:[_sharedDirectory stringByAppendingPathComponent:pausedName]] &&
        ![files fileExistsAtPath:[_stagingDirectory stringByAppendingPathComponent:pausedName]] &&
        ![files fileExistsAtPath:[_prebuiltDirectory stringByAppendingPathComponent:pausedName]]) maintain = YES;
    QTStartupRecord(@"maintenance_needed", maintain ? 1 : 0);
    if (maintain) [self runMaintenance];
    RimeSessionId probe = [self createProbeSession];
    if (!probe && !maintain) {
        // 编译结果被删或损坏：补跑一次维护再试。
        QTStartupRecord(@"maintenance_recovery", 1);
        maintain = YES;
        [self runMaintenance];
        probe = [self createProbeSession];
    }
    if (!probe) {
        if (error) *error = [NSError errorWithDomain:@"QuietType" code:2
            userInfo:@{NSLocalizedDescriptionKey: @"Unable to deploy the local pinyin schema."}];
        _api->cleanup_all_sessions();
        _api->finalize();
        _initialized = NO;
        return NO;
    }
    if (maintain) {
        NSDictionary *record = @{@"fingerprint": fingerprint,
            @"version": [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @""};
        [[NSJSONSerialization dataWithJSONObject:record options:0 error:NULL] writeToFile:marker atomically:YES];
    }
    begin = mach_absolute_time();
    _schemeMemories = [NSMutableDictionary dictionary];
    _selectionMemory = [[QTSelectionMemory alloc] initWithPath:
        [userDirectory stringByAppendingPathComponent:@"quiettype_choices.json"]];
    _englishMemory = [[QTEnglishMemory alloc] initWithPath:
        [userDirectory stringByAppendingPathComponent:@"quiettype_english.json"]];
    _correctionMemory = [[QTCorrectionMemory alloc] initWithPath:
        [userDirectory stringByAppendingPathComponent:@"quiettype_corrections.json"]];
    // #65：联想数据由引擎里的 Lua 追加写；这里先建好空文件并定成 0600（和其他学习记录一样），
    // Lua 用追加 / 原地重写打开，不会改权限。
    NSString *association = [userDirectory stringByAppendingPathComponent:@"quiet_association.txt"];
    if (![files fileExistsAtPath:association])
        [files createFileAtPath:association contents:[NSData data] attributes:@{NSFilePosixPermissions: @0600}];
    else [files setAttributes:@{NSFilePosixPermissions: @0600} ofItemAtPath:association error:NULL];
    // Keep the already validated session private and warm. Creating a new
    // session/schema for every learned pair can reload dictionaries and the
    // language model on the input thread before candidate lookup even begins.
    _preparedProbe = probe;
    _api->set_option(probe, "ascii_mode", False);
    _api->set_option(probe, "full_shape", False);
    QTStartupRecord(@"memory_ms", QTMachMilliseconds(mach_absolute_time() - begin));
    QTStartupRecord(@"engine_prepare_ms", QTMachMilliseconds(mach_absolute_time() - prepareBegin));
    return YES;
}

// 主线程：宣布就绪。后台写的 _api、_selectionMemory 等经 GCD 回到主线程后可见。
- (void)finishPreparation {
    _ready = YES;
    _state = QTRimeEngineStateReady;
    _teachingSession = _preparedProbe;
    _preparedProbe = 0;
    [self prepareRankingForSession:_teachingSession];
    QTStartupMarkNow(@"ready_at_ms");
}

- (BOOL)startWithSharedDirectory:(NSString *)sharedDirectory
                  userDirectory:(NSString *)userDirectory
                          error:(NSError **)error {
    if (_ready) return YES;
    if (_state == QTRimeEngineStatePreparing) {
        if (error) *error = [NSError errorWithDomain:@"QuietType" code:4
            userInfo:@{NSLocalizedDescriptionKey: @"The engine is already being prepared."}];
        return NO;
    }
    __block BOOL prepared = NO;
    __block NSError *failure;
    dispatch_sync(_prepareQueue, ^{
        NSError *inner;
        prepared = [self prepareNativeWithSharedDirectory:sharedDirectory userDirectory:userDirectory error:&inner];
        failure = inner;
    });
    if (!prepared) {
        _state = QTRimeEngineStateFailed;
        if (error) *error = failure;
        return NO;
    }
    [self finishPreparation];
    return YES;
}

- (void)prepareWithSharedDirectory:(NSString *)sharedDirectory
                     userDirectory:(NSString *)userDirectory
                        completion:(void (^)(BOOL, NSError *))completion {
    NSAssert(NSThread.isMainThread, @"Engine preparation is started from the main thread");
    if (_ready) { if (completion) completion(YES, nil); return; }
    if (_state == QTRimeEngineStatePreparing) return;
    _state = QTRimeEngineStatePreparing;
    NSUInteger token = ++_prepareToken;
    dispatch_block_t hook = QTPreparationTestHook;
    NSString *shared = [sharedDirectory copy], *user = [userDirectory copy];
    dispatch_async(_prepareQueue, ^{
        if (hook) hook();
        NSError *error;
        BOOL prepared = [self prepareNativeWithSharedDirectory:shared userDirectory:user error:&error];
        dispatch_async(dispatch_get_main_queue(), ^{
            // stop() 之后才到的旧结果：stop 已经等这次准备结束并 finalize 过了。
            if (token != self->_prepareToken) return;
            if (prepared) [self finishPreparation];
            else self.state = QTRimeEngineStateFailed;
            if (completion) completion(prepared, error);
            [NSNotificationCenter.defaultCenter postNotificationName:prepared ?
                QTRimeEngineDidBecomeReadyNotification : QTRimeEngineDidFailNotification object:self];
        });
    });
}

- (void)preloadSentenceModelInBackground {
    if (!_sharedDirectory.length) return;
    NSString *model = [_sharedDirectory stringByAppendingPathComponent:@"wanxiang-lts-zh-hans.gram"];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_BACKGROUND, 0), ^{
        uint64_t begin = mach_absolute_time();
        int fd = open(model.fileSystemRepresentation, O_RDONLY);
        if (fd < 0) return;
        size_t capacity = 1 << 20;
        char *buffer = malloc(capacity);
        while (buffer && read(fd, buffer, capacity) > 0) {}
        free(buffer);
        close(fd);
        QTStartupRecord(@"model_preload_ms", QTMachMilliseconds(mach_absolute_time() - begin));
    });
}

- (RimeSessionId)createNativeSession {
    if (!_ready) return 0;
    RimeSessionId session = _api->create_session();
    if (!session) return 0;
    if (!_api->select_schema(session, "quiet_pinyin")) {
        _api->destroy_session(session);
        return 0;
    }
    _api->set_option(session, "ascii_mode", False);
    _api->set_option(session, "full_shape", False);
    [self prepareRankingForSession:session];
    return session;
}

- (RimeSessionId)createSession {
    RimeSessionId session = [self createNativeSession];
    if (session) [_clientSessions addObject:@(session)];
    return session;
}

- (BOOL)isSession:(RimeSessionId)session generation:(uint64_t)generation {
    if (!_ready || !session || generation != _sessionGeneration ||
        ![_clientSessions containsObject:@(session)]) return NO;
    if (_api->find_session(session)) return YES;
    // Some isolated native diagnostics destroy directly through the Rime API.
    // Forget missing IDs without confusing a later global generation change.
    [_clientSessions removeObject:@(session)];
    return NO;
}

- (BOOL)destroySession:(RimeSessionId)session generation:(uint64_t)generation {
    if (![self isSession:session generation:generation]) return NO;
    [_clientSessions removeObject:@(session)];
    return _api->destroy_session(session);
}

// Every native all-session teardown goes through this boundary. Invalidate
// cached client ownership before librime can recycle an ID for a new client or
// the private teaching session; find_session alone cannot prove ownership.
- (void)invalidateAllSessions {
    ++_sessionGeneration;
    if (!_sessionGeneration) ++_sessionGeneration;
    [_clientSessions removeAllObjects];
    _teachingSession = 0;
    if (_initialized) _api->cleanup_all_sessions();
}

- (NSString *)schemeForSession:(RimeSessionId)session {
    char buffer[128] = {0};
    return _ready && session && _api->get_current_schema(session, buffer, sizeof(buffer)) ? @(buffer) : @"quiet_pinyin";
}
- (BOOL)selectScheme:(NSString *)scheme session:(RimeSessionId)session {
    if (!_ready || !session || ![scheme hasPrefix:@"quiet_"] ||
        [scheme rangeOfCharacterFromSet:[[NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyz_0123456789"] invertedSet]].location != NSNotFound) return NO;
    BOOL selected = _api->select_schema(session, scheme.UTF8String);
    if (selected) { _api->set_option(session, "ascii_mode", False); [self prepareRankingForSession:session]; }
    return selected;
}
- (QTSelectionMemory *)memoryForSession:(RimeSessionId)session {
    NSString *scheme = [self schemeForSession:session];
    if ([scheme isEqualToString:@"quiet_pinyin"]) return _selectionMemory;
    if (!_schemeMemories[scheme]) _schemeMemories[scheme] = [[QTSelectionMemory alloc] initWithPath:
        [_userDataDirectory stringByAppendingPathComponent:[NSString stringWithFormat:@"quiettype_choices_%@.json", scheme]]];
    return _schemeMemories[scheme];
}
- (void)prepareRankingForSession:(RimeSessionId)session {
    if (!_ready || !session || !_selectionMemory) return;
    QTSelectionMemory *memory = [self memoryForSession:session];
    NSString *revision = memory.revision;
    char previous[64] = {0};
    if (!_api->get_property(session, "quiet_recent_revision", previous, sizeof(previous)) || strcmp(previous, revision.UTF8String)) {
        _api->set_property(session, "quiet_recent_choices", memory.serializedChoices.UTF8String);
        // #94：学过的词的热度（quiet_core_zone 用），和最近选择同一个 revision。
        _api->set_property(session, "quiet_learned_heat", memory.serializedHeat.UTF8String);
        _api->set_property(session, "quiet_recent_revision", revision.UTF8String);
    }
    // #94：现在的时间（秒），quiet_learned_heat.lua 用它现算学过的词热不热。每次开始打字时更新。
    _api->set_property(session, "quiet_learned_now", [NSString stringWithFormat:@"%.1f", memory.now].UTF8String);
    // #57：纠错记忆只给 quiet_pinyin；暂停学习的方案（quiet_pinyin_paused）拿到空的。
    NSString *scheme = [self schemeForSession:session];
    BOOL corrections = [scheme isEqualToString:@"quiet_pinyin"] && _correctionMemory;
    NSString *correctionRevision = corrections ? [@"on:" stringByAppendingString:_correctionMemory.revision] : @"off";
    char previousCorrection[80] = {0};
    if (!_api->get_property(session, "quiet_corrections_revision", previousCorrection, sizeof(previousCorrection)) ||
        strcmp(previousCorrection, correctionRevision.UTF8String)) {
        _api->set_property(session, "quiet_learned_corrections", corrections ? _correctionMemory.serialized.UTF8String : "");
        _api->set_property(session, "quiet_corrections_revision", correctionRevision.UTF8String);
    }
    // #45：英文常用词交给 quiet_english_learned。变了才重新设。
    NSString *english = _englishMemory.revision ?: @"";
    char previousEnglish[64] = {0};
    if (!_api->get_property(session, "quiet_english_revision", previousEnglish, sizeof(previousEnglish)) || strcmp(previousEnglish, english.UTF8String)) {
        _api->set_property(session, "quiet_english_learned", (_englishMemory.serialized ?: @"").UTF8String);
        _api->set_property(session, "quiet_english_revision", english.UTF8String);
    }
}
- (QTEnglishMemory *)englishMemory { return NSThread.isMainThread ? _englishMemory : nil; }
- (BOOL)recordEnglishText:(NSString *)text input:(NSString *)input raw:(BOOL)raw {
    return _ready && NSThread.isMainThread && [_englishMemory recordWord:text input:input raw:raw];
}
- (void)clearEnglishStreakForInput:(NSString *)input {
    if (_ready && NSThread.isMainThread) [_englishMemory clearStreakForInput:input];
}
- (void)recordSelectedText:(NSString *)text input:(NSString *)input session:(RimeSessionId)session {
    [self recordSelectedText:text input:input pattern:nil session:session];
}
- (void)recordSelectedText:(NSString *)text input:(NSString *)input pattern:(NSString *)pattern session:(RimeSessionId)session {
    if (_ready && NSThread.isMainThread) [[self memoryForSession:session] recordText:text input:input pattern:pattern];
}

- (void)recordSelectedText:(NSString *)text input:(NSString *)input {
    // #94：分字 / 粘贴 / 相邻上屏学到的词（learnSegments）不进热度账本，照 #48 次数规则排。
    if (_ready && NSThread.isMainThread) [_selectionMemory recordText:text input:input pattern:nil heat:NO];
}

- (BOOL)recordCorrectedText:(NSString *)text input:(NSString *)input session:(RimeSessionId)session {
    if (!_ready || !NSThread.isMainThread || !_correctionMemory ||
        ![[self schemeForSession:session] isEqualToString:@"quiet_pinyin"]) return NO;
    return [_correctionMemory recordText:text input:input];
}

- (QTRecentSelectionUndo *)beginRecentSelectionForSession:(RimeSessionId)session generation:(uint64_t)generation {
    return [self beginRecentSelectionForSession:session generation:generation text:nil];
}
- (QTRecentSelectionUndo *)beginRecentSelectionForSession:(RimeSessionId)session generation:(uint64_t)generation text:(NSString *)text {
    if (!NSThread.isMainThread || ![self isSession:session generation:generation] ||
        ![[self schemeForSession:session] isEqualToString:@"quiet_pinyin"]) return nil;
    QTRecentSelectionUndo *undo = [QTRecentSelectionUndo new];
    undo.owner = self;
    undo.memory = _selectionMemory;
    undo.snapshot = [_selectionMemory snapshot];
    // #57：纠错记忆和最近选择同一个事务，撤销时一起放回。
    undo.correctionMemory = _correctionMemory;
    undo.correctionEntries = [_correctionMemory entriesSnapshot];
    undo.correctionBefore = _correctionMemory.revision;
    undo.session = session;
    undo.generation = generation;
    undo.committedText = text;
    undo.teachingSerial = _teachingSerial;
    return undo;
}

- (BOOL)finishRecentSelection:(QTRecentSelectionUndo *)undo {
    if (!NSThread.isMainThread || undo.owner != self || undo.finished || undo.consumed) return NO;
    undo.finished = YES;
    if (![self isSession:undo.session generation:undo.generation] || undo.memory != _selectionMemory ||
        undo.correctionMemory != _correctionMemory ||
        ![[self schemeForSession:undo.session] isEqualToString:@"quiet_pinyin"]) {
        undo.consumed = YES;
        return NO;
    }
    undo.afterRevision = undo.memory.revision;
    undo.correctionAfter = undo.correctionMemory.revision;
    BOOL choices = ![undo.afterRevision isEqualToString:undo.snapshot.revision];
    BOOL corrections = undo.correctionMemory && ![undo.correctionAfter isEqualToString:undo.correctionBefore];
    if (!choices && !corrections) {
        undo.consumed = YES;
        return NO;
    }
    return YES;
}

- (BOOL)undoRecentSelection:(QTRecentSelectionUndo *)undo session:(RimeSessionId)session generation:(uint64_t)generation {
    if (!NSThread.isMainThread || undo.owner != self || !undo.finished || undo.consumed) return NO;
    undo.consumed = YES; // A failed verification must not become a later retry.
    if (undo.session != session || undo.generation != generation ||
        ![self isSession:session generation:generation] || undo.memory != _selectionMemory ||
        undo.correctionMemory != _correctionMemory ||
        ![[self schemeForSession:session] isEqualToString:@"quiet_pinyin"]) return NO;
    const char *input = _api->get_input(session);
    if (input && *input) return NO;
    BOOL choices = ![undo.afterRevision isEqualToString:undo.snapshot.revision];
    BOOL corrections = undo.correctionMemory && ![undo.correctionAfter isEqualToString:undo.correctionBefore];
    // Any intervening write to either memory rejects the whole rollback.
    if (choices && ![undo.memory.revision isEqualToString:undo.afterRevision]) return NO;
    if (corrections && ![undo.correctionMemory.revision isEqualToString:undo.correctionAfter]) return NO;
    BOOL restored = YES;
    if (choices) restored = [undo.memory restoreSnapshot:undo.snapshot ifCurrentRevision:undo.afterRevision];
    if (restored && corrections)
        restored = [undo.correctionMemory restoreEntries:undo.correctionEntries ifCurrentRevision:undo.correctionAfter];
    [self prepareRankingForSession:session];
    return restored;
}

- (void)setNativeEntry:(NSString *)entry forRecentSelection:(QTRecentSelectionUndo *)undo {
    if (undo.owner == self && !undo.finished) undo.nativeEntry = entry.length ? entry : nil;
}
// #92 上屏后删掉 → 回滚这次学习。见头文件和 docs/技术评估/92-上屏后删掉回滚学习.md。
- (BOOL)rollbackRecentSelection:(QTRecentSelectionUndo *)undo session:(RimeSessionId)session
                     generation:(uint64_t)generation immediate:(BOOL)immediate {
    if (!NSThread.isMainThread || undo.owner != self || !undo.finished || undo.consumed) return NO;
    NSString *text = undo.committedText;
    // 私有教学会话和主会话共用一个 LevelDB：教学会话学过东西，librime 自己的事务就不是这次上屏的了。
    BOOL nativeClean = undo.teachingSerial == _teachingSerial;
    // 1. JSON（含全部校验：同一会话、组合为空、中间没有别的写入）。不通过就什么都不回滚。
    if (![self undoRecentSelection:undo session:session generation:generation]) return NO;
    // 2. 联想 / 个人词序词对（Lua 只认最后一次上屏、文字对得上才撤）。
    if (text.length) _api->set_property(session, "quiet_association_event", [@"undo\t" stringByAppendingString:text].UTF8String);
    // 3. librime 用户词库。
    if (immediate && nativeClean) {
        // librime 的 Memory：上屏开了一个事务，紧接着（3 秒内、中间没有别的键）的退格会放弃它，原样还原。
        _api->process_key(session, 0xff08, 0);
    } else if (undo.nativeEntry.length) {
        // 改词库要关掉所有会话、读一遍整个词库（几百毫秒），不在按键里做：记进待办，等用户停手。
        if (!_pendingNativeRollbacks) _pendingNativeRollbacks = [NSMutableArray array];
        [_pendingNativeRollbacks addObject:undo.nativeEntry];
        [self scheduleNativeRollbacks];
    }
    return YES;
}
- (void)noteUserActivity { _lastUserActivity = NSProcessInfo.processInfo.systemUptime; }
- (void)setNativeRollbackIdleDelay:(NSTimeInterval)delay {
    _nativeRollbackIdleDelay = delay;
    // 改了等待时间：作废已经排好的那一次，按新的时间重排。
    ++_nativeRollbackToken; _nativeRollbackScheduled = NO;
    [self scheduleNativeRollbacks];
}
- (NSUInteger)pendingNativeRollbackCount { return _pendingNativeRollbacks.count; }
- (void)scheduleNativeRollbacks {
    if (_nativeRollbackScheduled || !_pendingNativeRollbacks.count) return;
    _nativeRollbackScheduled = YES;
    NSTimeInterval idle = _nativeRollbackIdleDelay > 0 ? _nativeRollbackIdleDelay : 1.0;
    NSTimeInterval wait = MAX(0.05, idle - (NSProcessInfo.processInfo.systemUptime - _lastUserActivity));
    __weak QTRimeEngine *weakSelf = self;
    uint64_t token = _nativeRollbackToken;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(wait * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        QTRimeEngine *engine = weakSelf;
        if (!engine || engine->_nativeRollbackToken != token) return;
        engine->_nativeRollbackScheduled = NO;
        if (!engine->_ready || !engine->_pendingNativeRollbacks.count) return;
        NSTimeInterval since = NSProcessInfo.processInfo.systemUptime - engine->_lastUserActivity;
        if (since < (engine->_nativeRollbackIdleDelay > 0 ? engine->_nativeRollbackIdleDelay : 1.0)) {
            [engine scheduleNativeRollbacks]; // 用户还在打字：再等
            return;
        }
        NSError *error = nil;
        if ([engine flushNativeRollbacks:&error]) return;
        // 有窗口在打拼音（24）或引擎没就绪：过一会儿再试（和 #91 一样），10 分钟还不行就放弃。
        if ((error.code == 24 || error.code == 5 || error.code == 22) && ++engine->_nativeRollbackAttempts < 1200) {
            engine->_lastUserActivity = NSProcessInfo.processInfo.systemUptime - (engine->_nativeRollbackIdleDelay > 0 ? engine->_nativeRollbackIdleDelay : 1.0) + 0.5;
            [engine scheduleNativeRollbacks];
            return;
        }
        NSArray *dropped = [engine->_pendingNativeRollbacks copy];
        [engine->_pendingNativeRollbacks removeAllObjects]; engine->_nativeRollbackAttempts = 0;
        os_log(OS_LOG_DEFAULT, "quiettype #92 native rollback dropped: %lu entries code=%ld", (unsigned long)dropped.count, (long)error.code);
        if (engine.nativeRollbackObserver) engine.nativeRollbackObserver(dropped, nil, error);
    });
}
- (BOOL)flushNativeRollbacks:(NSError **)error {
    if (!_pendingNativeRollbacks.count) return YES;
    if (!_ready || !NSThread.isMainThread) {
        if (error) *error = [NSError errorWithDomain:@"QuietType.UserDictionary" code:22
            userInfo:@{NSLocalizedDescriptionKey:@"词库操作需要已就绪的主线程输入引擎。"}];
        return NO;
    }
    if (![self releaseSessionsForDictionaryAccess:error]) return NO;
    NSArray<NSString *> *entries = [_pendingNativeRollbacks copy];
    [_pendingNativeRollbacks removeAllObjects]; _nativeRollbackAttempts = 0;
    QTUserDictionary *manager = [[QTUserDictionary alloc] initWithAPI:_api userDirectory:_userDataDirectory];
    NSArray<NSNumber *> *results = nil; NSError *failure = nil;
    CFAbsoluteTime started = CFAbsoluteTimeGetCurrent();
    @try {
        results = [manager rollbackEntries:entries forSchema:@"quiet_pinyin" activeSessions:@[] error:&failure];
    } @finally {
        _teachingSession = 0;
    }
    os_log(OS_LOG_DEFAULT, "quiettype #92 native rollback: %lu entries, %.0f ms, ok=%d", (unsigned long)entries.count,
           (CFAbsoluteTimeGetCurrent() - started) * 1000, results != nil);
    if (self.nativeRollbackObserver) self.nativeRollbackObserver(entries, results, failure);
    if (!results && error) *error = failure;
    return results != nil;
}

- (BOOL)learnAdjacentText:(NSString *)firstText
                    input:(NSString *)firstInput
            followingText:(NSString *)secondText
           followingInput:(NSString *)secondInput {
    if (!firstText.length || !secondText.length || firstText.length + secondText.length > 8) return NO;
    // Historic two-part contract: an already-first pair still counts as
    // learned (it is a no-op for the user dictionary).
    QTSegmentLearning result = [self learnSegments:@[@[firstText, firstInput ?: @""], @[secondText, secondInput ?: @""]]
                                      recordRecent:YES skipIfRankedWithin:0];
    return result == QTSegmentLearningLearned;
}

- (QTSegmentLearning)learnSegments:(NSArray<NSArray<NSString *> *> *)segments recordRecent:(BOOL)recordRecent {
    return [self learnSegments:segments recordRecent:recordRecent skipIfRankedWithin:1];
}

// #41 / #37：把几段已经确认的中文（每段：文字 + 用户打的拼音）在私有教学会话里
// 按顺序选出来，让 Rime 自己提交、记进原生用户词库。rank > 0 时先看合起来的拼音
// 前 rank 个候选里是不是已经有这个词，有就不学（Rime 早就会）。
- (QTSegmentLearning)learnSegments:(NSArray<NSArray<NSString *> *> *)segments
                      recordRecent:(BOOL)recordRecent
                skipIfRankedWithin:(NSUInteger)rank {
    // A bounded local replay teaches the native user dictionary the exact
    // components selected by the user, including their actual dictionary codes.
    // The translation glossary is neither consulted nor modified here.
    if (!_ready || !NSThread.isMainThread || segments.count < 2 || segments.count > 6) return QTSegmentLearningFailed;
    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyz' "];
    NSCharacterSet *delimiters = [NSCharacterSet characterSetWithCharactersInString:@"' "];
    NSMutableArray<NSString *> *texts = [NSMutableArray array];
    NSMutableArray<NSString *> *inputs = [NSMutableArray array];
    NSUInteger characters = 0, letters = 0;
    for (NSArray<NSString *> *segment in segments) {
        if (![segment isKindOfClass:NSArray.class] || segment.count != 2) return QTSegmentLearningFailed;
        NSString *text = segment[0], *raw = segment[1];
        if (![text isKindOfClass:NSString.class] || ![raw isKindOfClass:NSString.class] ||
            !QTTrainingIsChinese(text) || [raw rangeOfCharacterFromSet:allowed.invertedSet].location != NSNotFound)
            return QTSegmentLearningFailed;
        NSString *trimmed = [raw stringByTrimmingCharactersInSet:delimiters];
        if (!trimmed.length) return QTSegmentLearningFailed;
        characters += text.length; letters += trimmed.length;
        [texts addObject:text]; [inputs addObject:trimmed];
    }
    if (characters > 8 || letters > 48) return QTSegmentLearningFailed;
    NSString *input = [inputs componentsJoinedByString:@"'"];
    NSString *expected = [texts componentsJoinedByString:@""];
    if (!_teachingSession) _teachingSession = [self createNativeSession];
    RimeSessionId teaching = _teachingSession;
    if (!teaching) return QTSegmentLearningFailed;
    QTResetTeachingSession(_api, teaching);
    [self prepareRankingForSession:teaching];
    QTSegmentLearning result = QTSegmentLearningFailed;
    do {
        if (!_api->set_input(teaching, input.UTF8String)) break;
        // This is the combined lookup/selection budget, not a hard wall-clock
        // cap on the whole helper. Native calls cannot be preempted; set_input
        // and cleanup have their own cost. Session/model setup is done above
        // during startup, never in this latency-sensitive callback.
        NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + (segments.count > 2 ? 0.06 : 0.04);
        if (rank) {
            RimeCandidateListIterator iterator = {0};
            BOOL known = NO;
            if (_api->candidate_list_begin(teaching, &iterator)) {
                for (NSUInteger count = 0; count < rank && _api->candidate_list_next(&iterator); ++count)
                    if (iterator.candidate.text && strcmp(iterator.candidate.text, expected.UTF8String) == 0) { known = YES; break; }
                _api->candidate_list_end(&iterator);
            }
            if (known) { result = QTSegmentLearningAlreadyKnown; break; }
        }
        BOOL failed = NO;
        ++_teachingSerial; // #92：从这里起教学会话可能写了 librime 用户词库
        for (NSUInteger index = 0; index < texts.count; ++index) {
            size_t chosen = QTTrainingCandidateIndex(_api, teaching, texts[index], deadline);
            if (chosen == SIZE_MAX || NSProcessInfo.processInfo.systemUptime >= deadline ||
                !_api->select_candidate(teaching, chosen)) { failed = YES; break; }
            if (index + 1 == texts.count) break;
            // Each earlier component must remain inside the full composition. If
            // it consumed everything, it cannot teach the requested phrase.
            RIME_STRUCT(RimeCommit, premature);
            if (_api->get_commit(teaching, &premature)) {
                _api->free_commit(&premature);
                failed = YES; break;
            }
        }
        if (failed) break;
        RIME_STRUCT(RimeCommit, commit);
        if (_api->get_commit(teaching, &commit)) {
            if (commit.text && strcmp(commit.text, expected.UTF8String) == 0) result = QTSegmentLearningLearned;
            _api->free_commit(&commit);
        }
    } while (NO);
    QTResetTeachingSession(_api, teaching);
    if (result == QTSegmentLearningLearned && recordRecent) [self recordSelectedText:expected input:input];
    return result;
}

// A menu belongs to one controller, but another client's composition may
// still be pending. Never silently discard it to unlock the native DB.
- (BOOL)releaseSessionsForDictionaryAccess:(NSError **)error {
    for (NSNumber *identifier in _clientSessions.allObjects) {
        RimeSessionId session = identifier.unsignedLongLongValue;
        if (!_api->find_session(session)) {
            [_clientSessions removeObject:identifier];
            continue;
        }
        const char *input = _api->get_input(session);
        if (input && *input) {
            if (error) *error = [NSError errorWithDomain:@"QuietType.UserDictionary" code:24
                userInfo:@{NSLocalizedDescriptionKey:@"其他输入窗口仍有未完成的拼音；请先选词或取消组合，再操作词库。"}];
            return NO;
        }
    }
    [self invalidateAllSessions];
    return YES;
}
- (NSInteger)performDictionaryOperation:(NSString *)operation URL:(NSURL *)url backupURL:(NSURL *)backupURL error:(NSError **)error {
    if (!_ready || !NSThread.isMainThread) {
        if (error) *error = [NSError errorWithDomain:@"QuietType.UserDictionary" code:22
            userInfo:@{NSLocalizedDescriptionKey:@"词库操作需要已就绪的主线程输入引擎。"}];
        return -1;
    }
    if (![@[@"export", @"backup", @"merge", @"recount"] containsObject:operation]) {
        if (error) *error = [NSError errorWithDomain:@"QuietType.UserDictionary" code:23
            userInfo:@{NSLocalizedDescriptionKey:@"不支持的词库操作。"}];
        return -1;
    }
    if (![self releaseSessionsForDictionaryAccess:error]) return -1;
    QTUserDictionary *manager = [[QTUserDictionary alloc] initWithAPI:_api userDirectory:_userDataDirectory];
    NSInteger result = -1;
    @try {
        if ([operation isEqualToString:@"export"]) result = [manager exportSchema:@"quiet_pinyin" toURL:url activeSessions:@[] error:error];
        else if ([operation isEqualToString:@"backup"]) result = [manager backupSchema:@"quiet_pinyin" toURL:url activeSessions:@[] error:error] ? 0 : -1;
        else if ([operation isEqualToString:@"merge"]) result = [manager mergeSchema:@"quiet_pinyin" fromURL:url backupURL:backupURL activeSessions:@[] error:error];
        // #91 改次数（可以改小）；调用方先用 backup 做完整备份。
        else if ([operation isEqualToString:@"recount"]) result = [manager setCountsForSchema:@"quiet_pinyin" fromURL:url activeSessions:@[] error:error];
    } @finally {
        // 教学会话用到时再建（建一次约 45 毫秒）：分批导入词库时每批都会走到这里，别每批都卡一下。
        _teachingSession = 0;
    }
    return result;
}
- (void)forgetRecentText:(NSString *)text input:(NSString *)input {
    [_selectionMemory removeText:text input:input];
    [_englishMemory removeWord:text];
}

- (void)stop {
    _ready = NO;
    ++_prepareToken;
    // 后台准备还没结束时先等它做完，不能边初始化边 finalize。
    dispatch_sync(_prepareQueue, ^{});
    _state = QTRimeEngineStateIdle;
    _preparedProbe = 0;
    if (_initialized) {
        [self invalidateAllSessions];
        _api->finalize();
        _initialized = NO;
    }
    _selectionMemory = nil;
    _englishMemory = nil;
    _schemeMemories = nil;
}
@end

static BOOL QTTypeASCII(RimeApi *api, RimeSessionId session, const char *input) {
    for (const unsigned char *c = (const unsigned char *)input; *c; ++c) {
        if (!api->process_key(session, *c, 0)) return NO;
    }
    return YES;
}

static NSString *QTTakeCommit(RimeApi *api, RimeSessionId session) {
    RIME_STRUCT(RimeCommit, commit);
    if (!api->get_commit(session, &commit)) return @"";
    NSString *text = commit.text ? [NSString stringWithUTF8String:commit.text] : @"";
    api->free_commit(&commit);
    return text ?: @"";
}

static NSString *QTFirstCandidate(RimeApi *api, RimeSessionId session) {
    RIME_STRUCT(RimeContext, context);
    if (!api->get_context(session, &context)) return @"";
    NSString *text = context.menu.num_candidates && context.menu.candidates[0].text
        ? [NSString stringWithUTF8String:context.menu.candidates[0].text] : @"";
    api->free_context(&context);
    return text ?: @"";
}

static BOOL QTSelectTextCandidate(RimeApi *api, RimeSessionId session, NSString *text) {
    RimeCandidateListIterator iterator = {0};
    size_t selected = SIZE_MAX;
    if (api->candidate_list_begin(session, &iterator)) {
        while (api->candidate_list_next(&iterator)) {
            if (iterator.candidate.text &&
                strcmp(iterator.candidate.text, text.UTF8String) == 0) {
                selected = iterator.index;
                break;
            }
        }
        api->candidate_list_end(&iterator);
    }
    return selected != SIZE_MAX && api->select_candidate(session, selected);
}

int QTRunEngineSelfTest(NSString *sharedDirectory, NSString *userDirectory) {
    QTRimeEngine *engine = QTRimeEngine.sharedEngine;
    NSError *error;
    if (![engine startWithSharedDirectory:sharedDirectory userDirectory:userDirectory error:&error]) {
        fprintf(stderr, "Ztype self-test: %s\n", error.localizedDescription.UTF8String);
        return 1;
    }
    RimeApi *api = engine.api;
    RimeSessionId session = [engine createSession];
    BOOL passed = session != 0;
    passed &= QTTypeASCII(api, session, "nihao");
    RIME_STRUCT(RimeContext, context);
    BOOL hasContext = api->get_context(session, &context);
    passed &= hasContext && context.menu.num_candidates > 0;
    NSMutableArray *candidates = [NSMutableArray array];
    if (hasContext) {
        for (int i = 0; i < context.menu.num_candidates; ++i)
            [candidates addObject:[NSString stringWithUTF8String:context.menu.candidates[i].text] ?: @""];
        api->free_context(&context);
    }
    passed &= [candidates containsObject:@"你好"];
    api->process_key(session, ' ', 0);
    NSString *commit = QTTakeCommit(api, session);
    passed &= [commit isEqualToString:@"你好"];

    // Page navigation and numeric selection use the same key path as the IMK UI.
    passed &= QTTypeASCII(api, session, "shi");
    api->process_key(session, 0xff56, 0); // Page_Down
    RIME_STRUCT(RimeContext, page);
    BOOL hasPage = api->get_context(session, &page);
    BOOL paging = hasPage && page.menu.page_no > 0 && page.menu.num_candidates > 1;
    NSString *second = paging ? [NSString stringWithUTF8String:page.menu.candidates[1].text] : @"";
    if (hasPage) api->free_context(&page);
    api->process_key(session, '2', 0);
    NSString *numericCommit = QTTakeCommit(api, session);
    passed &= paging && second.length && [numericCommit isEqualToString:second];

    passed &= QTTypeASCII(api, session, "ni");
    api->process_key(session, 0xff08, 0); // BackSpace
    const char *remaining = api->get_input(session);
    BOOL backspace = remaining && strcmp(remaining, "n") == 0;
    api->process_key(session, 0xff1b, 0); // Escape
    const char *afterEscape = api->get_input(session);
    BOOL escape = !afterEscape || !*afterEscape;
    passed &= backspace && escape;

    passed &= QTTypeASCII(api, session, "fupan");
    RIME_STRUCT(RimeContext, fupan);
    BOOL hasFupan = api->get_context(session, &fupan);
    NSString *fupanFirst = hasFupan && fupan.menu.num_candidates
        ? [NSString stringWithUTF8String:fupan.menu.candidates[0].text] : @"";
    if (hasFupan) api->free_context(&fupan);
    NSString *fupanGloss = [QTGlossary.sharedGlossary glossForText:fupanFirst] ?: @"";
    passed &= [fupanFirst isEqualToString:@"复盘"] && [fupanGloss containsString:@"retrospective"];
    api->process_key(session, ' ', 0);
    NSString *fupanCommit = QTTakeCommit(api, session);
    passed &= [fupanCommit isEqualToString:@"复盘"];

    // Exercise shipped resources through the same prebuilt/staging directories
    // and maintenance mode as the IMK host, rather than a separate forced build.
    NSMutableDictionary *modernWords = [NSMutableDictionary dictionary];
    for (NSArray<NSString *> *test in @[@[@"weixin", @"微信", @"WeChat"],
                                          @[@"weibo", @"微博", @"Weibo; microblog"]]) {
        api->clear_composition(session);
        BOOL typed = QTTypeASCII(api, session, test[0].UTF8String);
        NSString *first = QTFirstCandidate(api, session);
        NSString *gloss = [QTGlossary.sharedGlossary glossForText:first] ?: @"";
        api->process_key(session, ' ', 0);
        NSString *committed = QTTakeCommit(api, session);
        BOOL valid = typed && [first isEqualToString:test[1]] &&
            [gloss isEqualToString:test[2]] && [committed isEqualToString:test[1]];
        passed &= valid;
        modernWords[test[0]] = @{@"first": first, @"gloss": gloss,
            @"commit": committed, @"passed": @(valid)};
    }

    // Selecting only the first syllable must retain the rest of the composition;
    // no text should commit until the user also chooses the second syllable.
    api->clear_composition(session);
    BOOL segmented = QTTypeASCII(api, session, "weibo") &&
        QTSelectTextCandidate(api, session, @"微");
    NSString *partialCommit = QTTakeCommit(api, session);
    segmented &= partialCommit.length == 0;
    segmented &= QTSelectTextCandidate(api, session, @"博");
    NSString *segmentedCommit = QTTakeCommit(api, session);
    segmented &= [segmentedCommit isEqualToString:@"微博"];
    passed &= segmented;
    api->destroy_session(session);
    [engine stop];
    NSDictionary *result = @{@"passed": @(passed), @"nihao_candidates": candidates,
        @"space_commit": commit, @"page_and_numeric_selection": @(paging && [numericCommit isEqualToString:second]),
        @"backspace": @(backspace), @"escape": @(escape), @"user_directory": userDirectory,
        @"fupan_candidate": fupanFirst, @"fupan_gloss": fupanGloss, @"fupan_commit": fupanCommit,
        @"modern_words": modernWords,
        @"partial_candidate_selection": @{@"passed": @(segmented),
            @"commit_after_first_syllable": partialCommit, @"complete_commit": segmentedCommit},
        @"english_glossary_entries": @(QTGlossary.sharedGlossary.entryCount),
        @"startup_ms": QTStartupSnapshot()};
    NSData *json = [NSJSONSerialization dataWithJSONObject:result options:NSJSONWritingPrettyPrinted error:NULL];
    fwrite(json.bytes, 1, json.length, stdout);
    fputc('\n', stdout);
    return passed ? 0 : 1;
}
