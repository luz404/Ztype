#import "QTPreferences.h"
#import <Security/Security.h>
#import <CoreFoundation/CoreFoundation.h>
#import <errno.h>
#import <fcntl.h>
#import <math.h>
#import <sys/stat.h>
#import <unistd.h>

NSNotificationName const QTPreferencesDidChangeNotification = @"QTPreferencesDidChangeNotification";
NSErrorDomain const QTPreferencesErrorDomain = @"QuietType.Preferences";
NSString *const QTPreferenceInputScheme = @"inputScheme";
NSString *const QTPreferenceTheme = @"theme";
NSString *const QTPreferenceCandidateRules = @"candidateRules";
NSString *const QTPreferencePageMinusEqual = @"pageMinusEqual";
NSString *const QTPreferencePageBrackets = @"pageBrackets";
NSString *const QTPreferencePageCommaPeriod = @"pageCommaPeriod";
NSString *const QTPreferencePageTab = @"pageTab";
NSString *const QTPreferencePairSymbols = @"pairSymbols";
NSString *const QTPreferenceASCIIBetweenDigits = @"aSCIIBetweenDigits";
NSString *const QTPreferenceSpaceChineseEnglish = @"spaceChineseEnglish";
NSString *const QTPreferenceSpaceChineseNumber = @"spaceChineseNumber";
NSString *const QTPreferenceContinueList = @"continueList";
NSString *const QTPreferenceSlashEnumeration = @"slashEnumeration";
NSString *const QTPreferenceFuzzyRetroflex = @"fuzzyRetroflex";
NSString *const QTPreferenceFuzzyNL = @"fuzzyNL";
NSString *const QTPreferenceFuzzyNasals = @"fuzzyNasals";
NSString *const QTPreferenceFuzzyFH = @"fuzzyFH";
NSString *const QTPreferenceFuzzyRL = @"fuzzyRL";
NSString *const QTPreferenceFuzzyHuangWang = @"fuzzyHuangWang";
NSString *const QTPreferenceTaxonomyTerms = @"taxonomyTerms";
NSString *const QTPreferenceEmojiCandidates = @"emojiCandidates";
NSString *const QTPreferenceNeuralRerank = @"neuralRerank";
NSString *const QTPreferenceLearningEnabled = @"learningEnabled";
NSString *const QTPreferencePasteLearningEnabled = @"pasteLearningEnabled";
NSString *const QTPreferenceAssociationEnabled = @"associationEnabled";
NSString *const QTPreferenceClipboardHistoryEnabled = @"clipboardHistoryEnabled";
NSString *const QTPreferenceShiftToggleEnabled = @"shiftToggleEnabled";
NSString *const QTPreferenceShowEnglishGlosses = @"showEnglishGlosses";
NSString *const QTPreferenceCandidateFontSize = @"candidateFontSize";
NSString *const QTPreferenceASCIIPunctuation = @"asciiPunctuation";
NSString *const QTPreferenceFullWidth = @"fullWidth";
NSString *const QTPreferenceTraditionalChinese = @"traditionalChinese";
NSString *const QTPreferenceSemicolonQuoteSelection = @"semicolonQuoteSelection";
NSString *const QTPreferenceCommandTapSelection = @"commandTapSelection";
NSString *const QTPreferenceEnglishApplicationBundleIDs = @"englishApplicationBundleIDs";
NSString *const QTPreferenceCustomPhrases = @"customPhrases";
NSString *const QTPreferenceAIBaseURL = @"aiBaseURL";
NSString *const QTPreferenceAIModel = @"aiModel";
NSString *const QTPreferenceSystemSpeechEnabled = @"systemSpeechEnabled";
NSString *const QTPreferenceVoiceHotkey = @"voiceHotkey";
NSString *const QTPreferenceVoiceLexiconCorrection = @"voiceLexiconCorrection";

static NSString *const QTKeychainService = @"org.quiettype.inputmethod.ai";
static const NSUInteger QTMaximumPreferenceBytes = 5 * 1024 * 1024;

