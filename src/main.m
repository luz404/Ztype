#import <Cocoa/Cocoa.h>
#import <InputMethodKit/InputMethodKit.h>
#import "QTRimeEngine.h"
#import "QTAccuracyMetrics.h"
#import "QTAccuracyMetricsView.h"
#import "QTInputController.h"
#import "QTGlossary.h"
#import "QTPreferencesWindow.h"
#import "QTOptionalServices.h"
#import "QTClipboardHistory.h"
#import "QTSandboxCacheWatcher.h"
#import "QTVoiceInput.h"
#import "QTForeignDictionary.h"
#import "QTImportCountRepair.h"

@interface QTAppDelegate : NSObject <NSApplicationDelegate>
@property(nonatomic, strong) IMKServer *server;
@property(nonatomic, strong) QTPreferencesWindow *preferencesWindow;
@property(nonatomic, strong) QTOptionalServices *optionalServices;
@property(nonatomic, strong) QTClipboardHistory *clipboardHistory;
@property(nonatomic, strong) QTSandboxCacheWatcher *sandboxCacheWatcher;
@end

@implementation QTAppDelegate
- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(preferencesChanged:) name:QTPreferencesDidChangeNotification object:nil];
    [self preferencesChanged:nil];
}
- (void)preferencesChanged:(NSNotification *)notification {
    BOOL enabled = [QTPreferences.sharedPreferences.snapshot[QTPreferenceClipboardHistoryEnabled] boolValue];
    if (enabled && !_clipboardHistory) _clipboardHistory = QTClipboardHistory.sharedHistory;
    _clipboardHistory.enabled = enabled;
}
- (BOOL)setClipboardHistoryEnabled:(BOOL)enabled error:(NSError **)error {
    if (![QTPreferences.sharedPreferences applyValues:@{QTPreferenceClipboardHistoryEnabled:enabled ? @YES : @NO} error:error]) return NO;
    // Keep collection tied to the persisted value, including when called before
    // launch observer registration in an injected integration test.
    [self preferencesChanged:nil];
    return YES;
}
- (void)configureClipboardHistoryWindow:(QTClipboardHistoryWindow *)window {
    __weak QTAppDelegate *weakSelf = self;
    window.enabledChangeHandler = ^BOOL(BOOL enabled, NSError **error) {
        QTAppDelegate *owner = weakSelf;
        if (!owner) return NO;
        return [owner setClipboardHistoryEnabled:enabled error:error];
    };
}
- (void)showQuietTypeClipboardHistory:(id)sender {
    if (!_clipboardHistory) _clipboardHistory = QTClipboardHistory.sharedHistory;
    QTClipboardHistoryWindow *window = QTClipboardHistoryWindow.sharedWindow;
    [self configureClipboardHistoryWindow:window];
    [window showHistory];
}

