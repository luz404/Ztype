#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

extern NSNotificationName const QTPreferencesDidChangeNotification;
extern NSErrorDomain const QTPreferencesErrorDomain;

// These names are both JSON keys and the settings window's feature identifiers.
extern NSString *const QTPreferenceInputScheme;
extern NSString *const QTPreferenceTheme;
extern NSString *const QTPreferenceCandidateRules;
extern NSString *const QTPreferencePageMinusEqual;
extern NSString *const QTPreferencePageBrackets;
extern NSString *const QTPreferencePageCommaPeriod;
extern NSString *const QTPreferencePageTab;
extern NSString *const QTPreferencePairSymbols;
extern NSString *const QTPreferenceASCIIBetweenDigits;
extern NSString *const QTPreferenceSpaceChineseEnglish;
extern NSString *const QTPreferenceSpaceChineseNumber;
extern NSString *const QTPreferenceContinueList;
extern NSString *const QTPreferenceSlashEnumeration;
extern NSString *const QTPreferenceFuzzyRetroflex;
extern NSString *const QTPreferenceFuzzyNL;
extern NSString *const QTPreferenceFuzzyNasals;
// #54：默认关的三组模糊音，宿主传成 Rime 选项 quiet_fuzzy_fh / quiet_fuzzy_rl / quiet_fuzzy_huangwang（开 = 生效）。
extern NSString *const QTPreferenceFuzzyFH;
extern NSString *const QTPreferenceFuzzyRL;
extern NSString *const QTPreferenceFuzzyHuangWang;
// #40: default-off taxon names (××属、××科); passed to Rime as option quiet_taxonomy.
extern NSString *const QTPreferenceTaxonomyTerms;
// #42: Emoji 候选（默认开）；微信里给 [微笑] 这类文字代码。宿主传成会话属性 quiet_emoji_mode。
extern NSString *const QTPreferenceEmojiCandidates;
// #59：本地神经重排（整句候选之间按上文调序，带门控）。宿主传成会话属性 quiet_neural=on/off。
extern NSString *const QTPreferenceNeuralRerank;
extern NSString *const QTPreferenceLearningEnabled;
// #37：从粘贴进输入框的文字里学新词（默认开）。
extern NSString *const QTPreferencePasteLearningEnabled;
// #65 上屏后联想下一个词（默认关）。
extern NSString *const QTPreferenceAssociationEnabled;
extern NSString *const QTPreferenceClipboardHistoryEnabled;
extern NSString *const QTPreferenceShiftToggleEnabled;
extern NSString *const QTPreferenceShowEnglishGlosses;
extern NSString *const QTPreferenceCandidateFontSize;
extern NSString *const QTPreferenceASCIIPunctuation;
extern NSString *const QTPreferenceFullWidth;
extern NSString *const QTPreferenceTraditionalChinese;
extern NSString *const QTPreferenceSemicolonQuoteSelection;
extern NSString *const QTPreferenceCommandTapSelection;
extern NSString *const QTPreferenceEnglishApplicationBundleIDs;
extern NSString *const QTPreferenceCustomPhrases;
extern NSString *const QTPreferenceAIBaseURL;
extern NSString *const QTPreferenceAIModel;
extern NSString *const QTPreferenceSystemSpeechEnabled;
extern NSString *const QTPreferenceVoiceHotkey;            // 长按说话的键：fn / rightOption / rightCommand / rightControl / off
extern NSString *const QTPreferenceVoiceLexiconCorrection; // 用本地词库纠正语音识别的同音错字

@interface QTPreferences : NSObject
@property(class, nonatomic, readonly) QTPreferences *sharedPreferences;
+ (void)setSharedPreferences:(QTPreferences *)preferences;
@property(nonatomic, copy, readonly) NSString *directory;
@property(nonatomic, copy, readonly) NSString *filePath;
// A malformed/unreadable file yields usable defaults and this error. No load
// failure should prevent the input controller from starting.
@property(nonatomic, strong, readonly, nullable) NSError *loadError;

@property(nonatomic, copy, readonly) NSString *inputScheme;
@property(nonatomic, copy, readonly) NSString *theme;
@property(nonatomic, copy, readonly) NSArray<NSDictionary *> *candidateRules;
@property(nonatomic, readonly) BOOL pageMinusEqual;
@property(nonatomic, readonly) BOOL pageBrackets;
@property(nonatomic, readonly) BOOL pageCommaPeriod;
@property(nonatomic, readonly) BOOL pageTab;
@property(nonatomic, readonly) BOOL shiftToggleEnabled;
@property(nonatomic, readonly) BOOL showEnglishGlosses;
@property(nonatomic, readonly) NSInteger candidateFontSize;
@property(nonatomic, readonly) BOOL asciiPunctuation;
@property(nonatomic, readonly) BOOL fullWidth;
@property(nonatomic, readonly) BOOL traditionalChinese;
@property(nonatomic, readonly) BOOL semicolonQuoteSelection;
@property(nonatomic, readonly) BOOL commandTapSelection;
@property(nonatomic, copy, readonly) NSArray<NSString *> *englishApplicationBundleIDs;
// Each entry is {code: lowercase ASCII letters/digits, text: a single line,
// priority: integer 0...1000000}. Limits: code 1...32, text 1...128 UTF-16 units.
@property(nonatomic, copy, readonly) NSArray<NSDictionary<NSString *, id> *> *customPhrases;
@property(nonatomic, copy, readonly) NSString *aiBaseURL;
@property(nonatomic, copy, readonly) NSString *aiModel;
@property(nonatomic, readonly) BOOL systemSpeechEnabled;
@property(nonatomic, readonly) NSString *voiceHotkey;
@property(nonatomic, readonly) BOOL voiceLexiconCorrection;

- (instancetype)init;
// Does not create files and never accesses Keychain. On a load error the
// instance remains valid, contains defaults, and also reports the error.
- (instancetype)initWithDirectory:(NSString *)directory error:(NSError * _Nullable * _Nullable)error;
// Separate account names let an explicit credential test avoid real settings.
- (instancetype)initWithDirectory:(NSString *)directory
                 keychainAccount:(NSString *)account
                           error:(NSError * _Nullable * _Nullable)error NS_DESIGNATED_INITIALIZER;
- (NSDictionary<NSString *, id> *)snapshot;
// Only known keys are accepted. All values are validated before any write.
// Successful atomic persistence precedes in-memory publication/notification.
// A failure leaves the prior values in use and returns a non-secret error.
- (BOOL)applyValues:(NSDictionary<NSString *, id> *)values error:(NSError * _Nullable * _Nullable)error;

// Explicit actions only: never called by init, snapshot or ordinary getters.
// The key is not included in JSON, notifications, errors or descriptions.
- (nullable NSString *)APIKeyWithError:(NSError * _Nullable * _Nullable)error;
- (BOOL)setAPIKey:(nullable NSString *)key error:(NSError * _Nullable * _Nullable)error;
@end

NS_ASSUME_NONNULL_END