static NSError *QTPreferenceError(NSInteger code, NSString *message) {
    return [NSError errorWithDomain:QTPreferencesErrorDomain code:code
                          userInfo:@{NSLocalizedDescriptionKey: message}];
}

static NSDictionary<NSString *, id> *QTPreferenceDefaults(void) {
    return @{
        @"schemaVersion": @1,
        QTPreferenceInputScheme: @"quiet_pinyin",
        QTPreferenceTheme: @"system",
        QTPreferenceCandidateRules: @[],
        QTPreferencePageMinusEqual: @YES,
        QTPreferencePageBrackets: @YES,
        QTPreferencePageCommaPeriod: @NO,
        QTPreferencePageTab: @NO,
        QTPreferencePairSymbols: @NO,
        QTPreferenceASCIIBetweenDigits: @YES,
        QTPreferenceSpaceChineseEnglish: @NO,
        QTPreferenceSpaceChineseNumber: @NO,
        QTPreferenceContinueList: @NO,
        QTPreferenceSlashEnumeration: @NO,
        QTPreferenceFuzzyRetroflex: @YES,
        QTPreferenceFuzzyNL: @YES,
        QTPreferenceFuzzyNasals: @YES,
        QTPreferenceFuzzyFH: @NO,
        QTPreferenceFuzzyRL: @NO,
        QTPreferenceFuzzyHuangWang: @NO,
        QTPreferenceTaxonomyTerms: @NO,
        QTPreferenceEmojiCandidates: @YES,
        // #59：默认开（评测数字见 docs/技术评估/59-本地神经重排.md）。
        QTPreferenceNeuralRerank: @YES,
        QTPreferenceLearningEnabled: @YES,
        QTPreferencePasteLearningEnabled: @YES,
        QTPreferenceAssociationEnabled: @NO,
        QTPreferenceClipboardHistoryEnabled: @NO,
        QTPreferenceShiftToggleEnabled: @YES,
        QTPreferenceShowEnglishGlosses: @YES,
        QTPreferenceCandidateFontSize: @15,
        QTPreferenceASCIIPunctuation: @NO,
        QTPreferenceFullWidth: @NO,
        QTPreferenceTraditionalChinese: @NO,
        QTPreferenceSemicolonQuoteSelection: @NO,
        QTPreferenceCommandTapSelection: @NO,
        QTPreferenceEnglishApplicationBundleIDs: @[],
        QTPreferenceCustomPhrases: @[],
        QTPreferenceAIBaseURL: @"",
        QTPreferenceAIModel: @"",
        QTPreferenceSystemSpeechEnabled: @NO,
        QTPreferenceVoiceHotkey: @"fn",
        QTPreferenceVoiceLexiconCorrection: @YES
    };
}

static BOOL QTIsBoolean(id value) {
    return [value isKindOfClass:NSNumber.class] && CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID();
}

static BOOL QTIsInteger(id value, NSInteger minimum, NSInteger maximum) {
    if (![value isKindOfClass:NSNumber.class] || QTIsBoolean(value)) return NO;
    double number = [value doubleValue];
    return isfinite(number) && floor(number) == number && number >= minimum && number <= maximum;
}