- (void)showQuietTypePreferences:(id)sender {
    if (!_preferencesWindow) {
        NSSet *features = [NSSet setWithArray:@[QTPreferenceShiftToggleEnabled, QTPreferenceShowEnglishGlosses,
            QTPreferenceCandidateFontSize, QTPreferenceASCIIPunctuation, QTPreferenceFullWidth,
            QTPreferenceTraditionalChinese, QTPreferenceSemicolonQuoteSelection,
            QTPreferenceCommandTapSelection, QTPreferenceEnglishApplicationBundleIDs,
            QTPreferenceTheme, QTPreferenceCandidateRules, QTPreferenceCustomPhrases,
            QTPreferencePageMinusEqual, QTPreferencePageBrackets, QTPreferencePageCommaPeriod, QTPreferencePageTab,
            QTPreferenceSystemSpeechEnabled, QTPreferencesFeatureAIConfiguration,
            QTPreferenceFuzzyRetroflex, QTPreferenceFuzzyNL, QTPreferenceFuzzyNasals, QTPreferenceFuzzyFH, QTPreferenceFuzzyRL, QTPreferenceFuzzyHuangWang, QTPreferenceTaxonomyTerms, QTPreferenceEmojiCandidates, QTPreferenceNeuralRerank, QTPreferenceLearningEnabled, QTPreferencePasteLearningEnabled, QTPreferenceAssociationEnabled,
            QTPreferencePairSymbols, QTPreferenceASCIIBetweenDigits, QTPreferenceSpaceChineseEnglish,
            QTPreferenceSpaceChineseNumber, QTPreferenceContinueList, QTPreferenceSlashEnumeration, QTPreferenceClipboardHistoryEnabled]];
        // 本地语音输入只在 macOS 26 起（系统有端侧识别）才出现在设置里。
        if (QTVoiceInput.available) features = [features setByAddingObjectsFromArray:@[QTPreferenceVoiceHotkey, QTPreferenceVoiceLexiconCorrection]];
        _preferencesWindow = [[QTPreferencesWindow alloc] initWithPreferences:QTPreferences.sharedPreferences enabledFeatures:features];
        // #70 准确度统计挂在「隐私与数据」页（nil = 输入法里那一份统计）。
        [_preferencesWindow setAccuracyMetricsView:[[QTAccuracyMetricsView alloc] initWithMetrics:nil]];
    }
    [_preferencesWindow showPreferences];
}
- (void)prepareOptionalServices {
    if (!_optionalServices) {
        _optionalServices = QTOptionalServices.sharedController;
        __weak QTAppDelegate *weakSelf = self;
        _optionalServices.settingsHandler = ^{ [weakSelf showQuietTypePreferences:nil]; };
    }
}
- (void)showQuietTypeAI:(id)sender {
    [self prepareOptionalServices];
    [_optionalServices showAIWithText:[sender isKindOfClass:NSString.class] ? sender : @""];
}
- (void)showQuietTypeSpeech:(id)sender { [self prepareOptionalServices]; [_optionalServices showSpeech]; }
// #46 #9: clean sandboxed apps' stale input-source caches (WeChat, QQ) so
// they list Ztype after reopening. Called once the engine has finished
// preparing (#35: never on the startup path); the scan runs on a background
// queue and later work is driven only by app-quit notifications.
- (void)startSandboxCacheWatcher {
    if (!_sandboxCacheWatcher) _sandboxCacheWatcher = [QTSandboxCacheWatcher installedInputMethodWatcher];
    [_sandboxCacheWatcher start];
}
- (void)applicationWillTerminate:(NSNotification *)notification {
    [_sandboxCacheWatcher stop];
    [_clipboardHistory stopMonitoring];
    [_optionalServices cancelAll];
    [QTAccuracyMetrics.sharedMetrics flush];
    [QTRimeEngine.sharedEngine stop];
}
@end