static BOOL QTIsSingleLine(NSString *value) {
    return [value rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location == NSNotFound &&
        [value rangeOfCharacterFromSet:NSCharacterSet.newlineCharacterSet].location == NSNotFound;
}

static NSDictionary *QTValidatePreferences(NSDictionary *input, NSError **error) {
    NSDictionary *defaults = QTPreferenceDefaults();
    for (id key in input) {
        if (![key isKindOfClass:NSString.class] || !defaults[key]) {
            if (error) *error = QTPreferenceError(1, @"偏好中存在不支持的字段。");
            return nil;
        }
    }
    NSMutableDictionary *result = [defaults mutableCopy];
    [result addEntriesFromDictionary:input];
    if (!QTIsInteger(result[@"schemaVersion"], 1, 1)) {
        if (error) *error = QTPreferenceError(1, @"不支持这个偏好文件版本。");
        return nil;
    }
    NSArray *booleanKeys = @[QTPreferencePairSymbols, QTPreferenceASCIIBetweenDigits, QTPreferenceSpaceChineseEnglish, QTPreferenceSpaceChineseNumber, QTPreferenceContinueList, QTPreferenceSlashEnumeration, QTPreferenceFuzzyRetroflex, QTPreferenceFuzzyNL, QTPreferenceFuzzyNasals, QTPreferenceFuzzyFH, QTPreferenceFuzzyRL, QTPreferenceFuzzyHuangWang, QTPreferenceTaxonomyTerms, QTPreferenceEmojiCandidates, QTPreferenceNeuralRerank, QTPreferenceLearningEnabled, QTPreferencePasteLearningEnabled, QTPreferenceAssociationEnabled, QTPreferenceClipboardHistoryEnabled, QTPreferencePageMinusEqual, QTPreferencePageBrackets, QTPreferencePageCommaPeriod, QTPreferencePageTab, QTPreferenceShiftToggleEnabled, QTPreferenceShowEnglishGlosses,
        QTPreferenceASCIIPunctuation, QTPreferenceFullWidth, QTPreferenceTraditionalChinese,
        QTPreferenceSemicolonQuoteSelection, QTPreferenceCommandTapSelection, QTPreferenceSystemSpeechEnabled, QTPreferenceVoiceLexiconCorrection];
    for (NSString *key in booleanKeys) {
        if (!QTIsBoolean(result[key])) {
            if (error) *error = QTPreferenceError(1, [NSString stringWithFormat:@"%@ 必须为开或关。", key]);
            return nil;
        }
    }
    if (!QTIsInteger(result[QTPreferenceCandidateFontSize], 11, 22)) {
        if (error) *error = QTPreferenceError(1, @"候选字号必须是 11 至 22 的整数。");
        return nil;
    }

    NSSet *schemes = [NSSet setWithObject:@"quiet_pinyin"];
    if (![schemes containsObject:result[QTPreferenceInputScheme]] ||
        ![@[@"system", @"light", @"dark"] containsObject:result[QTPreferenceTheme]]) {
        if (error) *error = QTPreferenceError(1, @"输入方案或主题无效。"); return nil;
    }
    if (![@[@"fn", @"rightOption", @"rightCommand", @"rightControl", @"off"] containsObject:result[QTPreferenceVoiceHotkey]]) {
        if (error) *error = QTPreferenceError(1, @"语音输入快捷键无效。"); return nil;
    }
    id rules = result[QTPreferenceCandidateRules];
    if (![rules isKindOfClass:NSArray.class] || [rules count] > 2000) {
        if (error) *error = QTPreferenceError(1, @"候选规则最多 2000 条。"); return nil;
    }
    NSMutableSet *pairs = [NSMutableSet set]; NSMutableArray *validatedRules = [NSMutableArray array];
    NSCharacterSet *spellingCharacters = [NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyz;' "];
    for (id rule in rules) {
        BOOL valid = [rule isKindOfClass:NSDictionary.class] && [rule count] == 4 &&
            [schemes containsObject:rule[@"scheme"]] &&
            [rule[@"input"] isKindOfClass:NSString.class] && [rule[@"input"] length] > 0 && [rule[@"input"] length] <= 64 &&
            [rule[@"input"] rangeOfCharacterFromSet:spellingCharacters.invertedSet].location == NSNotFound &&
            [rule[@"text"] isKindOfClass:NSString.class] && [rule[@"text"] length] > 0 && [rule[@"text"] length] <= 128 && QTIsSingleLine(rule[@"text"]) &&
            [@[@"pin", @"hide"] containsObject:rule[@"action"]];
        if (!valid) { if (error) *error = QTPreferenceError(1, @"候选规则格式无效。"); return nil; }
        NSArray *pair = @[rule[@"scheme"], rule[@"input"], rule[@"text"]];
        if ([pairs containsObject:pair]) { if (error) *error = QTPreferenceError(1, @"候选规则重复。"); return nil; }
        [pairs addObject:pair]; [validatedRules addObject:[rule copy]];
    }
    result[QTPreferenceCandidateRules] = [validatedRules copy];

    id applicationInput = result[QTPreferenceEnglishApplicationBundleIDs];
    if (![applicationInput isKindOfClass:NSArray.class] || [applicationInput count] > 256) {
        if (error) *error = QTPreferenceError(1, @"默认英文应用列表最多包含 256 个 Bundle ID。");
        return nil;
    }
    NSCharacterSet *bundleCharacters = [NSCharacterSet characterSetWithCharactersInString:
        @"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-"];
    NSMutableOrderedSet *applications = [NSMutableOrderedSet orderedSet];
    for (id entry in applicationInput) {
        if (![entry isKindOfClass:NSString.class] || ![entry length] || [entry length] > 255 ||
            [entry rangeOfCharacterFromSet:bundleCharacters.invertedSet].location != NSNotFound) {
            if (error) *error = QTPreferenceError(1, @"应用 Bundle ID 只能包含字母、数字、点和短横线，长度为 1 至 255。");
            return nil;
        }
        [applications addObject:[entry copy]];
    }
    result[QTPreferenceEnglishApplicationBundleIDs] = [applications.array copy];

    id phraseInput = result[QTPreferenceCustomPhrases];
    if (![phraseInput isKindOfClass:NSArray.class] || [phraseInput count] > 10000) {
        if (error) *error = QTPreferenceError(1, @"自定义短语最多保存 10000 条。");
        return nil;
    }
    NSCharacterSet *codeCharacters = [NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyz0123456789"];
    NSMutableArray *phrases = [NSMutableArray array];
    NSMutableSet *phrasePairs = [NSMutableSet set];
    NSUInteger row = 0;
    for (id entry in phraseInput) {
        ++row;
        BOOL valid = [entry isKindOfClass:NSDictionary.class] && [entry count] == 3;
        id code = valid ? entry[@"code"] : nil;
        id phrase = valid ? entry[@"text"] : nil;
        id priority = valid ? entry[@"priority"] : nil;
        valid = valid && [code isKindOfClass:NSString.class] && [code length] > 0 && [code length] <= 32 &&
            [code rangeOfCharacterFromSet:codeCharacters.invertedSet].location == NSNotFound &&
            [phrase isKindOfClass:NSString.class] && [phrase length] > 0 && [phrase length] <= 128 &&
            QTIsSingleLine(phrase) && QTIsInteger(priority, 0, 1000000);
        if (!valid) {
            if (error) *error = QTPreferenceError(1, [NSString stringWithFormat:
                @"第 %lu 条短语无效：编码需为 1 至 32 位小写字母或数字，内容为 1 至 128 字且不含换行，优先级为 0 至 1000000 的整数。", (unsigned long)row]);
            return nil;
        }
        NSArray *pair = @[code, phrase];
        if ([phrasePairs containsObject:pair]) {
            if (error) *error = QTPreferenceError(1, [NSString stringWithFormat:@"第 %lu 条短语的编码和内容与前面重复。", (unsigned long)row]);
            return nil;
        }
        [phrasePairs addObject:pair];
        [phrases addObject:@{@"code": [code copy], @"text": [phrase copy], @"priority": @([priority integerValue])}];
    }
    result[QTPreferenceCustomPhrases] = [phrases copy];

    id baseURL = result[QTPreferenceAIBaseURL];
    id model = result[QTPreferenceAIModel];
    if (![baseURL isKindOfClass:NSString.class] || [baseURL length] > 2048 || !QTIsSingleLine(baseURL) ||
        ![model isKindOfClass:NSString.class] || [model length] > 128 || !QTIsSingleLine(model)) {
        if (error) *error = QTPreferenceError(1, @"AI 地址或模型名称的类型、长度或字符无效。");
        return nil;
    }
    baseURL = [baseURL stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    model = [model stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if ([baseURL length]) {
        NSURLComponents *url = [NSURLComponents componentsWithString:baseURL];
        NSString *scheme = url.scheme.lowercaseString;
        NSString *host = url.host.lowercaseString;
        BOOL localhost = [@[@"localhost", @"127.0.0.1", @"::1", @"[::1]"] containsObject:host ?: @""];
        BOOL valid = url.URL != nil && host.length && ([scheme isEqualToString:@"https"] ||
            ([scheme isEqualToString:@"http"] && localhost)) && !url.user && !url.password && !url.query && !url.fragment;
        if (!valid) {
            if (error) *error = QTPreferenceError(1, @"AI 地址需为 HTTPS；仅本机服务允许 HTTP。地址中不能包含账号、密码、查询参数或片段。");
            return nil;
        }
    }
    result[QTPreferenceAIBaseURL] = [baseURL copy];
    result[QTPreferenceAIModel] = [model copy];
    return [result copy];
}

static QTPreferences *QTSharedPreferences;
@implementation QTPreferences {
    NSDictionary<NSString *, id> *_values;
    NSString *_keychainAccount;
}

+ (QTPreferences *)sharedPreferences {
    @synchronized(self) {
        if (!QTSharedPreferences) QTSharedPreferences = [[self alloc] init];
        return QTSharedPreferences;
    }
}
+ (void)setSharedPreferences:(QTPreferences *)preferences {
    NSParameterAssert(preferences);
    @synchronized(self) { QTSharedPreferences = preferences; }
}

- (instancetype)init {
    NSString *support = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject;
    return [self initWithDirectory:[support stringByAppendingPathComponent:@"QuietType"] error:NULL];
}

- (instancetype)initWithDirectory:(NSString *)directory error:(NSError **)error {
    return [self initWithDirectory:directory keychainAccount:@"default" error:error];
}

- (instancetype)initWithDirectory:(NSString *)directory keychainAccount:(NSString *)account error:(NSError **)error {
    self = [super init];
    if (!self) return nil;
    _directory = [directory copy];
    _filePath = [_directory stringByAppendingPathComponent:@"preferences.json"];
    _keychainAccount = account.length ? [account copy] : @"default";
    _values = QTPreferenceDefaults();
    NSError *readError;
    NSDictionary *attributes = [NSFileManager.defaultManager attributesOfItemAtPath:_filePath error:&readError];
    if (!attributes) {
        if (readError.code == NSFileReadNoSuchFileError || readError.code == NSFileNoSuchFileError) return self;
        _loadError = QTPreferenceError(2, @"无法读取本地偏好，暂时使用默认设置。");
    } else if ([attributes fileSize] > QTMaximumPreferenceBytes) {
        _loadError = QTPreferenceError(2, @"偏好文件超过 5 MB，暂时使用默认设置。");
    } else {
        NSData *data = [NSData dataWithContentsOfFile:_filePath options:0 error:&readError];
        id parsed = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:&readError] : nil;
        if (![parsed isKindOfClass:NSDictionary.class]) {
            _loadError = QTPreferenceError(2, @"偏好文件格式无效，暂时使用默认设置。");
        } else {
            NSError *validationError;
            NSDictionary *validated = QTValidatePreferences(parsed, &validationError);
            if (validated) _values = validated;
            else _loadError = validationError;
        }
    }
    if (error && _loadError) *error = _loadError;
    return self;
}

- (NSString *)inputScheme { return self.snapshot[QTPreferenceInputScheme]; }
- (NSString *)theme { return self.snapshot[QTPreferenceTheme]; }
- (NSArray *)candidateRules { return self.snapshot[QTPreferenceCandidateRules]; }
- (BOOL)pageMinusEqual { return [self.snapshot[QTPreferencePageMinusEqual] boolValue]; }
- (BOOL)pageBrackets { return [self.snapshot[QTPreferencePageBrackets] boolValue]; }
- (BOOL)pageCommaPeriod { return [self.snapshot[QTPreferencePageCommaPeriod] boolValue]; }
- (BOOL)pageTab { return [self.snapshot[QTPreferencePageTab] boolValue]; }
- (NSDictionary<NSString *, id> *)snapshot { @synchronized(self) { return [_values copy]; } }
- (id)valueForPreference:(NSString *)key { @synchronized(self) { return _values[key]; } }
- (BOOL)shiftToggleEnabled { return [[self valueForPreference:QTPreferenceShiftToggleEnabled] boolValue]; }
- (BOOL)showEnglishGlosses { return [[self valueForPreference:QTPreferenceShowEnglishGlosses] boolValue]; }
- (NSInteger)candidateFontSize { return [[self valueForPreference:QTPreferenceCandidateFontSize] integerValue]; }
- (BOOL)asciiPunctuation { return [[self valueForPreference:QTPreferenceASCIIPunctuation] boolValue]; }
- (BOOL)fullWidth { return [[self valueForPreference:QTPreferenceFullWidth] boolValue]; }
- (BOOL)traditionalChinese { return [[self valueForPreference:QTPreferenceTraditionalChinese] boolValue]; }
- (BOOL)semicolonQuoteSelection { return [[self valueForPreference:QTPreferenceSemicolonQuoteSelection] boolValue]; }
- (BOOL)commandTapSelection { return [[self valueForPreference:QTPreferenceCommandTapSelection] boolValue]; }
- (NSArray<NSString *> *)englishApplicationBundleIDs { return [self valueForPreference:QTPreferenceEnglishApplicationBundleIDs]; }
- (NSArray<NSDictionary<NSString *, id> *> *)customPhrases { return [self valueForPreference:QTPreferenceCustomPhrases]; }
- (NSString *)aiBaseURL { return [self valueForPreference:QTPreferenceAIBaseURL]; }
- (NSString *)aiModel { return [self valueForPreference:QTPreferenceAIModel]; }
- (BOOL)systemSpeechEnabled { return [[self valueForPreference:QTPreferenceSystemSpeechEnabled] boolValue]; }
- (NSString *)voiceHotkey { return [self valueForPreference:QTPreferenceVoiceHotkey]; }
- (BOOL)voiceLexiconCorrection { return [[self valueForPreference:QTPreferenceVoiceLexiconCorrection] boolValue]; }

- (BOOL)persistValues:(NSDictionary *)values error:(NSError **)error {
    NSData *data = [NSJSONSerialization dataWithJSONObject:values options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys error:NULL];
    if (!data || data.length > QTMaximumPreferenceBytes) {
        if (error) *error = QTPreferenceError(3, @"偏好无法保存，文件须小于 5 MB。");
        return NO;
    }
    if (![NSFileManager.defaultManager createDirectoryAtPath:_directory withIntermediateDirectories:YES
        attributes:@{NSFilePosixPermissions: @0700} error:NULL]) {
        if (error) *error = QTPreferenceError(3, @"无法创建偏好目录，原设置未改变。");
        return NO;
    }
    NSString *temporary = [_directory stringByAppendingPathComponent:
        [NSString stringWithFormat:@".preferences-%@.tmp", NSUUID.UUID.UUIDString]];
    int descriptor = open(temporary.fileSystemRepresentation, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600);
    if (descriptor < 0) {
        if (error) *error = QTPreferenceError(3, @"无法写入偏好目录，原设置未改变。");
        return NO;
    }
    BOOL success = YES;
    const uint8_t *bytes = data.bytes;
    NSUInteger offset = 0;
    while (offset < data.length) {
        ssize_t written = write(descriptor, bytes + offset, data.length - offset);
        if (written < 0 && errno == EINTR) continue;
        if (written <= 0) { success = NO; break; }
        offset += (NSUInteger)written;
    }
    if (success && fsync(descriptor) != 0) success = NO;
    if (close(descriptor) != 0) success = NO;
    if (success && rename(temporary.fileSystemRepresentation, _filePath.fileSystemRepresentation) != 0) success = NO;
    if (!success) {
        unlink(temporary.fileSystemRepresentation);
        if (error) *error = QTPreferenceError(3, @"偏好保存失败，原设置未改变。");
    }
    return success;
}

- (BOOL)applyValues:(NSDictionary<NSString *, id> *)values error:(NSError **)error {
    if (![values isKindOfClass:NSDictionary.class]) {
        if (error) *error = QTPreferenceError(1, @"偏好更新必须是键值对象。");
        return NO;
    }
    @synchronized(self) {
        NSMutableDictionary *candidate = [_values mutableCopy];
        [candidate addEntriesFromDictionary:values];
        NSDictionary *validated = QTValidatePreferences(candidate, error);
        if (!validated || ![self persistValues:validated error:error]) return NO;
        _values = validated;
        _loadError = nil;
    }
    void (^notify)(void) = ^{
        [NSNotificationCenter.defaultCenter postNotificationName:QTPreferencesDidChangeNotification object:self];
    };
    if (NSThread.isMainThread) notify(); else dispatch_async(dispatch_get_main_queue(), notify);
    return YES;
}

- (NSMutableDictionary *)keychainQuery {
    return [@{(__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: QTKeychainService,
        (__bridge id)kSecAttrAccount: _keychainAccount,
        (__bridge id)kSecUseAuthenticationUI: (__bridge id)kSecUseAuthenticationUIFail} mutableCopy];
}

- (NSString *)APIKeyWithError:(NSError **)error {
    NSMutableDictionary *query = [self keychainQuery];
    query[(__bridge id)kSecReturnData] = @YES;
    query[(__bridge id)kSecMatchLimit] = (__bridge id)kSecMatchLimitOne;
    CFTypeRef result = NULL;
    OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)query, &result);
    if (status == errSecItemNotFound) return nil;
    if (status != errSecSuccess) {
        if (result) CFRelease(result);
        if (error) *error = QTPreferenceError(4, @"无法读取系统钥匙串中的 AI 密钥，请在设置中重新保存。");
        return nil;
    }
    NSData *data = CFBridgingRelease(result);
    if (![data isKindOfClass:NSData.class] || data.length > 4096) {
        if (error) *error = QTPreferenceError(4, @"系统钥匙串中的 AI 密钥格式无效。");
        return nil;
    }
    NSString *key = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!key && error) *error = QTPreferenceError(4, @"系统钥匙串中的 AI 密钥格式无效。");
    return key;
}

- (BOOL)setAPIKey:(NSString *)key error:(NSError **)error {
    if (key && (![key isKindOfClass:NSString.class] || !QTIsSingleLine(key))) {
        if (error) *error = QTPreferenceError(4, @"AI 密钥不能包含换行或控制字符。");
        return NO;
    }
    NSData *data = [key dataUsingEncoding:NSUTF8StringEncoding];
    if (data.length > 4096) {
        if (error) *error = QTPreferenceError(4, @"AI 密钥长度不能超过 4096 字节。");
        return NO;
    }
    NSMutableDictionary *query = [self keychainQuery];
    OSStatus status;
    if (!data.length) {
        status = SecItemDelete((__bridge CFDictionaryRef)query);
        if (status == errSecItemNotFound) status = errSecSuccess;
    } else {
        NSDictionary *changes = @{(__bridge id)kSecValueData: data};
        status = SecItemUpdate((__bridge CFDictionaryRef)query, (__bridge CFDictionaryRef)changes);
        if (status == errSecItemNotFound) {
            [query addEntriesFromDictionary:changes];
            query[(__bridge id)kSecAttrLabel] = @"QuietType AI";
            query[(__bridge id)kSecAttrAccessible] = (__bridge id)kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly;
            status = SecItemAdd((__bridge CFDictionaryRef)query, NULL);
        }
    }
    if (status != errSecSuccess && error)
        *error = QTPreferenceError(4, @"系统钥匙串未能保存此操作，密钥未写入偏好文件。");
    return status == errSecSuccess;
}
@end