int main(int argc, const char *argv[]) {
    QTStartupBegin();
    @autoreleasepool {
        NSBundle *bundle = NSBundle.mainBundle;
        NSURL *glossaryURL = [bundle URLForResource:@"english_glosses" withExtension:@"json" subdirectory:@"Translations"];
        NSString *shared = [bundle.resourcePath stringByAppendingPathComponent:@"rime"];
        if (argc == 3 && strcmp(argv[1], "--self-test") == 0) {
            NSString *path = [[NSString stringWithUTF8String:argv[2]] stringByStandardizingPath];
            if (![path isAbsolutePath]) {
                fprintf(stderr, "--self-test requires an absolute disposable data-directory path.\n");
                return 2;
            }
            // 自检要立刻用到释义，这里同步解析。
            double glossaryStart = QTStartupElapsedMilliseconds();
            [QTGlossary setSharedGlossary:[[QTGlossary alloc] initWithContentsOfURL:glossaryURL]];
            QTStartupRecord(@"glossary_ms", QTStartupElapsedMilliseconds() - glossaryStart);
            return QTRunEngineSelfTest(shared, path);
        }
        // LaunchServices may supply its process-serial-number argument.
        if (argc > 1 && !(argc == 2 && strncmp(argv[1], "-psn_", 5) == 0)) {
            fprintf(stderr, "Ztype is a macOS input method. Diagnostic usage: --self-test /absolute/disposable/directory\n");
            return 2;
        }

        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
        QTAppDelegate *delegate = [[QTAppDelegate alloc] init];
        NSApp.delegate = delegate;
        // #35：英文释义（约 10MB JSON）放到后台解析；解析完之前候选只是暂时不带释义。
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            double start = QTStartupElapsedMilliseconds();
            QTGlossary *glossary = [[QTGlossary alloc] initWithContentsOfURL:glossaryURL];
            QTStartupRecord(@"glossary_ms", QTStartupElapsedMilliseconds() - start);
            dispatch_async(dispatch_get_main_queue(), ^{ [QTGlossary setSharedGlossary:glossary]; });
        });
        // #35：先建 IMKServer 立刻接管按键，引擎在后台准备。以前是先同步准备完引擎
        // 才建 IMKServer，这几秒里系统连不上 Ztype，按键直接交给 App，打出英文。
        NSString *connection = [bundle objectForInfoDictionaryKey:@"InputMethodConnectionName"];
        delegate.server = [[IMKServer alloc] initWithName:connection bundleIdentifier:bundle.bundleIdentifier];
        if (!delegate.server) return 1;
        QTStartupMarkNow(@"imk_server_at_ms");
        NSString *userData = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/QuietType/rime"];
        // #70 本机准确度指标（…/QuietType/accuracy_stats.json，只有按天的计数）。
        [QTAccuracyMetrics setSharedMetrics:[[QTAccuracyMetrics alloc] initWithPath:[QTAccuracyMetrics defaultPathForUserDataDirectory:userData]]];
        QTRimeEngine *engine = QTRimeEngine.sharedEngine;
        [engine prepareWithSharedDirectory:shared userDirectory:userData completion:^(BOOL ready, NSError *error) {
            NSMutableDictionary *record = [QTStartupSnapshot() mutableCopy];
            record[@"ready"] = @(ready);
            record[@"version"] = [bundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"";
            record[@"time"] = [NSISO8601DateFormatter stringFromDate:NSDate.date timeZone:NSTimeZone.localTimeZone
                formatOptions:NSISO8601DateFormatWithInternetDateTime];
            QTStartupAppendLog(userData, record);
            [delegate startSandboxCacheWatcher];
            if (ready) {
                [engine preloadSentenceModelInBackground];
                // 提前让系统备好中文语音模型（已装好时什么也不做）。
                if (QTVoiceInput.available && ![QTPreferences.sharedPreferences.voiceHotkey isEqualToString:QTVoiceHotkeyOff])
                    [QTVoiceInput.sharedInput prepare];
                // 装了微信、搜狗输入法的，问一次要不要把它们的词库导进来（每个输入法只问一次）。
                NSString *preferences = QTPreferences.sharedPreferences.directory;
                // #91 以前导入时把对方的次数当成选过的次数（你门、直道压过你们、知道）：先备份，再改回去，只跑一次。
                [QTImportCountRepair runIfNeededWithStateDirectory:preferences
                    backupDirectory:[preferences stringByAppendingPathComponent:@"Dictionary Backups"]
                    weTypeDirectory:QTForeignDictionary.defaultWeTypeDirectory completion:nil];
                [QTForeignImport offerImportIfNeededWithStateDirectory:preferences
                    backupDirectory:[preferences stringByAppendingPathComponent:@"Dictionary Backups"]];
            } else {
                // A diagnostic without user text. No alerts, updater, or recovery popup.
                // 不再退出进程：保持连接，按键照旧放行（不会让系统反复拉起又退出）。
                fprintf(stderr, "Ztype: local engine initialization failed.\n");
            }
        }];
        [NSApp run];
    }
    return 0;
}
