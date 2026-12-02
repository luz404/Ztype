#import "QTInputController.h"
#include <dlfcn.h>
#import "QTRimeEngine.h"
#import "QTGlossary.h"
#import "QTCandidatePanel.h"
#import "QTPinyinCorrection.h"
#import "QTFragmentLearning.h"
#import "QTPasteLearning.h"
#import "QTSelectionMemory.h"
#import "QTPreferences.h"
#import "QTLocalTools.h"
#import "QTClipboardHistory.h"
#import "QTTextClientBridge.h"
#import "QTChineseConverter.h"
#import "QTVersionInfo.h"
#import "QTVoiceInput.h"
#import "QTAccuracyMetrics.h"
#import <Carbon/Carbon.h>

static NSAttributedStringKey const QTIndexAttribute = @"QuietTypeCandidateIndex";
static NSAttributedStringKey const QTTextAttribute = @"QuietTypeCandidateText";
static NSRange QTCurrentSelection(void) { return NSMakeRange(NSNotFound, NSNotFound); }
static NSMutableDictionary<NSString *, NSNumber *> *QTApplicationInputModes;
// 切到别的输入法后再切回 Ztype，一律从中文开始；只在 Ztype 内部换 App 时才沿用各 App 记住的中英文。
static BOOL QTLeftZtypeSinceLastActivation;
void QTInputSourceDidChange(NSString *identifier) {
    if (![identifier hasPrefix:@"org.quiettype.inputmethod"]) QTLeftZtypeSinceLastActivation = YES;
}
static void QTWatchInputSourceChanges(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        [NSDistributedNotificationCenter.defaultCenter addObserverForName:(__bridge NSString *)kTISNotifySelectedKeyboardInputSourceChanged
            object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
            TISInputSourceRef source = TISCopyCurrentKeyboardInputSource();
            NSString *identifier = source ? (__bridge NSString *)TISGetInputSourceProperty(source, kTISPropertyInputSourceID) : nil;
            QTInputSourceDidChange(identifier);
            if (source) CFRelease(source);
        }];
    });
}

// System-wide count of key presses. A host may consume a key (Otty takes
// Shift+Return/Tab) so the input method never sees its keyDown; the counter
// still changes, which tells a Shift chord apart from a lone Shift tap (#8).
static uint32_t QTSystemKeyDownCount(void) {
    return CGEventSourceCounterForEventType(kCGEventSourceStateHIDSystemState, kCGEventKeyDown);
}
static uint32_t (*QTKeyDownCount)(void) = QTSystemKeyDownCount;

// #35：引擎准备期间的按键缓冲。时钟走函数指针，测试里可替换。
static NSTimeInterval QTSystemUptime(void) { return NSProcessInfo.processInfo.systemUptime; }
static NSTimeInterval (*QTPendingClock)(void) = QTSystemUptime;
static const NSUInteger QTPendingKeyLimit = 64;
static const NSTimeInterval QTPendingTimeout = 15;

// #27 G8：App 不告诉光标位置时的兜底。鼠标位置走函数指针，测试里可替换。
static NSPoint QTSystemMouseLocation(void) { return NSEvent.mouseLocation; }
static NSPoint (*QTMouseLocation)(void) = QTSystemMouseLocation;

// 客户端给的「未上屏第一个字那一行」是否可用。宽 0、高不为 0 是正常插入点，
// 不能用 NSIsEmptyRect 判。无效的：NaN/无穷大、原点正好 (0,0)（没算位置的
// App 常给零矩形或 (0,0,0,行高)）、和任何屏幕都不相交（坐标系弄反、屏幕已拔掉）。
static BOOL QTAnchorIsValid(NSRect rect) {
    CGFloat values[] = {rect.origin.x, rect.origin.y, rect.size.width, rect.size.height};
    for (int i = 0; i < 4; ++i) if (!isfinite(values[i])) return NO;
    if (rect.origin.x == 0 && rect.origin.y == 0) return NO;
    // 宽高至少按 1 算，光标压在屏幕边线上也算在屏幕内。
    NSRect probe = NSMakeRect(rect.origin.x, rect.origin.y, MAX(1, rect.size.width), MAX(1, rect.size.height));
    for (NSScreen *screen in NSScreen.screens)
        if (NSIntersectsRect(probe, screen.frame)) return YES;
    return NO;
}

// 从没有过有效位置时：鼠标所在屏幕可见区（去掉菜单栏、程序坞）水平正中、
// 离底边 1/4 高处的一条高度为 0 的「虚拟光标行」。面板挂在它下面 6 点，并
// 以它的中线居中（centersOnAnchor），所以面板上沿约在 1/4 屏高处。
// 一块屏幕都没有（无头环境）时返回零矩形，和以前一样。
static NSRect QTFallbackAnchorForMouse(NSPoint mouse) {
    NSScreen *target = nil;
    for (NSScreen *screen in NSScreen.screens)
        if (NSPointInRect(mouse, screen.frame)) { target = screen; break; }
    if (!target) target = NSScreen.mainScreen ?: NSScreen.screens.firstObject;
    if (!target) return NSZeroRect;
    NSRect visible = target.visibleFrame;
    return NSMakeRect(NSMidX(visible), NSMinY(visible) + round(NSHeight(visible) / 4), 0, 0);
}

// librime offsets count UTF-8 bytes; Cocoa ranges count UTF-16 code units.
// #45：终端类 App 里回车原样上屏的字母不记（可能是在终端里输的密码）。
static BOOL QTApplicationIsTerminal(NSString *bundleID) {
    NSString *lower = bundleID.lowercaseString;
    for (NSString *mark in @[@"otty", @"terminal", @"iterm", @"warp", @"kitty", @"alacritty", @"wezterm", @"tabby", @"hyper"])
        if ([lower containsString:mark]) return YES;
    return NO;
}

// #42 Emoji 候选：微信里给 [微笑] 这类微信表情代码，别的应用（含企业微信）给系统 Emoji。
// 引擎（lua/quiet_emoji.lua）通过会话属性 quiet_emoji_mode 知道用哪种。
static NSString *QTEmojiModeForApplication(NSString *bundleID, BOOL enabled) {
    if (!enabled) return @"off";
    if ([bundleID isEqualToString:@"com.tencent.xinWeChat"] || [bundleID isEqualToString:@"com.tencent.xWeChat"]) return @"wechat";
    return @"system";
}
// 这台 macOS 能显示到的 Emoji 版本（Emojipedia 各版本更新日志）；更新的 Emoji 不给，免得显示成方块。
static NSString *QTEmojiMaxVersion(NSOperatingSystemVersion version) {
    NSInteger value = version.majorVersion * 100 + version.minorVersion;
    if (value >= 2604) return @"17.0";
    if (value >= 1504) return @"16.0";
    if (value >= 1404) return @"15.1";
    if (value >= 1303) return @"15.0";
    return @"14.0";
}
// 引擎给表情候选的 comment 写的宿主专用标记（绝不显示）：见到它就不进学习、不转繁体。
static BOOL QTIsEmojiComment(const char *comment) { return comment && strstr(comment, "\x1eQTE1\x1f") != NULL; }
// 11-05：微信代码的预览 Emoji 紧跟在标记后面（\x1eQTE1\x1f😊）；没有预览返回 nil，候选照旧显示文字代码。
// #71 宿主隐藏的调试显示开关：defaults write org.quiettype.inputmethod.QuietType QTDebugCandidateSources -bool YES
// 打开后会话属性 quiet_debug=on，lua/quiet_debug.lua 在 comment 末尾加 \x1EQTD1\t来源代码\t来源中文\x1F，
// 候选后面显示「来源中文」小标记（截图反馈坏例用）。关着时引擎整个跳过那个过滤器。
NSString *const QTDebugCandidateSourcesKey = @"QTDebugCandidateSources";
// 拿掉来源标记，返回剩下的 comment；label 给出来源中文（没有标记时 nil）。
static NSString *QTStripDebugSource(NSString *comment, NSString **label) {
    if (label) *label = nil;
    NSRange mark = [comment rangeOfString:@"\x1eQTD1\t"];
    if (mark.location == NSNotFound) return comment;
    NSRange end = [comment rangeOfString:@"\x1f" options:0 range:NSMakeRange(NSMaxRange(mark), comment.length - NSMaxRange(mark))];
    NSUInteger stop = end.location == NSNotFound ? comment.length : end.location;
    NSArray<NSString *> *fields = [[comment substringWithRange:NSMakeRange(NSMaxRange(mark), stop - NSMaxRange(mark))]
        componentsSeparatedByString:@"\t"];
    if (label && fields.count >= 2 && fields[1].length) *label = fields[1];
    NSMutableString *rest = [comment mutableCopy];
    [rest deleteCharactersInRange:NSMakeRange(mark.location, (end.location == NSNotFound ? comment.length : NSMaxRange(end)) - mark.location)];
    return rest;
}

static NSString *QTEmojiPreview(const char *comment) {
    const char *mark = comment ? strstr(comment, "\x1eQTE1\x1f") : NULL;
    if (!mark || !mark[6]) return nil;
    NSString *preview = [NSString stringWithUTF8String:mark + 6];
    return preview.length ? preview : nil;
}

// #76：个人词序给整句加分的总开关（默认值按评测定，见 docs/技术评估/76-77-个人词序和光标前上文.md）。测试里可改。
static BOOL QTWordOrderEnabled = YES;
// #59 / #77：给神经重排的上文最多几个字（UTF-16 码元）；模型自己再截到 model.json 的 context_chars。
static const NSUInteger QTNeuralContextLength = 64;
// #37：系统「安全输入」（密码框等）开着时不读输入框。走函数指针，测试里可替换。
static Boolean (*QTSecureInputEnabled)(void) = IsSecureEventInputEnabled;

static NSUInteger QTUTF16Offset(const char *text, int offset) {
    if (!text || offset <= 0) return 0;
    size_t length = MIN((size_t)offset, strlen(text));
    NSString *prefix = [[NSString alloc] initWithBytes:text length:length encoding:NSUTF8StringEncoding];
    return prefix.length;
}

@interface QTInputController () <QTVoiceInputHost>
@end

// #59：后台先载入神经重排库和模型（lua 过滤器之后 dlopen 同一个路径拿到的是同一份）。库第一次载入要过系统
// 签名校验，可能要几百毫秒，所以等后台载完才把路径交给 Rime（属性 quiet_neural_module），之前照原顺序。只做一次。
static NSString *QTNeuralModelDirectory(void) { return [NSBundle.mainBundle.resourcePath stringByAppendingPathComponent:@"rime/quiet_neural"]; }
static NSString *QTNeuralModulePath(void) { return [NSBundle.mainBundle.privateFrameworksPath stringByAppendingPathComponent:@"libquiet_neural.dylib"]; }
static BOOL QTNeuralModuleReady; // 主线程读写
static void QTNeuralPreload(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *module = QTNeuralModulePath(), *modelDirectory = QTNeuralModelDirectory();
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            void *handle = dlopen(module.fileSystemRepresentation, RTLD_NOW | RTLD_LOCAL);
            void (*preload)(const char *) = handle ? (void (*)(const char *))dlsym(handle, "quiet_neural_preload") : NULL;
            if (preload) preload(modelDirectory.fileSystemRepresentation);
            else NSLog(@"Ztype neural rerank disabled: %s", dlerror() ?: "missing library");
            if (preload) dispatch_async(dispatch_get_main_queue(), ^{ QTNeuralModuleReady = YES; });
        });
    });
}

@implementation QTInputController {
    RimeSessionId _session;
    uint64_t _sessionGeneration;
    QTCandidatePanel *_candidatePanel;
    NSArray<NSAttributedString *> *_candidateStrings;
    NSString *_preedit;
    BOOL _hasMarkedText;
    BOOL _english;
    BOOL _refreshing;
    QTFragmentLearning *_fragmentLearning;
    QTPasteLearning *_pasteLearning;
    NSString *_commitInput;
    NSString *_commitPreedit;
    BOOL _commitRaw;
    NSEventModifierFlags _previousModifierFlags;
    BOOL _capsLockActive;
    BOOL _shiftTapArmed;
    unsigned short _shiftTapKeyCode;
    NSTimeInterval _shiftTapStarted;
    uint32_t _shiftTapKeyDowns;
    NSTimeInterval _lastModeSwitchTime;
    BOOL _hasModeSwitchTime;
    NSString *_applicationID;
    NSArray *_localToolCandidates;
    NSString *_localToolProperty;
    NSString *_clipboardForComposition;
    BOOL _skipCommitLearning;
    BOOL _commitIsEmoji;
    BOOL _commitCorrected; // #57：选中的是覆盖整串输入的纠错候选
    // #59：同一个输入框里最近上屏的字（最多 64 个），给神经重排当上文。换应用、点鼠标、Esc 清掉。
    NSMutableString *_neuralContext;
    NSString *_appliedNeuralContext;
    NSArray *_appliedCandidateRules;
    BOOL _forceCandidateRuleRefresh;
    NSString *_appliedScheme;
    NSArray *_appliedCustomPhrases;
    QTRecentSelectionUndo *_recentUndo;
    QTTextCommitToken *_recentHostCommit;
    NSTimeInterval _recentCommitTime;
    // #92：刚上屏的显示文字、上屏后又来过几个事件（0 = 退格紧跟着上屏，可以交给 librime 自己撤销）。
    NSString *_recentCommitDisplayed;
    NSUInteger _eventsSinceCommit;
    BOOL _commandTapArmed;
    unsigned short _commandTapKeyCode;
    NSTimeInterval _commandTapStarted;
    // #35：引擎还没准备好时缓冲的按键（按顺序），引擎好了重放给 handleEvent:。
    NSMutableArray<NSEvent *> *_pendingEvents;
    id _pendingClient;
    NSTimeInterval _pendingStarted;
    BOOL _pendingGaveUp;
    BOOL _active;
    // Candidate navigation is kept in absolute Rime menu indices so the bar and
    // grid can show more or fewer items than a native Rime page.
    NSUInteger _menuOffset;
    NSMutableArray<NSNumber *> *_menuOffsets;
    NSUInteger _highlightAbsolute;
    NSArray<NSNumber *> *_displayIndices;
    NSString *_menuKey;
    BOOL _gridMode;
    BOOL _menuHasMore;
    BOOL _menuNavigated;
    // #32：展开网格前横条上的高亮（Rime 绝对序号），用 - / [ / PageUp / Esc 收起时恢复。
    NSUInteger _highlightBeforeGrid;
    // #27 G8：本输入上下文上一次的有效光标行；焦点离开时清掉。
    NSRect _lastValidAnchor;
    BOOL _hasLastValidAnchor;
    // #65 上屏后联想：引擎（lua/quiet_association.lua）给的联想词；面板正在显示联想态时 _associationShown。
    NSArray<NSString *> *_associations;
    BOOL _associationShown;
    // #65（用户 11-30 定）：按 Tab 进入「选择」后才画高亮，数字键 / 空格 / 回车才选联想词。
    BOOL _associationSelecting;
    // #70 准确度指标：横条第一屏放得下几个（不翻页、不展开）；标点顺带上屏高亮候选时记的序号 + 1。
    NSUInteger _barVisibleCount;
    NSUInteger _accuracyPunctuationPick;
    // #71：隐藏调试显示开着（候选后面显示来源小标记）。
    BOOL _debugSources;
}

- (id)initWithServer:(IMKServer *)server delegate:(id)delegate client:(id)inputClient {
    self = [super initWithServer:server delegate:delegate client:inputClient];
    if (self) {
        _preedit = @"";
        _candidateStrings = @[];
        _fragmentLearning = [QTFragmentLearning new];
        _pasteLearning = [QTPasteLearning new];
        __weak QTInputController *weakOwner = self;
        _pasteLearning.allowed = ^BOOL { return [weakOwner pasteLearningAllowed]; };
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(learningPreferenceChanged:)
            name:QTPreferencesDidChangeNotification object:nil];
        _candidatePanel = [[QTCandidatePanel alloc] init];
        __weak QTInputController *weakSelf = self;
        _candidatePanel.ruleHandler = ^(NSUInteger index, NSString *action) {
            [weakSelf applyCandidateRule:action atIndex:index];
        };
        _candidatePanel.selectionHandler = ^(NSUInteger index) {
            QTInputController *owner = weakSelf;
            if (owner && index < owner->_candidateStrings.count)
                [owner candidateSelected:owner->_candidateStrings[index]];
        };
        _candidatePanel.pageHandler = ^(NSInteger delta) {
            QTInputController *owner = weakSelf;
            if (!owner || ![owner hasCurrentSession]) return;
            [owner cancelShiftTap];
            [owner pageMenu:delta];
        };
        _candidatePanel.gridHandler = ^(BOOL grid) {
            QTInputController *owner = weakSelf;
            if (!owner || ![owner hasCurrentSession]) return;
            [owner cancelShiftTap];
            // 点 ⌃ 收起和按 - 一样恢复展开前的高亮（#32）。
            if (grid) [owner setGridMode:YES]; else [owner collapseGridRestoringHighlight];
        };
        _menuOffsets = [NSMutableArray array];
        _pendingEvents = [NSMutableArray array];
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(engineDidBecomeReady:)
            name:QTRimeEngineDidBecomeReadyNotification object:nil];
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(engineDidFail:)
            name:QTRimeEngineDidFailNotification object:nil];
    }
    return self;
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
    [QTRimeEngine.sharedEngine destroySession:_session generation:_sessionGeneration];
}

- (void)learningPreferenceChanged:(NSNotification *)notification { [self syncLearningState]; }
// #37：从粘贴的文字学新词——设置开着、没暂停学习、没开安全输入、不是终端类 App。
- (BOOL)pasteLearningAllowed {
    NSDictionary *preferences = QTPreferences.sharedPreferences.snapshot;
    return [preferences[QTPreferencePasteLearningEnabled] boolValue] && [preferences[QTPreferenceLearningEnabled] boolValue] &&
        !QTSecureInputEnabled() && !QTApplicationIsTerminal(_applicationID);
}
- (void)clearRecentUndo { _recentUndo = nil; _recentHostCommit = nil; _recentCommitDisplayed = nil; }
// #59：神经重排的上文。只留最后 QTNeuralContextLength 个字；安全输入（密码框）时不记。
- (void)appendNeuralContext:(NSString *)text {
    if (!text.length || QTSecureInputEnabled()) { [self clearNeuralContext]; return; }
    if (!_neuralContext) _neuralContext = [NSMutableString string];
    [_neuralContext appendString:text];
    if (_neuralContext.length > QTNeuralContextLength) {
        NSRange keep = [_neuralContext rangeOfComposedCharacterSequencesForRange:NSMakeRange(_neuralContext.length - QTNeuralContextLength, QTNeuralContextLength)];
        [_neuralContext setString:[_neuralContext substringWithRange:keep]];
    }
}
// #77：空组合打第一个拼音字母时，读光标前的文字当上文（神经重排、#65 联想、#76 词序都用，属性 quiet_neural_context），
// 只在内存里。安全输入、终端类 App、读不到的 App 不读，照旧用本次在这个输入框里打过的字。
- (void)readCursorContextFromClient:(id)client {
    if (QTSecureInputEnabled() || QTApplicationIsTerminal(_applicationID)) return;
    NSString *before = [QTPasteLearning textBeforeCursorInClient:client limit:QTNeuralContextLength];
    if (!before) return;
    if (!_neuralContext) _neuralContext = [NSMutableString string];
    [_neuralContext setString:before];
}
- (void)clearNeuralContext { [_neuralContext setString:@""]; }
// #70：这时候能不能记准确度——宿主装了统计、不是安全输入（密码框）、没暂停学习 / 「记住我的选词习惯」开着。
- (QTAccuracyMetrics *)accuracyMetrics {
    QTAccuracyMetrics *metrics = QTAccuracyMetrics.sharedMetrics;
    if (!metrics || QTSecureInputEnabled() || ![QTPreferences.sharedPreferences.snapshot[QTPreferenceLearningEnabled] boolValue]) return nil;
    return metrics;
}
// #70：功能开关分组「版本 · 神经重排开 / 关」，按组比较开关前后的指标。
- (NSString *)accuracyGroup {
    NSString *version = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"开发版";
    BOOL neural = [QTPreferences.sharedPreferences.snapshot[QTPreferenceNeuralRerank] boolValue];
    return [NSString stringWithFormat:@"%@ · 神经重排%@", version, neural ? @"开" : @"关"];
}
// #70：组合为空时按的键（含组合开始的第一个字母）：上屏后删除就在这里判定；记不了时关掉观察窗。
- (void)noteAccuracyIdleKey:(NSEvent *)event {
    QTAccuracyMetrics *shared = QTAccuracyMetrics.sharedMetrics;
    if (!shared) return;
    const char *input = _session && [self hasCurrentSession] ? QTRimeEngine.sharedEngine.api->get_input(_session) : NULL;
    if ((input && *input) || _hasMarkedText) return;
    BOOL backspace = event.keyCode == kVK_Delete && !(event.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagControl |
        NSEventModifierFlagOption | NSEventModifierFlagShift));
    if ([self accuracyMetrics]) [shared noteIdleKey:backspace];
    else [shared closeDropWindow];
}
// #41：片段链断开。学习开着就学最后的整条，关着直接作废。
- (void)finishFragmentsWithClient:(id)client {
    if ([QTPreferences.sharedPreferences.snapshot[QTPreferenceLearningEnabled] boolValue])
        [_fragmentLearning finishWithClient:client ?: self.client];
    else [_fragmentLearning reset];
}
- (void)syncLearningState {
    if (![self hasCurrentSession]) return;
    BOOL learning = [QTPreferences.sharedPreferences.snapshot[QTPreferenceLearningEnabled] boolValue];
    RimeApi *api = QTRimeEngine.sharedEngine.api;
    const char *desired = learning ? "0" : "1";
    char current[8] = {0};
    api->get_property(_session, "quiet_pause_learning", current, sizeof(current));
    if (strcmp(current, desired)) api->set_property(_session, "quiet_pause_learning", desired);
    if (!learning) { [_fragmentLearning reset]; [self clearRecentUndo]; }
}

- (BOOL)hasCurrentSession {
    QTRimeEngine *engine = QTRimeEngine.sharedEngine;
    if ([engine isSession:_session generation:_sessionGeneration]) return YES;
    if (_session) {
        _session = 0; _appliedScheme = nil; _appliedCandidateRules = nil; _appliedCustomPhrases = nil; _appliedNeuralContext = nil;
        _localToolProperty = nil; _localToolCandidates = nil; _clipboardForComposition = nil;
        _commitInput = nil; _commitPreedit = nil; _candidateStrings = @[];
        [self clearRecentUndo];
        [_fragmentLearning reset]; [self cancelShiftTap];
        [self clearMarkedText:self.client]; [_candidatePanel hide];
    }
    return NO;
}
- (BOOL)ensureSession {
    if ([self hasCurrentSession]) return YES;
    _session = [QTRimeEngine.sharedEngine createSession];
    _appliedNeuralContext = nil;
    _debugSources = NO;
    _sessionGeneration = QTRimeEngine.sharedEngine.sessionGeneration;
    return _session != 0;
}

- (NSUInteger)recognizedEvents:(id)sender {
    // Adding flagsChanged disables IMK's default click-outside handling, so
    // mouse downs are handled explicitly below and still reach the client.
    return NSEventMaskKeyDown | NSEventMaskFlagsChanged | NSEventMaskLeftMouseDown |
        NSEventMaskRightMouseDown | NSEventMaskOtherMouseDown;
}

- (void)activateServer:(id)sender {
    [super activateServer:sender];
    static BOOL activationMarked;
    if (!activationMarked) { activationMarked = YES; QTStartupMarkNow(@"first_activate_at_ms"); }
    _active = YES;
    [self cancelShiftTap];
    [self clearRecentUndo];
    [self clearNeuralContext];
    _previousModifierFlags = 0;
    _capsLockActive = NO;
    [self ensureSession];
    if ([sender respondsToSelector:@selector(bundleIdentifier)]) _applicationID = [[sender bundleIdentifier] copy];
    if (!QTApplicationInputModes) QTApplicationInputModes = [NSMutableDictionary dictionary];
    QTWatchInputSourceChanges();
    if (QTLeftZtypeSinceLastActivation) {
        QTLeftZtypeSinceLastActivation = NO;
        [QTApplicationInputModes removeAllObjects];
        _english = NO;
    }
    if (_applicationID.length) {
        NSNumber *remembered = QTApplicationInputModes[_applicationID];
        _english = remembered ? remembered.boolValue :
            [QTPreferences.sharedPreferences.englishApplicationBundleIDs containsObject:_applicationID];
    }
    [self applySessionPreferences];
}

- (void)applySessionPreferences {
    if (![self hasCurrentSession]) return;
    RimeApi *api = QTRimeEngine.sharedEngine.api;
    QTPreferences *preferences = QTPreferences.sharedPreferences;
    NSString *scheme = [QTRimeEngine.sharedEngine schemeForSession:_session];
    const char *input = api->get_input(_session);
    BOOL hasInput = input && *input;
    BOOL learning = [preferences.snapshot[QTPreferenceLearningEnabled] boolValue];
    NSString *desired = learning ? @"quiet_pinyin" : @"quiet_pinyin_paused";
    if (!hasInput && ![scheme isEqualToString:desired]) {
        [QTRimeEngine.sharedEngine selectScheme:desired session:_session];
        scheme = [QTRimeEngine.sharedEngine schemeForSession:_session];
        [_fragmentLearning reset];
    }
    [self syncLearningState];
    [self syncAssociationProperty];
    // Never reorder an already displayed menu while a user is choosing it.
    if (!learning && !hasInput) {
        api->set_property(_session, "quiet_recent_choices", "");
        api->set_property(_session, "quiet_learned_heat", "");  // #94
        // #45：暂停学习时也不插英文常用词；清掉版本号，恢复后会重新设。
        api->set_property(_session, "quiet_english_learned", "");
        api->set_property(_session, "quiet_english_revision", "");
    }
    NSArray *rules = preferences.candidateRules;
    if ((!hasInput || _forceCandidateRuleRefresh) && (![_appliedCandidateRules isEqual:rules] || ![_appliedScheme isEqualToString:scheme])) {
        NSMutableString *serialized = [NSMutableString string];
        for (NSDictionary *rule in rules) if ([rule[@"scheme"] isEqualToString:@"quiet_pinyin"])
            [serialized appendFormat:@"%@\t%@\t%@\n", rule[@"input"], rule[@"text"], rule[@"action"]];
        _appliedCandidateRules = rules; _appliedScheme = scheme;
        api->set_property(_session, "quiet_candidate_rules", serialized.UTF8String);
    }
    NSDictionary *values = preferences.snapshot;
    if (!hasInput && ![_appliedCustomPhrases isEqual:preferences.customPhrases]) {
        _appliedCustomPhrases = preferences.customPhrases;
        NSMutableOrderedSet *codes = [NSMutableOrderedSet orderedSet];
        for (NSDictionary *phrase in _appliedCustomPhrases) [codes addObject:phrase[@"code"]];
        api->set_property(_session, "quiet_custom_codes", [[codes.array componentsJoinedByString:@"\n"] UTF8String]);
    }
    NSDictionary *fuzzy = @{@"quiet_disable_nasal": QTPreferenceFuzzyNasals,
        @"quiet_disable_retroflex": QTPreferenceFuzzyRetroflex, @"quiet_disable_nl": QTPreferenceFuzzyNL};
    for (NSString *option in fuzzy) {
        BOOL disabled = ![values[fuzzy[option]] boolValue];
        if (!hasInput && api->get_option(_session, option.UTF8String) != disabled) api->set_option(_session, option.UTF8String, disabled);
    }
    // #54：默认关的三组，选项是「开」语义（没设 = 关），见 lua/quiet_phonetic.lua。
    NSDictionary *optionalFuzzy = @{@"quiet_fuzzy_fh": QTPreferenceFuzzyFH, @"quiet_fuzzy_rl": QTPreferenceFuzzyRL,
        @"quiet_fuzzy_huangwang": QTPreferenceFuzzyHuangWang};
    for (NSString *option in optionalFuzzy) {
        BOOL enabled = [values[optionalFuzzy[option]] boolValue];
        if (!hasInput && api->get_option(_session, option.UTF8String) != enabled) api->set_option(_session, option.UTF8String, enabled);
    }
    // #40: default-off taxon-name table (lua/quiet_taxonomy.lua).
    // #59：本地神经重排开关、模型库路径、上文。打字中途不改（免得候选重排）；上文只在组合为空时更新。
    if (!hasInput) {
        BOOL neural = [values[QTPreferenceNeuralRerank] boolValue];
        if (neural) QTNeuralPreload();
        const char *desired = neural ? "on" : "off";
        char current[8] = {0};
        api->get_property(_session, "quiet_neural", current, sizeof(current));
        if (strcmp(current, desired)) api->set_property(_session, "quiet_neural", desired);
        if (neural && QTNeuralModuleReady) {
            char module[8] = {0};
            api->get_property(_session, "quiet_neural_module", module, sizeof(module));
            if (!module[0]) {
                api->set_property(_session, "quiet_neural_model", QTNeuralModelDirectory().fileSystemRepresentation);
                api->set_property(_session, "quiet_neural_module", QTNeuralModulePath().fileSystemRepresentation);
            }
        }
        NSString *neuralContext = _neuralContext.copy ?: @"";
        if (![_appliedNeuralContext isEqualToString:neuralContext]) {
            _appliedNeuralContext = neuralContext;
            api->set_property(_session, "quiet_neural_context", neuralContext.UTF8String);
        }
    }
    // #71：隐藏调试显示开关（defaults），打字中途不改。
    if (!hasInput) {
        BOOL debug = [NSUserDefaults.standardUserDefaults boolForKey:QTDebugCandidateSourcesKey];
        if (debug != _debugSources) {
            _debugSources = debug;
            api->set_property(_session, "quiet_debug", debug ? "on" : "");
        }
    }
    BOOL taxonomy = [values[QTPreferenceTaxonomyTerms] boolValue];
    if (!hasInput && api->get_option(_session, "quiet_taxonomy") != taxonomy) api->set_option(_session, "quiet_taxonomy", taxonomy);
    // #42: Emoji 候选按当前应用切换（微信给微信代码）；打字中途不改，免得候选重排。
    if (!hasInput) {
        NSDictionary *emoji = @{@"quiet_emoji_mode": QTEmojiModeForApplication(_applicationID, [values[QTPreferenceEmojiCandidates] boolValue]),
            @"quiet_emoji_max_version": QTEmojiMaxVersion(NSProcessInfo.processInfo.operatingSystemVersion)};
        for (NSString *name in emoji) {
            char current[16] = {0};
            api->get_property(_session, name.UTF8String, current, sizeof(current));
            if (strcmp(current, [emoji[name] UTF8String])) api->set_property(_session, name.UTF8String, [emoji[name] UTF8String]);
        }
    }
    if (!api->get_option(_session, "quiet_v_mode")) api->set_option(_session, "quiet_v_mode", true);
    if (!hasInput && api->get_option(_session, "ascii_punct") != preferences.asciiPunctuation)
        api->set_option(_session, "ascii_punct", preferences.asciiPunctuation);
    if (!hasInput && api->get_option(_session, "full_shape") != preferences.fullWidth)
        api->set_option(_session, "full_shape", preferences.fullWidth);
}

- (QTEditingOptions)editingOptions {
    NSDictionary *values = QTPreferences.sharedPreferences.snapshot;
    return ([values[QTPreferencePairSymbols] boolValue] ? QTEditingOptionPairSymbols : 0) |
        ([values[QTPreferenceASCIIBetweenDigits] boolValue] ? QTEditingOptionASCIIBetweenDigits : 0) |
        ([values[QTPreferenceSpaceChineseEnglish] boolValue] ? QTEditingOptionSpaceChineseEnglish : 0) |
        ([values[QTPreferenceSpaceChineseNumber] boolValue] ? QTEditingOptionSpaceChineseNumber : 0) |
        ([values[QTPreferenceContinueList] boolValue] ? QTEditingOptionContinueList : 0);
}

- (void)updateLocalToolCandidates {
    if (![self hasCurrentSession]) return;
    RimeApi *api = QTRimeEngine.sharedEngine.api;
    const char *raw = api->get_input(_session);
    NSString *input = raw ? @(raw) : @"";
    if (![input isEqualToString:@"vclip"]) _clipboardForComposition = nil;
    else if (!_clipboardForComposition) {
        // Explicit command only. No timer, history collection or persistence.
        NSString *value = [NSPasteboard.generalPasteboard stringForType:NSPasteboardTypeString];
        _clipboardForComposition = value.length <= 2048 ? (value ?: @"") : @"";
    }
    NSArray *phrases = QTPreferences.sharedPreferences.customPhrases;
    NSArray *values = [QTLocalTools candidatesForInput:input date:NSDate.date timeZone:NSTimeZone.localTimeZone
        clipboardText:_clipboardForComposition customPhrases:phrases];
    if ([input isEqualToString:@"vhistory"]) {
        NSMutableArray *history = [NSMutableArray array];
        for (NSDictionary *entry in QTClipboardHistory.sharedHistory.entries) {
            [history addObject:@{@"text": entry[@"text"], @"comment": @"本机剪贴板", @"kind": @"clipboard", @"priority": @0}];
            if (history.count == 32) break;
        }
        values = history;
    }
    _localToolCandidates = values;
    NSString *wire = [QTLocalTools serializedCandidates:values forInput:input];
    if (![_localToolProperty isEqualToString:wire]) {
        _localToolProperty = wire;
        api->set_property(_session, QTLocalToolsPropertyName.UTF8String, wire.UTF8String);
    }
}
- (BOOL)isLocalToolText:(NSString *)text {
    // The C API exposes candidate text/comment, not type. Membership in our
    // exact local payload is sufficient to exclude explicit tools and user
    // shortcuts from implicit recent/adjacent learning.
    for (NSDictionary *item in _localToolCandidates) if ([item[@"text"] isEqualToString:text]) return YES;
    return NO;
}
// #43：u 模式候选（u + 部件拼音 / 笔画出的单个汉字）不进最近选择、相邻词学习。
// u 开头时主拼音翻译器不出字，单个汉字只可能来自 u 模式；英文、U盘 这类照常学习。
- (BOOL)isUModeText:(NSString *)text {
    // 只收基本区和扩展 A，都在 BMP 里，一个 UTF-16 单元。
    if (![self hasCurrentSession] || text.length != 1) return NO;
    const char *raw = QTRimeEngine.sharedEngine.api->get_input(_session);
    if (!raw || raw[0] != 'u') return NO;
    unichar code = [text characterAtIndex:0];
    return (code >= 0x3400 && code <= 0x4DBF) || (code >= 0x4E00 && code <= 0x9FFF);
}
- (NSString *)candidateTextAtAbsoluteIndex:(NSUInteger)index { return [self candidateTextAtAbsoluteIndex:index emoji:NULL]; }
// #57：comment 开头有纠错标记（lua/quiet_correction_hint.lua），而且这个候选覆盖整串输入。
static BOOL QTWholeInputCorrection(const char *comment, const char *input) {
    if (!comment || !*comment || !input || !*input) return NO;
    NSString *text = [NSString stringWithUTF8String:comment];
    if (!text) return NO;
    QTPinyinCorrectionHint *hint = nil;
    QTPinyinCorrectionStripComment(text, &hint);
    return hint && hint.start == 0 && hint.end == strlen(input);
}
- (NSString *)candidateTextAtAbsoluteIndex:(NSUInteger)index emoji:(BOOL *)emoji {
    RimeApi *api = QTRimeEngine.sharedEngine.api;
    RimeCandidateListIterator iterator = {0};
    NSString *text = nil;
    if (api->candidate_list_from_index(_session, &iterator, (int)index)) {
        if (api->candidate_list_next(&iterator) && iterator.candidate.text) {
            text = @(iterator.candidate.text);
            if (emoji) *emoji = QTIsEmojiComment(iterator.candidate.comment);
        }
        api->candidate_list_end(&iterator);
    }
    return text;
}
- (void)captureCommitKindAtAbsoluteIndex:(NSUInteger)index {
    _skipCommitLearning = NO; _commitIsEmoji = NO; _commitCorrected = NO;
    if (![self hasCurrentSession]) return;
    BOOL emoji = NO;
    NSString *text = [self candidateTextAtAbsoluteIndex:index emoji:&emoji];
    // #42：选中的表情不进学习（不写最近选择、不学相邻词），上屏也不转繁体。
    _commitIsEmoji = emoji;
    if (text) _skipCommitLearning = emoji || [self isLocalToolText:text] || [self isUModeText:text];
    RimeApi *api = QTRimeEngine.sharedEngine.api;
    RimeCandidateListIterator iterator = {0};
    if (api->candidate_list_from_index(_session, &iterator, (int)index)) {
        if (api->candidate_list_next(&iterator))
            _commitCorrected = QTWholeInputCorrection(iterator.candidate.comment, api->get_input(_session));
        api->candidate_list_end(&iterator);
    }
}
- (void)captureCommitKindAtIndex:(NSInteger)index {
    _skipCommitLearning = NO; _commitIsEmoji = NO; _commitCorrected = NO;
    if (![self hasCurrentSession]) return;
    RIME_STRUCT(RimeContext, context);
    if (QTRimeEngine.sharedEngine.api->get_context(_session, &context)) {
        NSInteger chosen = index < 0 ? context.menu.highlighted_candidate_index : index;
        if (chosen >= 0 && chosen < context.menu.num_candidates) {
            NSString *text = context.menu.candidates[chosen].text ? @(context.menu.candidates[chosen].text) : @"";
            _commitIsEmoji = QTIsEmojiComment(context.menu.candidates[chosen].comment);
            _skipCommitLearning = _commitIsEmoji || [self isLocalToolText:text] || [self isUModeText:text];
            _commitCorrected = QTWholeInputCorrection(context.menu.candidates[chosen].comment,
                QTRimeEngine.sharedEngine.api->get_input(_session));
        }
        QTRimeEngine.sharedEngine.api->free_context(&context);
    }
}

- (NSString *)displayText:(NSString *)text {
    if (!QTPreferences.sharedPreferences.traditionalChinese || !text.length) return text;
    // #55：按词转（OpenCC 默认 s2t：头发→頭髮、干部→幹部），引擎和学习始终是简体；
    // 候选显示和上屏都走这里，保证一致。OpenCC 数据缺失时退回逐字转换。
    NSString *converted = [QTChineseConverter convertText:text toTraditional:YES];
    if (converted) return converted;
    NSMutableString *fallback = [text mutableCopy];
    if (CFStringTransform((__bridge CFMutableStringRef)fallback, NULL, CFSTR("Hans-Hant"), false)) return fallback;
    return text;
}

- (void)deactivateServer:(id)sender {
    _active = NO;
    // #70：换输入框以后的退格不算到上一次上屏上；commitComposition 顺带上屏的不计入。
    [QTAccuracyMetrics.sharedMetrics closeDropWindow];
    [QTVoiceInput.sharedInput hostDidDeactivate:self];
    [self cancelShiftTap];
    [self clearRecentUndo];
    _previousModifierFlags = 0;
    _capsLockActive = NO;
    [self finishFragmentsWithClient:sender];
    [self commitComposition:sender];
    [_fragmentLearning reset];
    [_pasteLearning cancelPendingPaste];
    [self hidePalettes];
    [QTRimeEngine.sharedEngine destroySession:_session generation:_sessionGeneration];
    _session = 0;
    _appliedCandidateRules = nil; _appliedScheme = nil; _appliedCustomPhrases = nil;
    _localToolProperty = nil; _clipboardForComposition = nil;
    // #27 G8：窗口没焦点时可能被挪走，回来不再用旧光标位置。
    _hasLastValidAnchor = NO;
    [QTAccuracyMetrics.sharedMetrics flush];
    [super deactivateServer:sender];
}

- (void)inputControllerWillClose {
    [self deactivateServer:self.client];
    [super inputControllerWillClose];
}

- (void)hidePalettes { [_candidatePanel hide]; }

- (void)clearMarkedText:(id<IMKTextInput>)client {
    // Sending an empty mark without an existing composition could delete an
    // ordinary selected range in a client. Only clear our own active mark.
    if (_hasMarkedText) {
        [client setMarkedText:@"" selectionRange:NSMakeRange(0, 0) replacementRange:QTCurrentSelection()];
        _hasMarkedText = NO;
    }
    _preedit = @"";
}

// #45：中文模式下从候选选的英文词、回车原样上屏的字母，记进英文常用词。
// 返回 YES 表示这次不写「最近选择」：打的字母只是英文词的开头时（ag → agent），
// 写了 quiet_rank 选一次就会把它顶到第一，违背「同前缀连选 2 次才第一」。
- (BOOL)recordEnglishCommit:(NSString *)text {
    if (_skipCommitLearning || !_commitInput.length ||
        ![QTPreferences.sharedPreferences.snapshot[QTPreferenceLearningEnabled] boolValue] ||
        ![[QTRimeEngine.sharedEngine schemeForSession:_session] isEqualToString:@"quiet_pinyin"]) return NO;
    NSString *letters = [[_commitInput.lowercaseString stringByReplacingOccurrencesOfString:@"'" withString:@""]
        stringByReplacingOccurrencesOfString:@" " withString:@""];
    if (![QTEnglishMemory isEnglishWord:text]) {
        [QTRimeEngine.sharedEngine clearEnglishStreakForInput:letters];
        return NO;
    }
    BOOL raw = _commitRaw && [text isEqualToString:letters];
    if (raw && QTApplicationIsTerminal(_applicationID)) return NO;
    [QTRimeEngine.sharedEngine recordEnglishText:text input:letters raw:raw];
    NSString *key = [text.lowercaseString stringByReplacingOccurrencesOfString:@" " withString:@""];
    return !raw && letters.length < key.length && [key hasPrefix:letters];
}

#pragma mark - #65 上屏后联想

// 设置开着、没暂停学习、不是安全输入（密码框）、不是终端类 App、不在英文模式。
- (BOOL)associationAllowed {
    NSDictionary *values = QTPreferences.sharedPreferences.snapshot;
    return [values[QTPreferenceAssociationEnabled] boolValue] && [values[QTPreferenceLearningEnabled] boolValue] &&
        !QTSecureInputEnabled() && !QTApplicationIsTerminal(_applicationID) && !_english;
}
// #76：个人词序（lua/quiet_word_order.lua，数据和 #65 联想共用）：记住选词习惯开着、不是安全输入 / 终端 / 英文模式。
- (BOOL)wordOrderAllowed {
    return QTWordOrderEnabled && [QTPreferences.sharedPreferences.snapshot[QTPreferenceLearningEnabled] boolValue] &&
        !QTSecureInputEnabled() && !QTApplicationIsTerminal(_applicationID) && !_english;
}
// 引擎在上屏通知里看这个属性决定学不学、出不出；必须在 Rime 上屏之前设好。
// #76：联想关着但个人词序要用时设 "learn"（只记词序、不出联想）。
- (void)syncAssociationProperty {
    if (![self hasCurrentSession]) return;
    RimeApi *api = QTRimeEngine.sharedEngine.api;
    BOOL wordOrder = [self wordOrderAllowed];
    const char *desired = [self associationAllowed] ? "on" : wordOrder ? "learn" : "off";
    char current[8] = {0};
    api->get_property(_session, "quiet_association", current, sizeof(current));
    if (strcmp(current, desired)) api->set_property(_session, "quiet_association", desired);
    const char *order = wordOrder ? "on" : "off";
    char currentOrder[8] = {0};
    api->get_property(_session, "quiet_word_order", currentOrder, sizeof(currentOrder));
    if (strcmp(currentOrder, order)) api->set_property(_session, "quiet_word_order", order);
}
- (NSArray<NSString *> *)readAssociations {
    if (![self hasCurrentSession]) return nil;
    char buffer[1024] = {0};
    if (!QTRimeEngine.sharedEngine.api->get_property(_session, "quiet_association_candidates", buffer, sizeof(buffer)) || !buffer[0]) return nil;
    NSString *joined = [NSString stringWithUTF8String:buffer];
    return joined.length ? [joined componentsSeparatedByString:@"\t"] : nil;
}
- (void)dismissAssociation {
    _associations = nil;
    _associationSelecting = NO;
    if (!_associationShown) return;
    _associationShown = NO;
    _candidateStrings = @[];
    _candidatePanel.hidesHighlight = NO;
    [_candidatePanel hide];
}
// 宿主自己插了字（标点、数字、空格、回车）、光标可能动了（方向键、点鼠标、⌘ 组合键、换输入框）：
// 联想的上文断开，下一段不和前面连成一对。
- (void)breakAssociationContext {
    [self dismissAssociation];
    // #76：联想关着时个人词序也在记词序，一样要断开。
    if ((![QTPreferences.sharedPreferences.snapshot[QTPreferenceAssociationEnabled] boolValue] && !QTWordOrderEnabled) || ![self hasCurrentSession]) return;
    QTRimeEngine.sharedEngine.api->set_property(_session, "quiet_association_event", "break");
}
// 联想态：平时不画高亮、不标编号（数字、空格、回车照常交给 App），拼音行提示「联想 · Tab 选择」；按 Tab 后画高亮和编号。
- (void)showAssociationsInClient:(id)client {
    NSMutableArray *items = [NSMutableArray array];
    for (NSString *text in _associations) {
        if (items.count == 9) break;
        [items addObject:[[NSAttributedString alloc] initWithString:[self displayText:text]
            attributes:@{QTIndexAttribute: @(items.count), QTTextAttribute: text}]];
    }
    if (!items.count) { [self dismissAssociation]; return; }
    _candidateStrings = items;
    _displayIndices = @[];
    _menuHasMore = NO;
    _candidatePanel.theme = QTPreferences.sharedPreferences.theme;
    _candidatePanel.candidateFontSize = QTPreferences.sharedPreferences.candidateFontSize;
    _candidatePanel.gridMode = NO;
    // 平时：不画高亮，数字、空格、回车都照常交给 App；拼音行提示「Tab 选择」。
    // 按 Tab 后：画高亮，数字键 / 空格 / 回车选，← → 移动。
    _candidatePanel.hidesHighlight = !_associationSelecting;
    _candidatePanel.hidesNumbers = !_associationSelecting;
    NSString *hint = _associationSelecting ? @"联想 · 数字键或空格选择，Esc 退出" : @"联想 · Tab 选择";
    [_candidatePanel showCandidates:items highlightedIndex:0 preedit:hint anchorRect:[self candidateAnchorInClient:client]
                               page:0 hasNextPage:NO];
    _associationShown = YES;
}
// 选了一个联想词：宿主直接上屏（不经过 Rime），告诉引擎，再接着联想下一个。
- (void)pickAssociationAtIndex:(NSUInteger)index client:(id)client {
    if (index >= _associations.count || ![self hasCurrentSession]) return;
    NSString *text = _associations[index];
    [self clearRecentUndo];
    [self finishFragmentsWithClient:client];
    NSString *displayed = [self displayText:text];
    QTEditingOptions spacing = [self editingOptions] & (QTEditingOptionSpaceChineseEnglish | QTEditingOptionSpaceChineseNumber);
    if (![QTTextClientBridge insertText:displayed client:client options:spacing replacingMarked:NO])
        [client insertText:displayed replacementRange:QTCurrentSelection()];
    [self syncAssociationProperty];
    QTRimeEngine.sharedEngine.api->set_property(_session, "quiet_association_event", [@"pick\t" stringByAppendingString:text].UTF8String);
    _associations = [self associationAllowed] ? [self readAssociations] : nil;
    _associationSelecting = NO;
    if (_associations.count) [self showAssociationsInClient:client];
    else [self dismissAssociation];
}

- (void)refreshClient:(id<IMKTextInput>)client {
    if (![self hasCurrentSession]) return;
    RimeApi *api = QTRimeEngine.sharedEngine.api;
    RIME_STRUCT(RimeCommit, commit);
    BOOL committed = NO;
    if (api->get_commit(_session, &commit)) {
        NSString *text = commit.text ? [NSString stringWithUTF8String:commit.text] : nil;
        if (text.length) {
            committed = YES;
            [self clearRecentUndo];
            QTRecentSelectionUndo *undo = [QTRimeEngine.sharedEngine beginRecentSelectionForSession:_session generation:_sessionGeneration text:text];
            NSString *displayed = _commitIsEmoji ? text : [self displayText:text];
            QTEditingOptions spacing = [self editingOptions] & (QTEditingOptionSpaceChineseEnglish | QTEditingOptionSpaceChineseNumber);
            if (![QTTextClientBridge insertText:displayed client:client options:spacing replacingMarked:_hasMarkedText])
                [client insertText:displayed replacementRange:QTCurrentSelection()];
            _hasMarkedText = NO;
            BOOL skipRecent = [self recordEnglishCommit:text];
            [self appendNeuralContext:displayed];
            // #66：quiet_rank 在上屏时写下选中候选的切分「长度\t文字」，文字对得上才用。
            NSString *pattern = nil;
            char patternBuffer[512] = {0};
            if (api->get_property(_session, "quiet_commit_pattern", patternBuffer, sizeof(patternBuffer)) && patternBuffer[0]) {
                NSArray<NSString *> *parts = [@(patternBuffer) componentsSeparatedByString:@"\t"];
                if (parts.count == 2 && [parts[1] isEqualToString:text]) pattern = parts[0];
                api->set_property(_session, "quiet_commit_pattern", "");
            }
            // #92：librime 这次给用户词库哪条 +1（Lua 在上屏通知里写的），上屏后删掉时据此撤掉。文字要对得上。
            char learnedBuffer[1024] = {0};
            if (api->get_property(_session, "quiet_commit_learned", learnedBuffer, sizeof(learnedBuffer)) && learnedBuffer[0]) {
                NSString *learned = @(learnedBuffer);
                NSArray<NSString *> *parts = [learned componentsSeparatedByString:@"\t"];
                if (parts.count == 3 && parts[0].length && [text containsString:parts[0]])
                    [QTRimeEngine.sharedEngine setNativeEntry:learned forRecentSelection:undo];
                api->set_property(_session, "quiet_commit_learned", "");
            }
            // 学习暂停、安全输入时不写最近选择（#66 起和 #57 纠错记忆一致）。
            if (!_skipCommitLearning && !skipRecent && !QTSecureInputEnabled() && [QTPreferences.sharedPreferences.snapshot[QTPreferenceLearningEnabled] boolValue]) [QTRimeEngine.sharedEngine recordSelectedText:text input:_commitInput ?: @"" pattern:pattern session:_session];
            // #57：选的是纠错候选就记下「打错的拼音 → 词」；学习暂停、安全输入、回车原样上屏字母时不写。
            if (_commitCorrected && !_commitRaw && !_skipCommitLearning && !skipRecent && !QTSecureInputEnabled() &&
                [QTPreferences.sharedPreferences.snapshot[QTPreferenceLearningEnabled] boolValue])
                [QTRimeEngine.sharedEngine recordCorrectedText:text input:_commitInput ?: @"" session:_session];
            if (![QTPreferences.sharedPreferences.snapshot[QTPreferenceLearningEnabled] boolValue]) [_fragmentLearning reset];
            else if (!_skipCommitLearning && [[QTRimeEngine.sharedEngine schemeForSession:_session] isEqualToString:@"quiet_pinyin"])
                [_fragmentLearning observeCommittedText:text displayedText:displayed input:_commitInput ?: @"" preedit:_commitPreedit client:client];
            else [_fragmentLearning finishWithClient:client];
            if ([QTRimeEngine.sharedEngine finishRecentSelection:undo]) {
                QTTextCommitToken *host = [QTTextClientBridge captureCommitForText:displayed client:client];
                if (host) {
                    _recentUndo = undo; _recentHostCommit = host; _recentCommitTime = NSProcessInfo.processInfo.systemUptime;
                    _recentCommitDisplayed = displayed; _eventsSinceCommit = 0;
                }
            }
            // #70：选候选上屏的才计入（回车原样上屏字母、v / u 模式不算；失焦等顺带上屏在 commitComposition: 里先丢掉）。
            QTAccuracyMetrics *metrics = [self accuracyMetrics];
            if (metrics && _accuracyPunctuationPick) [metrics notePickAtIndex:_accuracyPunctuationPick - 1 firstScreenCount:_barVisibleCount];
            BOOL toolCommit = _skipCommitLearning && !_commitIsEmoji;
            if (metrics && metrics.hasPendingPick && !_commitRaw && !toolCommit) [metrics noteCommitText:text group:[self accuracyGroup]];
            else [QTAccuracyMetrics.sharedMetrics discardComposition];
        }
        api->free_commit(&commit);
    }
    _accuracyPunctuationPick = 0;
    _commitInput = nil; _commitPreedit = nil; _commitRaw = NO; _skipCommitLearning = NO; _commitIsEmoji = NO; _commitCorrected = NO;
    const char *remaining = api->get_input(_session);
    BOOL composing = remaining && *remaining;
    // #70：组合没上屏就结束了（Esc、删光）：这次的按键和选词作废。
    if (!committed && !composing) [QTAccuracyMetrics.sharedMetrics discardComposition];
    if (!composing) [self applySessionPreferences];
    // #65：刚上屏、组合清空时取引擎给的联想词；其余情况（还在打字、没上屏）不联想。
    _associations = committed && !composing && [self associationAllowed] ? [self readAssociations] : nil;
    _associationSelecting = NO;

    RIME_STRUCT(RimeContext, context);
    if (!api->get_context(_session, &context)) {
        [self clearMarkedText:client];
        _candidateStrings = @[];
        [_candidatePanel hide];
        return;
    }
    const char *rawPreedit = context.composition.preedit;
    _preedit = rawPreedit ? [NSString stringWithUTF8String:rawPreedit] : @"";
    if (_preedit.length) {
        NSUInteger cursor = MIN(QTUTF16Offset(rawPreedit, context.composition.cursor_pos), _preedit.length);
        NSUInteger start = MIN(QTUTF16Offset(rawPreedit, context.composition.sel_start), _preedit.length);
        NSUInteger end = MAX(start, MIN(QTUTF16Offset(rawPreedit, context.composition.sel_end), _preedit.length));
        // Styled clauses like the system input methods. Some hosts (Otty)
        // draw a plain marked string with its first character hidden (#17).
        NSMutableAttributedString *marked = [[NSMutableAttributedString alloc] initWithString:_preedit];
        NSArray *clauses = @[@[@(kTSMHiliteConvertedText), @0, @(start)],
                             @[@(kTSMHiliteSelectedRawText), @(start), @(end - start)],
                             @[@(kTSMHiliteRawText), @(end), @(_preedit.length - end)]];
        for (NSArray *clause in clauses) {
            NSRange range = NSMakeRange([clause[1] unsignedIntegerValue], [clause[2] unsignedIntegerValue]);
            if (!range.length) continue;
            NSDictionary *style = [self respondsToSelector:@selector(markForStyle:atRange:)] ?
                [self markForStyle:[clause[0] integerValue] atRange:range] : nil;
            [marked addAttributes:style ?: @{NSUnderlineStyleAttributeName: @(NSUnderlineStyleSingle)} range:range];
        }
        [client setMarkedText:marked selectionRange:NSMakeRange(cursor, 0) replacementRange:QTCurrentSelection()];
        _hasMarkedText = YES;
    } else {
        [self clearMarkedText:client];
    }

    api->free_context(&context);
    [self presentCandidatesInClient:client];
}

- (NSMutableAttributedString *)displayCandidate:(const RimeCandidate *)candidate position:(NSUInteger)position {
    NSString *text = candidate->text ? @(candidate->text) : @"";
    // #42：表情候选原样显示（[发呆] 不转成 [發呆]），不加释义，标记不当注释显示。
    BOOL emoji = QTIsEmojiComment(candidate->comment);
    // 11-05：微信表情代码有预览时，候选框画「😊  微信」（横条和网格都一样），上屏仍是 text「[微笑]」。
    NSString *preview = emoji ? QTEmojiPreview(candidate->comment) : nil;
    if (preview) return QTWeChatEmojiLabel(preview, text, @{QTIndexAttribute: @(position), QTTextAttribute: text});
    NSMutableAttributedString *display = [[NSMutableAttributedString alloc] initWithString:emoji ? text : [self displayText:text]
        attributes:@{QTIndexAttribute: @(position), QTTextAttribute: text}];
    if (emoji) return display;
    // The grid stays compact like WeChat; English annotations show in the bar.
    NSString *gloss = !_gridMode && QTPreferences.sharedPreferences.showEnglishGlosses ? [QTGlossary.sharedGlossary glossForText:text] : nil;
    if (gloss.length) {
        NSAttributedString *annotation = [[NSAttributedString alloc] initWithString:[@"  " stringByAppendingString:gloss]
            attributes:@{QTIndexAttribute: @(position), QTTextAttribute: text, QTCandidateAnnotationAttribute: @"gloss",
                NSForegroundColorAttributeName: NSColor.secondaryLabelColor,
                NSFontAttributeName: [NSFont systemFontOfSize:MAX(10, QTPreferences.sharedPreferences.candidateFontSize - 4)]}];
        [display appendAttributedString:annotation];
    }
    // #44：引擎给纠错候选的 comment 开头写了宿主专用标记，先拿走，绝不当注释显示。
    QTPinyinCorrectionHint *hint = nil;
    // #71：来源标记在 comment 最后，先拿掉（只有它时 comment 也以 \x1E 开头，纠错解析会把它整个当成纠错标记）。
    NSString *sourceLabel = nil;
    NSString *comment = candidate->comment ? QTStripDebugSource(@(candidate->comment), &sourceLabel) : @"";
    comment = QTPinyinCorrectionStripComment(comment, &hint);
    if (!gloss.length && _localToolProperty.length) {
        if (comment.length) [display appendAttributedString:[[NSAttributedString alloc] initWithString:[@"  " stringByAppendingString:comment]
            attributes:@{QTIndexAttribute: @(position), QTTextAttribute: text, QTCandidateAnnotationAttribute: @"tool",
                NSForegroundColorAttributeName: NSColor.secondaryLabelColor,
                NSFontAttributeName: [NSFont systemFontOfSize:MAX(10, QTPreferences.sharedPreferences.candidateFontSize - 4)]}]];
    }
    // #71：隐藏调试显示开着时，候选后面显示来源小标记（学过、整句、纠错…）。
    if (_debugSources && sourceLabel.length)
        [display appendAttributedString:[[NSAttributedString alloc] initWithString:[@" " stringByAppendingString:sourceLabel]
            attributes:@{QTIndexAttribute: @(position), QTTextAttribute: text, QTCandidateAnnotationAttribute: @"debug",
                NSForegroundColorAttributeName: NSColor.tertiaryLabelColor,
                NSFontAttributeName: [NSFont systemFontOfSize:MAX(9, QTPreferences.sharedPreferences.candidateFontSize - 6)]}]];
    NSAttributedString *pinyinRow = hint ? [self pinyinRowForCorrection:hint] : nil;
    if (pinyinRow) [display addAttribute:QTCandidatePinyinAttribute value:pinyinRow range:NSMakeRange(0, display.length)];
    return display;
}

// #44：纠错候选被高亮时候选框拼音行显示的内容 = preedit 里已选好的中文 + 对齐后的拼音 + 后面剩下的字母。
// 面板自己按高亮切换，方向键移动高亮不用再问引擎。输入框里的 marked text 不变。
- (NSAttributedString *)pinyinRowForCorrection:(QTPinyinCorrectionHint *)hint {
    if (![self hasCurrentSession]) return nil;
    RimeApi *api = QTRimeEngine.sharedEngine.api;
    const char *raw = api->get_input(_session);
    NSString *prefix = @"";
    RIME_STRUCT(RimeContext, context);
    if (hint.start && api->get_context(_session, &context)) {
        const char *preedit = context.composition.preedit;
        NSString *full = preedit ? [NSString stringWithUTF8String:preedit] : nil;
        if (full) prefix = [full substringToIndex:MIN(QTUTF16Offset(preedit, context.composition.sel_start), full.length)];
        api->free_context(&context);
    }
    return QTPinyinCorrectionRow(hint, prefix, raw ? @(raw) : @"");
}

- (void)resetMenuNavigation {
    _menuOffset = 0; [_menuOffsets removeAllObjects];
    _highlightAbsolute = 0; _gridMode = NO; _menuNavigated = NO;
    _highlightBeforeGrid = 0;
}

- (void)presentCandidatesInClient:(id<IMKTextInput>)client {
    RimeApi *api = QTRimeEngine.sharedEngine.api;
    const char *raw = api->get_input(_session);
    NSString *first = [self candidateTextAtAbsoluteIndex:0];
    NSString *key = first ? [NSString stringWithFormat:@"%s\x1f%@", raw ?: "", first] : nil;
    if (!key || ![key isEqualToString:_menuKey]) { _menuKey = key; [self resetMenuNavigation]; }
    NSMutableArray *candidates = [NSMutableArray array];
    NSMutableArray<NSNumber *> *indices = [NSMutableArray array];
    BOOL more = NO;
    NSUInteger limit = _gridMode ? 64 : 9;
    for (int attempt = 0; key && attempt < 2 && !candidates.count; ++attempt) {
        if (attempt) [self resetMenuNavigation];
        RimeCandidateListIterator iterator = {0};
        if (!api->candidate_list_from_index(_session, &iterator, (int)_menuOffset)) continue;
        while (api->candidate_list_next(&iterator)) {
            if (candidates.count == limit) { more = YES; break; }
            if (!iterator.candidate.text || !*iterator.candidate.text) continue;
            [candidates addObject:[self displayCandidate:&iterator.candidate position:candidates.count]];
            [indices addObject:@(iterator.index)];
        }
        api->candidate_list_end(&iterator);
    }
    _candidateStrings = candidates;
    _displayIndices = indices;
    _menuHasMore = more;
    _refreshing = YES;
    _associationShown = NO;
    _candidatePanel.hidesHighlight = NO;
    if (_candidateStrings.count && !_english) {
        NSUInteger position = [indices indexOfObject:@(_highlightAbsolute)];
        _candidatePanel.theme = QTPreferences.sharedPreferences.theme;
        _candidatePanel.candidateFontSize = QTPreferences.sharedPreferences.candidateFontSize;
        _candidatePanel.gridMode = _gridMode;
        // #43：v 模式里数字键是继续输入（v1314），不是选词，所以候选不标 1～9（位置照留）。
        const char *rawInput = api->get_input(_session);
        _candidatePanel.hidesNumbers = rawInput && rawInput[0] == 'v';
        NSRect anchor = [self candidateAnchorInClient:client];
        [_candidatePanel showCandidates:_candidateStrings highlightedIndex:position == NSNotFound ? 0 : position preedit:_preedit
                            anchorRect:anchor page:_menuOffsets.count hasNextPage:more];
        // The panel may clamp the highlight to what fits; Space follows it.
        // #70：首屏 = 横条不翻页、不展开就看得到的。
        if (!_gridMode && !_menuOffset) _barVisibleCount = _candidatePanel.visibleCount;
        NSInteger shown = _candidatePanel.highlightedIndex;
        NSUInteger absolute = shown >= 0 && shown < (NSInteger)indices.count ? indices[shown].unsignedIntegerValue : _menuOffset;
        if (absolute != _highlightAbsolute) { _highlightAbsolute = absolute; [self syncHighlight]; }
    } else if (_associations.count && !_english) {
        [self showAssociationsInClient:client];
    } else {
        [_candidatePanel hide];
    }
    _refreshing = NO;
}

// #27 G8：取候选框锚点。App 给了有效位置就用并记下；不给（不响应、抛异常、
// 零矩形等）就用本输入上下文上一次的有效位置（仍在某块屏幕上才用）；
// 还没有过就放在鼠标所在屏幕下方正中。
- (NSRect)candidateAnchorInClient:(id<IMKTextInput>)client {
    NSRect anchor = NSZeroRect;
    @try {
        if ([(id)client respondsToSelector:@selector(attributesForCharacterIndex:lineHeightRectangle:)])
            [client attributesForCharacterIndex:0 lineHeightRectangle:&anchor];
    } @catch (NSException *exception) {
        anchor = NSZeroRect;
    }
    _candidatePanel.centersOnAnchor = NO;
    if (QTAnchorIsValid(anchor)) {
        _lastValidAnchor = anchor; _hasLastValidAnchor = YES;
        return anchor;
    }
    if (_hasLastValidAnchor && QTAnchorIsValid(_lastValidAnchor)) return _lastValidAnchor;
    _hasLastValidAnchor = NO;
    NSRect fallback = QTFallbackAnchorForMouse(QTMouseLocation());
    _candidatePanel.centersOnAnchor = !NSEqualRects(fallback, NSZeroRect);
    return fallback;
}

- (void)syncHighlight {
    if ([self hasCurrentSession]) QTRimeEngine.sharedEngine.api->highlight_candidate(_session, _highlightAbsolute);
}

- (BOOL)menuExtendsBeyondView {
    return _menuHasMore || _candidatePanel.visibleCount < _displayIndices.count;
}

- (void)scrollMenuBy:(NSUInteger)step highlight:(NSUInteger)absolute {
    [_menuOffsets addObject:@(_menuOffset)];
    _menuOffset += step;
    _highlightAbsolute = absolute;
    _menuNavigated = YES;
    [self syncHighlight];
    [self refreshClient:self.client];
}

// From the bar, going past its end unfolds the grid with the next candidate
// highlighted instead of paging sideways (#20).
// #28：网格按列对齐，第一行放的个数常常比横条少（横条第 9 个会挤到网格第二行
// 开头），所以「横条之后那一个」在网格里会落到第二行第 2 个。展开后以网格实际
// 排版为准：高亮放在网格第二行第一个（第一行之后那一个）。网格只有一行时没有
// 第二行，仍高亮横条之后那一个（它在网格第一行里）。
- (void)expandGridAfterBar {
    _highlightBeforeGrid = _highlightAbsolute;
    _highlightAbsolute = _menuOffset + _candidatePanel.visibleCount;
    _gridMode = YES;
    _menuNavigated = YES;
    [self syncHighlight];
    [self refreshClient:self.client];
    if (!_gridMode || !_candidatePanel.visibleCount) return;
    NSUInteger firstRow = _candidatePanel.firstRowCount;
    if (firstRow && firstRow < _candidatePanel.visibleCount && firstRow < _displayIndices.count) {
        [_candidatePanel setHighlightedIndex:firstRow];
        _highlightAbsolute = _displayIndices[firstRow].unsignedIntegerValue;
        [self syncHighlight];
    }
}

- (void)pageMenu:(NSInteger)delta {
    if (delta > 0 && !_gridMode) {
        if ([self menuExtendsBeyondView]) [self expandGridAfterBar];
        return;
    }
    if (delta < 0 && _gridMode && !_menuOffsets.count) { [self collapseGridRestoringHighlight]; return; }
    if (delta > 0) {
        if (![self menuExtendsBeyondView] || !_candidatePanel.visibleCount) return;
        [self scrollMenuBy:_candidatePanel.visibleCount highlight:_menuOffset + _candidatePanel.visibleCount];
    } else if (_menuOffsets.count) {
        _menuOffset = _menuOffsets.lastObject.unsignedIntegerValue;
        [_menuOffsets removeLastObject];
        _highlightAbsolute = _menuOffset;
        _menuNavigated = YES;
        [self syncHighlight];
        [self refreshClient:self.client];
    }
}

- (void)setGridMode:(BOOL)grid {
    if (_gridMode == grid) return;
    if (grid) _highlightBeforeGrid = _highlightAbsolute;
    _gridMode = grid;
    _menuNavigated = YES;
    [self refreshClient:self.client];
}

- (void)moveMenu:(QTPanelDirection)direction {
    // 没有更多候选时 ↓ 不展开网格，和变灰的 ⌄ 一致（#27 G7）。
    if (!_gridMode && direction == QTPanelDirectionDown) { if ([self menuExtendsBeyondView]) [self setGridMode:YES]; return; }
    if (!_gridMode && direction == QTPanelDirectionUp) return;
    _menuNavigated = YES;
    QTPanelMove result = [_candidatePanel moveHighlight:direction];
    if (result == QTPanelMoveDone) {
        NSInteger shown = _candidatePanel.highlightedIndex;
        if (shown >= 0 && shown < (NSInteger)_displayIndices.count) {
            _highlightAbsolute = _displayIndices[shown].unsignedIntegerValue;
            [self syncHighlight];
        }
    } else if (result == QTPanelMovePastEnd) {
        if (![self menuExtendsBeyondView]) return;
        if (!_gridMode) { [self expandGridAfterBar]; return; }
        // The grid scrolls one row; the bar advances to the next items.
        NSUInteger step = _gridMode ? _candidatePanel.firstRowCount : _candidatePanel.visibleCount;
        [self scrollMenuBy:MAX(1, step) highlight:_menuOffset + _candidatePanel.visibleCount];
    } else if (_menuOffsets.count) {
        NSUInteger target = _menuOffset - 1;
        _menuOffset = _menuOffsets.lastObject.unsignedIntegerValue;
        [_menuOffsets removeLastObject];
        _highlightAbsolute = target;
        [self syncHighlight];
        [self refreshClient:self.client];
    } else if (_gridMode && direction == QTPanelDirectionUp) {
        [self setGridMode:NO];
    }
}

// #36：设置里的翻页键（- = / [ ] / , . / Shift+Tab Tab）换成逐个移动的方向：
// -1 往前一个，+1 往后一个，0 不是这几组键。
- (NSInteger)stepForPageKey:(int)key flags:(NSEventModifierFlags)flags {
    QTPreferences *prefs = QTPreferences.sharedPreferences;
    if (!(flags & NSEventModifierFlagShift)) {
        if ((prefs.pageMinusEqual && key == '-') || (prefs.pageBrackets && key == '[') ||
            (prefs.pageCommaPeriod && key == ',')) return -1;
        if ((prefs.pageMinusEqual && key == '=') || (prefs.pageBrackets && key == ']') ||
            (prefs.pageCommaPeriod && key == '.')) return 1;
    }
    if (prefs.pageTab && key == 0xff09) return (flags & NSEventModifierFlagShift) ? -1 : 1;
    return 0;
}

// #36：网格里 = 等同 →（到可见末尾往下滚一行），- 等同 ←；退到网格第一个之前、
// 又没往下滚过时收起网格并恢复展开前的高亮（#32）。横条里 = 展开网格（#28），- 没反应。
- (void)stepMenu:(NSInteger)delta {
    if (!_gridMode) { [self pageMenu:delta]; return; }
    if (delta > 0) { [self moveMenu:QTPanelDirectionRight]; return; }
    if (_candidatePanel.highlightedIndex <= 0 && !_menuOffsets.count) {
        [self collapseGridRestoringHighlight];
        return;
    }
    [self moveMenu:QTPanelDirectionLeft];
}

// #32：- / [（#36 起是逐个退到网格第一个之前）、PageUp（网格没往下滚过时）、Esc、点 ⌃ 收起网格：高亮回到展开前
// 横条上的那个，而不是留在 #28 展开时放的「网格第二行第一个」（收回横条后它
// 正好是横条最后一个）。用 ↑ 从网格第一行收起不走这里，保持当前高亮。
- (void)collapseGridRestoringHighlight {
    if (!_gridMode) return;
    _highlightAbsolute = _highlightBeforeGrid;
    [self syncHighlight];
    [self setGridMode:NO];
}

// A custom phrase code may contain digits (dz1a); those digits are input.
- (BOOL)digitContinuesCustomCode:(unichar)digit {
    const char *raw = QTRimeEngine.sharedEngine.api->get_input(_session);
    NSString *typed = [NSString stringWithFormat:@"%s%C", raw ?: "", digit];
    for (NSDictionary *phrase in QTPreferences.sharedPreferences.customPhrases)
        if ([phrase[@"code"] hasPrefix:typed]) return YES;
    return NO;
}

- (void)selectAbsoluteCandidate:(NSUInteger)absolute {
    [self cancelShiftTap];
    if (_refreshing || ![self hasCurrentSession]) return;
    [self syncLearningState];
    [self syncAssociationProperty];
    const char *rawInput = QTRimeEngine.sharedEngine.api->get_input(_session);
    _commitInput = rawInput ? [NSString stringWithUTF8String:rawInput] : @"";
    _commitPreedit = _preedit;
    [self captureCommitKindAtAbsoluteIndex:absolute];
    [[self accuracyMetrics] notePickAtIndex:absolute firstScreenCount:_barVisibleCount];
    QTRimeEngine.sharedEngine.api->select_candidate(_session, absolute);
    [self updateLocalToolCandidates];
    [self refreshClient:self.client];
}

- (void)commitComposition:(id)sender {
    // #35：引擎还没好时缓冲的拼音按字母原样上屏；以前没会话就直接 return，缓冲会丢。
    if ([self flushPendingAsTyped:sender]) { [_candidatePanel hide]; return; }
    if (![self hasCurrentSession]) return;
    [self syncLearningState];
    RimeApi *api = QTRimeEngine.sharedEngine.api;
    // Preserve unfinished spelling if the engine cannot produce a conversion.
    const char *input = api->get_input(_session);
    NSString *fallback = input ? [NSString stringWithUTF8String:input] : @"";
    // Focus changes, commands, and raw fallback are not explicit choices.
    [self finishFragmentsWithClient:sender];
    _commitInput = nil; _commitPreedit = nil;
    [QTAccuracyMetrics.sharedMetrics discardComposition]; // #70：顺带上屏不计入
    if (!api->commit_composition(_session) && fallback.length) {
        api->clear_composition(_session);
        [sender insertText:fallback replacementRange:QTCurrentSelection()];
        _hasMarkedText = NO;
    }
    [self updateLocalToolCandidates];
    [self refreshClient:sender];
    [_candidatePanel hide];
    // #65：失焦、点鼠标、⌘ 组合键这类上屏不弹联想，并断开上文。
    [self breakAssociationContext];
}

- (void)cancelShiftTap { _shiftTapArmed = NO; _commandTapArmed = NO; }

- (void)commitUnconvertedComposition:(id)sender {
    [self finishFragmentsWithClient:sender];
    _commitInput = nil; _commitPreedit = nil;
    [QTAccuracyMetrics.sharedMetrics discardComposition]; // #70：原样上屏不计入
    if ([self flushPendingAsTyped:sender]) { [_candidatePanel hide]; return; }
    if (![self hasCurrentSession]) return;
    [self syncLearningState];
    RimeApi *api = QTRimeEngine.sharedEngine.api;
    const char *input = api->get_input(_session);
    if (input && *input) {
        // ExpressEditor Return retains already confirmed Chinese segments and
        // commits the unconfirmed remainder as typed. get_input alone would
        // incorrectly turn a confirmed prefix back into its original pinyin.
        if (!api->process_key(_session, 0xff0d, 0)) {
            [self commitComposition:sender];
            return;
        }
    }
    [self refreshClient:sender];
    [self finishFragmentsWithClient:sender];
    [_candidatePanel hide];
    [self breakAssociationContext];
}

- (void)toggleEnglish:(id)sender {
    id client = [sender isKindOfClass:NSDictionary.class] ? sender[(NSString *)kIMKCommandClientName] : sender;
    if (!client || ![client respondsToSelector:@selector(insertText:replacementRange:)]) client = self.client;
    [self cancelShiftTap];
    [self commitUnconvertedComposition:client];
    _english = !_english;
    if (_applicationID.length) QTApplicationInputModes[_applicationID] = @(_english);
    _lastModeSwitchTime = NSProcessInfo.processInfo.systemUptime;
    _hasModeSwitchTime = YES;
    [_candidatePanel hide];
}

- (void)updateCapsLock:(NSEventModifierFlags)flags client:(id)sender {
    BOOL active = (flags & NSEventModifierFlagCapsLock) != 0;
    if (active == _capsLockActive) return;
    [self cancelShiftTap];
    _capsLockActive = active;
    if (active) [self commitUnconvertedComposition:sender];
    // Caps Lock is a temporary hardware state; it never changes _english.
    // Turning it off restores the user's previous Chinese/English mode.
}

- (BOOL)handleModifierEvent:(NSEvent *)event client:(id)sender {
    NSEventModifierFlags flags = event.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask;
    NSEventModifierFlags previous = _previousModifierFlags;
    _previousModifierFlags = flags;
    [self updateCapsLock:flags client:sender];
    // 长按快捷键（默认 Fn）说话，松开上屏。
    NSString *voiceHotkey = QTPreferences.sharedPreferences.voiceHotkey;
    if (QTVoiceInput.sharedInput.canRecord && ![voiceHotkey isEqualToString:QTVoiceHotkeyOff] &&
        [QTVoiceInput.sharedInput handleFlagsChanged:event hotkey:voiceHotkey host:self]) { [self cancelShiftTap]; return YES; }
    // Optional candidate selection on a lone Command tap; shortcuts still pass
    // through because every keyDown and mixed modifier cancels the pending tap.
    BOOL commandEvent = event.keyCode == kVK_Command || event.keyCode == kVK_RightCommand;
    NSEventModifierFlags commandOnly = NSEventModifierFlagCommand;
    if (commandEvent && QTPreferences.sharedPreferences.commandTapSelection && _candidateStrings.count &&
        !(flags & ~commandOnly) && !(previous & ~commandOnly)) {
        BOOL wasCommand = (previous & commandOnly) != 0, nowCommand = (flags & commandOnly) != 0;
        if (!wasCommand && nowCommand) {
            [self cancelShiftTap];
            _commandTapArmed = YES; _commandTapKeyCode = event.keyCode; _commandTapStarted = event.timestamp;
        } else if (wasCommand && !nowCommand) {
            BOOL choose = _commandTapArmed && _commandTapKeyCode == event.keyCode &&
                event.timestamp >= _commandTapStarted && event.timestamp - _commandTapStarted < 0.35;
            NSUInteger index = event.keyCode == kVK_Command ? 1 : 2;
            [self cancelShiftTap];
            if (choose && index < _candidateStrings.count) { [self candidateSelected:_candidateStrings[index]]; return YES; }
        } else [self cancelShiftTap];
        return NO;
    }
    if (!QTPreferences.sharedPreferences.shiftToggleEnabled) { [self cancelShiftTap]; return NO; }
    BOOL physicalShift = event.keyCode == kVK_Shift || event.keyCode == kVK_RightShift;
    BOOL otherPhysicalModifier = event.keyCode == kVK_Command || event.keyCode == kVK_RightCommand ||
        event.keyCode == kVK_Control || event.keyCode == kVK_RightControl ||
        event.keyCode == kVK_Option || event.keyCode == kVK_RightOption ||
        event.keyCode == kVK_CapsLock || event.keyCode == kVK_Function;
    // IMK can deliver flagsChanged with keyCode 0 (or a non-modifier code).
    // The aggregate Shift transition remains meaningful even without a side.
    // Keep side checks when available so overlapping physical Shifts cannot
    // accidentally become a lone tap. Zero denotes an unknown side here.
    unsigned short shiftSide = physicalShift ? event.keyCode : 0;
    BOOL shiftChanged = ((previous ^ flags) & NSEventModifierFlagShift) != 0;
    BOOL shiftEvent = physicalShift || (!otherPhysicalModifier && shiftChanged);
    NSEventModifierFlags otherModifiers = NSEventModifierFlagCommand | NSEventModifierFlagControl |
        NSEventModifierFlagOption | NSEventModifierFlagCapsLock | NSEventModifierFlagFunction;
    // Duplicate aggregate notifications have no new transition. Do not clear
    // the pending press unless a different physical modifier identifies a chord.
    if (flags == previous && !(flags & otherModifiers) && !otherPhysicalModifier &&
        (!physicalShift || (_shiftTapArmed && _shiftTapKeyCode == shiftSide))) return NO;
    if (!shiftEvent || (flags & otherModifiers) || (previous & otherModifiers)) {
        [self cancelShiftTap];
        return NO;
    }
    BOOL wasDown = (previous & NSEventModifierFlagShift) != 0;
    BOOL isDown = (flags & NSEventModifierFlagShift) != 0;
    if (!wasDown && isDown) {
        _shiftTapArmed = YES;
        _shiftTapKeyCode = shiftSide;
        _shiftTapStarted = event.timestamp;
        _shiftTapKeyDowns = QTKeyDownCount();
        return NO;
    }
    if (wasDown && !isDown) {
        NSTimeInterval duration = event.timestamp - _shiftTapStarted;
        BOOL sameSide = !_shiftTapKeyCode || !shiftSide || shiftSide == _shiftTapKeyCode;
        BOOL toggle = _shiftTapArmed && sameSide && QTKeyDownCount() == _shiftTapKeyDowns &&
            duration >= 0 && duration < 0.35 && (!_hasModeSwitchTime ||
            event.timestamp - _lastModeSwitchTime > 0.1);
        [self cancelShiftTap];
        if (toggle) {
            [self toggleEnglish:sender];
            _lastModeSwitchTime = event.timestamp;
            return YES;
        }
        return NO;
    }
    // A second Shift key can change sides while the aggregate Shift bit stays
    // on. Treat any extra transition conservatively as a chord, never a tap.
    [self cancelShiftTap];
    return NO;
}

- (BOOL)handleMouseDown:(NSEvent *)event client:(id)sender {
    [self cancelShiftTap];
    if (!_hasMarkedText) [self breakAssociationContext];
    [_pasteLearning cancelPendingPaste];
    [self finishFragmentsWithClient:sender];
    if (_hasMarkedText) {
        BOOL inside = NO;
        if ([sender respondsToSelector:@selector(characterIndexForPoint:tracking:inMarkedRange:)]) {
            NSPoint point = event.locationInWindow;
            if (event.window) point = [event.window convertPointToScreen:point];
            NSInteger index = [sender characterIndexForPoint:point tracking:kIMKNearestBoundaryMode inMarkedRange:&inside];
            if (index == NSNotFound) inside = NO;
        }
        if (!inside) [self commitComposition:sender];
    }
    return NO;
}

- (BOOL)mouseDownOnCharacterIndex:(NSUInteger)index coordinate:(NSPoint)point
    withModifier:(NSUInteger)flags continueTracking:(BOOL *)keepTracking client:(id)sender {
    [self cancelShiftTap];
    [self finishFragmentsWithClient:sender];
    if (keepTracking) *keepTracking = NO;
    if (_hasMarkedText) {
        NSRange marked = NSMakeRange(NSNotFound, NSNotFound);
        if ([sender respondsToSelector:@selector(markedRange)]) marked = [sender markedRange];
        BOOL inside = index != NSNotFound && marked.location != NSNotFound &&
            marked.length != NSNotFound && index >= marked.location && index - marked.location <= marked.length;
        if (!inside) [self commitComposition:sender];
    }
    return NO;
}

#pragma mark - #35 引擎准备期间的按键缓冲

// 缓冲按键「原样」的文字：可打印 ASCII 原样，回车换行，Tab 制表；方向键等没有文字。
static NSString *QTPendingTypedText(NSEvent *event) {
    if (event.keyCode == kVK_Return || event.keyCode == kVK_ANSI_KeypadEnter) return @"\n";
    if (event.keyCode == kVK_Tab) return @"\t";
    NSString *characters = event.characters;
    if (characters.length == 1 && [characters characterAtIndex:0] >= 0x20 && [characters characterAtIndex:0] < 0x7f)
        return characters;
    return @"";
}

static BOOL QTPendingIsLetter(NSEvent *event) {
    NSEventModifierFlags modifiers = NSEventModifierFlagShift | NSEventModifierFlagCommand |
        NSEventModifierFlagControl | NSEventModifierFlagOption;
    NSString *characters = event.characters;
    return !(event.modifierFlags & modifiers) && characters.length == 1 &&
        [characters characterAtIndex:0] >= 'a' && [characters characterAtIndex:0] <= 'z';
}

// 不产生文字、但引擎好了以后重放时有意义的键：缓冲起来，不当成「非 ASCII 字符」放行。
static BOOL QTPendingIsNavigationKey(unsigned short keyCode) {
    switch (keyCode) {
        case kVK_Tab: case kVK_LeftArrow: case kVK_RightArrow: case kVK_UpArrow: case kVK_DownArrow:
        case kVK_Home: case kVK_End: case kVK_PageUp: case kVK_PageDown: case kVK_ForwardDelete:
            return YES;
        default:
            return NO;
    }
}

- (NSString *)pendingTypedText {
    NSMutableString *text = [NSMutableString string];
    for (NSEvent *event in _pendingEvents) [text appendString:QTPendingTypedText(event)];
    return text;
}

- (void)showPendingComposition:(id)client {
    NSString *display = [[[self pendingTypedText] stringByReplacingOccurrencesOfString:@"\n" withString:@""]
        stringByReplacingOccurrencesOfString:@"\t" withString:@""];
    if (!display.length) { [self clearMarkedText:client]; return; }
    // 和引擎给的未上屏拼音同一种样子（原样字母，不带 ' 分隔）。
    NSMutableAttributedString *marked = [[NSMutableAttributedString alloc] initWithString:display];
    NSRange range = NSMakeRange(0, display.length);
    NSDictionary *style = [self respondsToSelector:@selector(markForStyle:atRange:)] ?
        [self markForStyle:kTSMHiliteRawText atRange:range] : nil;
    [marked addAttributes:style ?: @{NSUnderlineStyleAttributeName: @(NSUnderlineStyleSingle)} range:range];
    [client setMarkedText:marked selectionRange:NSMakeRange(display.length, 0) replacementRange:QTCurrentSelection()];
    _hasMarkedText = YES;
    _preedit = display;
}

- (void)resetPending {
    [_pendingEvents removeAllObjects];
    _pendingClient = nil;
}

// ⌘ 组合键、切英文、大写锁定、点鼠标、切走、超时、引擎失败：缓冲按字母原样上屏。
- (BOOL)flushPendingAsTyped:(id)client {
    if (!_pendingEvents.count) return NO;
    id target = [client respondsToSelector:@selector(insertText:replacementRange:)] ? client : (_pendingClient ?: self.client);
    NSString *text = [self pendingTypedText];
    [self resetPending];
    if (text.length) {
        [target insertText:text replacementRange:QTCurrentSelection()];
        _hasMarkedText = NO;
        _preedit = @"";
    } else {
        [self clearMarkedText:target];
    }
    [self finishFragmentsWithClient:target];
    return YES;
}

- (void)pendingTimeoutFired {
    if (!_pendingEvents.count || !QTRimeEngine.sharedEngine.isPreparing ||
        QTPendingClock() - _pendingStarted < QTPendingTimeout) return;
    [self flushPendingAsTyped:_pendingClient];
    _pendingGaveUp = YES;
}

// 引擎还在准备时处理一个按键。返回 YES 表示已经处理完，*result 就是 handleEvent: 的返回值；
// 返回 NO 表示照常往下走（缓冲为空时的非字母键等，和引擎在时一样交给 App）。
- (BOOL)handlePendingKeyEvent:(NSEvent *)event client:(id)sender result:(BOOL *)result {
    if (!QTRimeEngine.sharedEngine.isPreparing || _pendingGaveUp) return NO;
    if (_pendingEvents.count && QTPendingClock() - _pendingStarted >= QTPendingTimeout) {
        // 15 秒还没好：按字母上屏，之后的按键照现状放行。
        [self flushPendingAsTyped:sender];
        _pendingGaveUp = YES;
        *result = [self handleEvent:event client:sender];
        return YES;
    }
    NSString *characters = event.characters;
    unichar first = characters.length ? [characters characterAtIndex:0] : 0;
    if (!_pendingEvents.count) {
        BOOL customDigit = NO;
        if (characters.length == 1 && first >= '0' && first <= '9')
            for (NSDictionary *phrase in QTPreferences.sharedPreferences.customPhrases)
                if ([phrase[@"code"] hasPrefix:characters]) { customDigit = YES; break; }
        // 标点：上面的直接插入没接手的（比如紧跟英文字母的逗号），引擎在时由 Rime 出中文标点，
        // 这里也先存着等引擎，免得漏成英文标点。数字、空格、回车照现状交给 App。
        BOOL punctuation = characters.length == 1 && first > 0x20 && first < 0x7f && !isalnum(first) &&
            !(event.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagControl | NSEventModifierFlagOption));
        if (!QTPendingIsLetter(event) && !customDigit && !punctuation) return NO;
        _pendingStarted = QTPendingClock();
        _pendingClient = sender;
        __weak QTInputController *weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(QTPendingTimeout * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [weakSelf pendingTimeoutFired];
        });
    } else if (event.keyCode == kVK_Delete) {
        [_pendingEvents removeLastObject];
        if (_pendingEvents.count) [self showPendingComposition:sender];
        else { [self clearMarkedText:sender]; [self resetPending]; }
        *result = YES;
        return YES;
    } else if (event.keyCode == kVK_Escape) {
        [self resetPending];
        [self clearMarkedText:sender];
        *result = YES;
        return YES;
    } else if (event.keyCode == kVK_Return || event.keyCode == kVK_ANSI_KeypadEnter) {
        BOOL lettersOnly = YES;
        for (NSEvent *pending in _pendingEvents) if (!QTPendingIsLetter(pending)) { lettersOnly = NO; break; }
        if (lettersOnly) {
            // 和引擎在时「没动过候选按回车上屏字母」一样，不用等引擎。
            [self flushPendingAsTyped:sender];
            *result = YES;
            return YES;
        }
    } else if (!QTPendingIsNavigationKey(event.keyCode) && (characters.length != 1 || first > 0x7f)) {
        // 非 ASCII 字符、功能键：同现状，先上屏再交给 App。
        [self flushPendingAsTyped:sender];
        *result = NO;
        return YES;
    }
    if (_pendingEvents.count >= QTPendingKeyLimit) {
        // 超过 64 个键：前面的按字母上屏，这个键从头再来。
        [self flushPendingAsTyped:sender];
        *result = [self handleEvent:event client:sender];
        return YES;
    }
    [_pendingEvents addObject:event];
    [self showPendingComposition:sender];
    *result = YES;
    return YES;
}

- (void)engineDidBecomeReady:(NSNotification *)notification {
    _pendingGaveUp = NO;
    if (!_pendingEvents.count) {
        // 当前激活的输入框顺手建好会话，第一个按键不用再等。
        if (_active && [self ensureSession]) [self applySessionPreferences];
        return;
    }
    NSArray<NSEvent *> *events = [_pendingEvents copy];
    id client = _pendingClient ?: self.client;
    double waited = (QTPendingClock() - _pendingStarted) * 1000;
    [self resetPending];
    double replayStart = QTStartupElapsedMilliseconds();
    if ([self ensureSession]) [self applySessionPreferences];
    // 按原顺序交给同一个 handleEvent:，结果和「先就绪再打字」一样。临时显示的字母
    // 不先清掉：第一个重放的键会用引擎的未上屏拼音替换它，避免闪一下。
    for (NSEvent *event in events) {
        if ([self handleEvent:event client:client]) continue;
        // 本该交给 App 的键（Shift+字母、引擎不处理的空格/回车等）由这里替 App 插入，保证顺序。
        NSString *text = QTPendingTypedText(event);
        if (text.length) {
            [client insertText:text replacementRange:QTCurrentSelection()];
            _hasMarkedText = NO;
        }
    }
    // 重放的旧事件会覆盖修饰键状态，恢复成现在的真实状态。
    NSEventModifierFlags flags = NSEvent.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask;
    _previousModifierFlags = flags;
    _capsLockActive = (flags & NSEventModifierFlagCapsLock) != 0;
    double replayed = QTStartupElapsedMilliseconds() - replayStart;
    QTStartupRecord(@"pending_keys", events.count);
    QTStartupRecord(@"pending_wait_ms", waited);
    QTStartupRecord(@"pending_replay_ms", replayed);
    // 只记个数和毫秒，不记按了什么。
    QTStartupAppendLog(QTRimeEngine.sharedEngine.userDataDirectory, @{@"event": @"pending_replay",
        @"pending_keys": @(events.count), @"pending_wait_ms": @(round(waited)), @"pending_replay_ms": @(round(replayed))});
}

- (void)engineDidFail:(NSNotification *)notification {
    // 引擎失败：缓冲按字母上屏，之后按键照旧放行（ensureSession 失败返回 NO）。
    [self flushPendingAsTyped:_pendingClient];
    _pendingGaveUp = NO;
}

// #92 上屏后删掉 → 回滚这次学习（和微信输入法的行为一样；docs/技术评估/92-上屏后删掉回滚学习.md）。
// 信号：上屏那一刻向输入框读下光标位置、文档长度、光标前后各 32 个字（QTTextClientBridge 的上屏凭证）；
// 退格时再读一遍，三样都没变、刚上屏的字还在光标前，才由输入法自己删掉最后一个字并回滚。读不出来的 App
// （微信、浏览器、终端等光标是 NSNotFound 或读不到字的）上屏时就拿不到凭证，退格照常交给 App，不回滚。
// 凭证只在下一次上屏、换输入框（deactivate）、学习关掉、会话失效、超过 1 小时、或一次没对上的退格时作废；
// 中间的方向键、点鼠标、打了拼音又取消都不作废——光标挪走就对不上，挪回原处、文字没变就还算。
static const NSTimeInterval QTRecentCommitRollbackWindow = 3600;
- (BOOL)rollbackRecentCommitForEvent:(NSEvent *)event client:(id)sender {
    if (!_recentUndo) return NO;
    BOOL backspace = event.type == NSEventTypeKeyDown && event.keyCode == kVK_Delete &&
        !(event.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagControl | NSEventModifierFlagOption | NSEventModifierFlagShift));
    NSTimeInterval age = NSProcessInfo.processInfo.systemUptime - _recentCommitTime;
    if (!backspace) {
        if (age > QTRecentCommitRollbackWindow) [self clearRecentUndo];
        else ++_eventsSinceCommit;
        return NO;
    }
    BOOL immediate = _eventsSinceCommit == 0 && age <= 3.0;
    const char *input = [self hasCurrentSession] ? QTRimeEngine.sharedEngine.api->get_input(_session) : NULL;
    if (age > QTRecentCommitRollbackWindow || ![self hasCurrentSession] || (input && *input) || _hasMarkedText) {
        // 组合里的退格删的是拼音，不是上屏的字；凭证留着，等组合清空后再说。
        if (age > QTRecentCommitRollbackWindow || ![self hasCurrentSession]) [self clearRecentUndo];
        else ++_eventsSinceCommit;
        return NO;
    }
    BOOL confirmed = NO;
    BOOL handled = [QTTextClientBridge deleteBackwardForCommit:_recentHostCommit client:sender confirmed:&confirmed];
    if (confirmed) {
        [QTRimeEngine.sharedEngine rollbackRecentSelection:_recentUndo session:_session generation:_sessionGeneration immediate:immediate];
        [self trimNeuralContextAfterDeletingFrom:_recentCommitDisplayed];
    }
    if (handled) {
        // #41：确认删掉了刚上屏的最后一个字（政绩 → 政），片段链跟着去掉一个字。
        if (confirmed && [QTPreferences.sharedPreferences.snapshot[QTPreferenceLearningEnabled] boolValue])
            [_fragmentLearning observeConfirmedBackspaceInClient:sender];
        else [_fragmentLearning reset];
        [self breakAssociationContext];
        [self clearRecentUndo]; [self cancelShiftTap]; return YES;
    }
    // 没对上（光标挪了、文字变了、换了输入框）：退格交给 App，凭证作废。
    [self clearRecentUndo];
    return NO;
}
// #59 上文跟着去掉被删的那个字。
- (void)trimNeuralContextAfterDeletingFrom:(NSString *)displayed {
    if (!displayed.length || !_neuralContext.length) return;
    NSRange last = [displayed rangeOfComposedCharacterSequenceAtIndex:displayed.length - 1];
    NSString *deleted = [displayed substringWithRange:last];
    if ([_neuralContext hasSuffix:deleted]) [_neuralContext deleteCharactersInRange:NSMakeRange(_neuralContext.length - deleted.length, deleted.length)];
}

- (BOOL)handleEvent:(NSEvent *)event client:(id)sender {
    [QTRimeEngine.sharedEngine noteUserActivity]; // #92 待办的词库回滚等用户停手再做
    [self hasCurrentSession];
    // #65 联想态（用户 11-30 定）：平时只有 Tab 被输入法接手（进入选择），其余键先收起联想，
    // 再照没有联想时一样处理——数字照常打出数字、空格回车照常、Esc 照常交给 App、字母直接开始打拼音。
    // 按 Tab 进入选择后：数字键选第 N 个，空格 / 回车选高亮的，← → / Tab 移动，Esc 退出选择（吃掉），
    // 别的键（字母、标点等）退出联想后照常处理。
    if (_associationShown && event.type == NSEventTypeKeyDown) {
        NSEventModifierFlags held = event.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagControl |
            NSEventModifierFlagOption | NSEventModifierFlagShift);
        NSString *typed = event.characters;
        unichar first = typed.length == 1 ? [typed characterAtIndex:0] : 0;
        if (!held && !_associationSelecting && event.keyCode == kVK_Tab) {
            [self cancelShiftTap];
            _associationSelecting = YES;
            [self showAssociationsInClient:sender];
            return YES;
        }
        if (!held && _associationSelecting) {
            [self cancelShiftTap];
            if (first >= '1' && first <= '9' && (NSUInteger)(first - '1') < _associations.count) {
                [self pickAssociationAtIndex:first - '1' client:sender];
                return YES;
            }
            if (event.keyCode == kVK_Space || event.keyCode == kVK_Return || event.keyCode == kVK_ANSI_KeypadEnter) {
                NSInteger shown = _candidatePanel.highlightedIndex;
                [self pickAssociationAtIndex:shown >= 0 ? (NSUInteger)shown : 0 client:sender];
                return YES;
            }
            if (event.keyCode == kVK_LeftArrow || event.keyCode == kVK_RightArrow || event.keyCode == kVK_Tab) {
                [_candidatePanel moveHighlight:event.keyCode == kVK_LeftArrow ? QTPanelDirectionLeft : QTPanelDirectionRight];
                return YES;
            }
            if (event.keyCode == kVK_Escape) { [self dismissAssociation]; return YES; }
        }
        [self dismissAssociation];
    }
    if (event.type == NSEventTypeKeyDown) [self noteAccuracyIdleKey:event]; // #70 上屏后删除
    if ([self rollbackRecentCommitForEvent:event client:sender]) return YES; // #92 上屏后删掉 → 回滚这次学习
    if (event.type == NSEventTypeFlagsChanged) return [self handleModifierEvent:event client:sender];
    if (event.type == NSEventTypeLeftMouseDown || event.type == NSEventTypeRightMouseDown ||
        event.type == NSEventTypeOtherMouseDown) {
        [self clearNeuralContext];
        [QTAccuracyMetrics.sharedMetrics closeDropWindow]; // #70：点了鼠标，光标可能挪了
        return [self handleMouseDown:event client:sender];
    }
    if (event.type != NSEventTypeKeyDown) return NO;
    [QTVoiceInput.sharedInput handleKeyDown];
    // #37：⌘V 之后又按了别的键：先核对一次（App 可能已经粘贴完、只是还没轮到定时核对），
    // 光标还没动就放弃——这个键之后光标位置不再只是粘贴造成的。
    [_pasteLearning checkPendingPasteBeforeKey];
    // #47：片段链停顿太久（读不准的 App 15 秒）：在这次按键前结束、学掉，接着打的整串就能出来。
    if (_fragmentLearning.isIdle) [self finishFragmentsWithClient:sender];
    static BOOL firstKeyMarked;
    if (!firstKeyMarked) {
        firstKeyMarked = YES;
        QTStartupMarkNow(@"first_key_at_ms");
        QTStartupRecord(@"first_key_engine_ready", QTRimeEngine.sharedEngine.isReady ? 1 : 0);
    }
    [self cancelShiftTap];
    NSEventModifierFlags flags = event.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask;
    _previousModifierFlags = flags;
    [self updateCapsLock:flags client:sender];
    NSEventModifierFlags commandFlags = NSEventModifierFlagCommand | NSEventModifierFlagControl | NSEventModifierFlagOption;
    if (event.keyCode == kVK_Space && (flags & NSEventModifierFlagShift) &&
        !(flags & (commandFlags | NSEventModifierFlagFunction)) && !_capsLockActive) {
        if (!event.isARepeat) {
            [self toggleEnglish:sender];
            _lastModeSwitchTime = event.timestamp;
        }
        return YES;
    }
    if ((flags & commandFlags) || _capsLockActive) {
        [self breakAssociationContext];
        // ⌥退格删一个词、⌘退格删一行、向前删除：链里删了多少不知道，作废。
        if (event.keyCode == kVK_Delete || event.keyCode == kVK_ForwardDelete) [_fragmentLearning reset];
        [self commitComposition:sender];
        // #37：纯 ⌘V 照常交给 App 粘贴；记下光标，稍后读出光标前新出现的文字学词。
        NSString *commandKey = event.charactersIgnoringModifiers.lowercaseString;
        BOOL commandV = commandKey.length ? [commandKey isEqualToString:@"v"] : event.keyCode == kVK_ANSI_V;
        if (commandV && !event.isARepeat &&
            (flags & (commandFlags | NSEventModifierFlagShift)) == NSEventModifierFlagCommand)
            [_pasteLearning observePasteInClient:sender];
        return NO;
    }
    const char *pending = _session ? QTRimeEngine.sharedEngine.api->get_input(_session) : NULL;
    NSString *characters = event.characters;
    if ((!pending || !*pending) && !_hasMarkedText && characters.length <= 1) {
        QTEditingOptions options = [self editingOptions];
        if (!_english) {
            if (!QTPreferences.sharedPreferences.asciiPunctuation) options |= QTEditingOptionChinesePunctuation;
            if (QTPreferences.sharedPreferences.fullWidth) options |= QTEditingOptionFullWidth;
        }
        if (event.keyCode == kVK_Delete && [QTTextClientBridge deleteBackwardInClient:sender options:options]) { [_fragmentLearning reset]; return YES; }
        BOOL pinyinLetter = !_english && characters.length && [characters characterAtIndex:0] >= 'a' && [characters characterAtIndex:0] <= 'z';
        // #65：组合为空时打的不是拼音字母（标点、数字、空格、回车、方向键、退格）：断开联想上文。
        if (!pinyinLetter) [self breakAssociationContext];
        else [self readCursorContextFromClient:sender]; // #77
        BOOL customDigit = NO;
        if (!_english && characters.length == 1 && [characters characterAtIndex:0] >= '0' && [characters characterAtIndex:0] <= '9')
            for (NSDictionary *phrase in QTPreferences.sharedPreferences.customPhrases)
                if ([phrase[@"code"] hasPrefix:characters]) { customDigit = YES; break; }
        if (!pinyinLetter && !customDigit) {
            NSString *literal = (event.keyCode == kVK_Return || event.keyCode == kVK_ANSI_KeypadEnter) ? @"\n" : characters;
            if ([QTTextClientBridge insertText:literal ?: @"" client:sender options:options replacingMarked:NO]) { [self finishFragmentsWithClient:sender]; return YES; }
            if (!_english && [literal isEqualToString:@"/"] && [QTPreferences.sharedPreferences.snapshot[QTPreferenceSlashEnumeration] boolValue]) {
                [sender insertText:@"、" replacementRange:QTCurrentSelection()]; [self finishFragmentsWithClient:sender]; return YES;
            }
        }
    }
    if (_english) return NO;
    BOOL pendingResult = NO;
    if ([self handlePendingKeyEvent:event client:sender result:&pendingResult]) return pendingResult;
    if ((flags & NSEventModifierFlagShift) && characters.length == 1 &&
        [characters characterAtIndex:0] >= 'A' && [characters characterAtIndex:0] <= 'Z') {
        // Shift+letter is a temporary capital, not a mode switch or a new
        // Rime spelling. Finish any Chinese composition, then let the host
        // insert the event's original uppercase character exactly once.
        [self commitComposition:sender];
        return NO;
    }
    // A failed engine must never swallow input. While it is still being
    // prepared, pinyin was buffered above (#35) instead of reaching this line.
    if (![self ensureSession]) return NO;
    [self applySessionPreferences];
    const char *rankingInput = QTRimeEngine.sharedEngine.api->get_input(_session);
    if ((!rankingInput || !*rankingInput) && [QTPreferences.sharedPreferences.snapshot[QTPreferenceLearningEnabled] boolValue])
        [QTRimeEngine.sharedEngine prepareRankingForSession:_session];

    int key = 0;
    switch (event.keyCode) {
        case kVK_Delete: key = 0xff08; break;
        case kVK_ForwardDelete: key = 0xffff; break;
        case kVK_Return: case kVK_ANSI_KeypadEnter: key = 0xff0d; break;
        case kVK_Escape: key = 0xff1b; break;
        case kVK_Tab: key = 0xff09; break;
        case kVK_LeftArrow: key = 0xff51; break;
        case kVK_UpArrow: key = 0xff52; break;
        case kVK_RightArrow: key = 0xff53; break;
        case kVK_DownArrow: key = 0xff54; break;
        case kVK_Home: key = 0xff50; break;
        case kVK_End: key = 0xff57; break;
        case kVK_PageUp: key = 0xff55; break;
        case kVK_PageDown: key = 0xff56; break;
        default: {
            NSString *characters = event.characters;
            if (characters.length != 1 || [characters characterAtIndex:0] > 0x7f) {
                [self commitComposition:sender];
                return NO;
            }
            key = [characters characterAtIndex:0];
        }
    }
    // #70 每字按键数：组合里按的键（含开始组合的字母；选词、翻页、方向、组合里的退格都算）。
    const char *accuracyInput = QTRimeEngine.sharedEngine.api->get_input(_session);
    if ((accuracyInput && *accuracyInput) || (key >= 'a' && key <= 'z')) [[self accuracyMetrics] noteCompositionKey];
    if (_candidateStrings.count && QTPreferences.sharedPreferences.semicolonQuoteSelection &&
        !(flags & NSEventModifierFlagShift) && (key == ';' || key == '\'')) {
        NSUInteger index = key == ';' ? 1 : 2;
        if (index < _candidateStrings.count) [self candidateSelected:_candidateStrings[index]];
        return YES;
    }
    const char *beforeRaw = QTRimeEngine.sharedEngine.api->get_input(_session);
    BOOL localV = beforeRaw && beforeRaw[0] == 'v';
    // #43：正好 v1～v9（符号组）时翻页键照常翻页（= 展开网格、网格里逐个移动）；
    // . 和 , 仍是输入（v1.5 要能打出金额）。其他 v 输入里 - = 都是算式字符。
    BOOL symbolGroup = localV && beforeRaw[1] >= '1' && beforeRaw[1] <= '9' && !beforeRaw[2];
    if (_candidateStrings.count && (!localV || (symbolGroup && key != '.' && key != ','))) {
        // #36：设置里这几组翻页键在网格里逐个移动（stepMenu:），横条里 = 仍展开网格；
        // 物理 PageUp / PageDown 和鼠标滚轮照旧走 pageMenu: 整屏翻。
        NSInteger step = [self stepForPageKey:key flags:flags];
        if (step) { [self stepMenu:step]; return YES; }
    }
    // The bar and grid show their own windows onto the Rime menu, so paging,
    // arrows and selection keys use absolute indices instead of Rime pages.
    if (_candidateStrings.count) {
        switch (key) {
            case 0xff51: [self moveMenu:QTPanelDirectionLeft]; return YES;
            case 0xff53: [self moveMenu:QTPanelDirectionRight]; return YES;
            case 0xff52: [self moveMenu:QTPanelDirectionUp]; return YES;
            case 0xff54: [self moveMenu:QTPanelDirectionDown]; return YES;
            case 0xff55: [self pageMenu:-1]; return YES;
            case 0xff56: [self pageMenu:1]; return YES;
            case ' ': [self selectAbsoluteCandidate:_highlightAbsolute]; return YES;
            case 0xff1b:
                if (_gridMode) { [self collapseGridRestoringHighlight]; return YES; }
                break;
            case 0xff0d:
                // After the user moves through candidates, Return takes the
                // highlighted one; otherwise it keeps committing the letters.
                if (_menuNavigated) { [self selectAbsoluteCandidate:_highlightAbsolute]; return YES; }
                break;
            default:
                if (!localV && key >= '1' && key <= '9' && ![self digitContinuesCustomCode:(unichar)key]) {
                    NSArray<NSNumber *> *numbered = [_candidatePanel numberedIndices];
                    NSUInteger position = (NSUInteger)(key - '1');
                    if (position < numbered.count) [self candidateSelected:_candidateStrings[numbered[position].unsignedIntegerValue]];
                    return YES;
                }
        }
    }
    int modifiers = (flags & NSEventModifierFlagShift) && key != 0xff55 && key != 0xff56 ? 1 : 0;
    const char *rawInput = QTRimeEngine.sharedEngine.api->get_input(_session);
    _commitInput = rawInput ? [NSString stringWithUTF8String:rawInput] : @"";
    _commitPreedit = _commitInput.length ? _preedit : nil;
    // #41：组合为空时的退格交给 App，片段链先按删了一个字记账；向前删除作废。
    BOOL passedBackspace = !_commitInput.length && key == 0xff08 && !modifiers;
    if (!_commitInput.length && key == 0xffff) [_fragmentLearning reset];
    else if (!_commitInput.length && !(key >= 'a' && key <= 'z') && !passedBackspace) [self finishFragmentsWithClient:sender];
    if (key == 0xff1b) [self finishFragmentsWithClient:sender];
    [self captureCommitKindAtIndex:(key >= '1' && key <= '9') ? key - '1' : -1];
    if (localV) _skipCommitLearning = YES;
    // 走到这里的回车没有移动过高亮：express_editor 把字母原样上屏（#45 原样上屏）。
    _commitRaw = key == 0xff0d && _commitInput.length;
    // #70：组合里按标点会把高亮的候选顺带上屏，算一次选词（真上屏了才在 refreshClient: 里记）。
    _accuracyPunctuationPick = _commitInput.length && _candidateStrings.count && !localV && key > ' ' && key < 0x7f &&
        !(key >= 'a' && key <= 'z') && !(key >= '0' && key <= '9') ? _highlightAbsolute + 1 : 0;
    // #92：组合为空的退格要交给 App 了（输入法没核对出删的是刚上屏的字）：先发一个没有处理器认的键（VoidSymbol），
    // 让 librime 把上一次上屏的学习落定。否则 librime 自己的「上屏后 3 秒内第一个键是退格就撤销」会在
    // 读不准的 App、点过鼠标挪了光标时也撤——那时删的不一定是刚上屏的字。
    if (passedBackspace) QTRimeEngine.sharedEngine.api->process_key(_session, 0xffffff, 0);
    BOOL handled = QTRimeEngine.sharedEngine.api->process_key(_session, key, modifiers);
    [self updateLocalToolCandidates];
    [self refreshClient:sender];
    if (passedBackspace && !handled && [QTPreferences.sharedPreferences.snapshot[QTPreferenceLearningEnabled] boolValue])
        [_fragmentLearning observeBackspacePassedToClient:sender];
    else if (!handled) [self finishFragmentsWithClient:sender];
    return handled;
}

- (NSArray *)candidates:(id)sender { return _candidateStrings; }
- (id)composedString:(id)sender { return _preedit; }
- (NSAttributedString *)originalString:(id)sender {
    const char *input = [self hasCurrentSession] ? QTRimeEngine.sharedEngine.api->get_input(_session) : NULL;
    return [[NSAttributedString alloc] initWithString:input ? [NSString stringWithUTF8String:input] : @""];
}

- (NSUInteger)candidateIndexForCallback:(NSAttributedString *)candidate {
    if (!candidate.length) return NSNotFound;
    NSNumber *index = [candidate attribute:QTIndexAttribute atIndex:0 effectiveRange:NULL];
    if (!index) {
        // In a scrolling panel, IMK's visible line number is not the Rime
        // page index. Recover our stable index only from a unique full label.
        NSUInteger matches = 0;
        for (NSAttributedString *item in _candidateStrings) {
            if ([item.string isEqualToString:candidate.string]) {
                index = [item attribute:QTIndexAttribute atIndex:0 effectiveRange:NULL];
                ++matches;
            }
        }
        if (matches != 1) return NSNotFound;
    }
    if (!index || index.unsignedIntegerValue >= _candidateStrings.count) return NSNotFound;
    if (![candidate.string isEqualToString:_candidateStrings[index.unsignedIntegerValue].string]) return NSNotFound;
    return index.unsignedIntegerValue;
}

- (void)candidateSelected:(NSAttributedString *)candidate {
    [self cancelShiftTap];
    if (_refreshing || ![self hasCurrentSession]) return;
    if (_associationShown) {
        NSUInteger picked = [self candidateIndexForCallback:candidate];
        if (picked != NSNotFound) [self pickAssociationAtIndex:picked client:self.client];
        return;
    }
    NSUInteger index = [self candidateIndexForCallback:candidate];
    if (index == NSNotFound || index >= _displayIndices.count) return;
    [self selectAbsoluteCandidate:_displayIndices[index].unsignedIntegerValue];
}

- (void)applyCandidateRule:(NSString *)action atIndex:(NSUInteger)index {
    if (![self hasCurrentSession] || index >= _candidateStrings.count) return;
    [self cancelShiftTap];
    NSString *text = [_candidateStrings[index] attribute:QTTextAttribute atIndex:0 effectiveRange:NULL];
    const char *raw = QTRimeEngine.sharedEngine.api->get_input(_session);
    NSString *input = raw ? @(raw) : @"";
    if (!input.length || !text.length) return;
    NSString *scheme = @"quiet_pinyin";
    if ([action isEqualToString:@"forget"]) {
        [QTRimeEngine.sharedEngine forgetRecentText:text input:input];
        if (index < _displayIndices.count)
            QTRimeEngine.sharedEngine.api->delete_candidate(_session, _displayIndices[index].unsignedIntegerValue);
        QTRimeEngine.sharedEngine.api->clear_composition(_session);
        [self updateLocalToolCandidates]; [self refreshClient:self.client]; return;
    }
    NSMutableArray *rules = [QTPreferences.sharedPreferences.candidateRules mutableCopy];
    NSIndexSet *matching = [rules indexesOfObjectsPassingTest:^BOOL(NSDictionary *rule, NSUInteger idx, BOOL *stop) {
        return [rule[@"scheme"] isEqualToString:scheme] && [rule[@"input"] isEqualToString:input] &&
            ([rule[@"text"] isEqualToString:text] || ([action isEqualToString:@"pin"] && [rule[@"action"] isEqualToString:@"pin"]));
    }];
    [rules removeObjectsAtIndexes:matching];
    if ([@[@"pin", @"hide"] containsObject:action])
        [rules addObject:@{@"scheme": scheme, @"input": input, @"text": text, @"action": action}];
    NSError *error;
    if (![QTPreferences.sharedPreferences applyValues:@{QTPreferenceCandidateRules: rules} error:&error]) { NSBeep(); return; }
    _forceCandidateRuleRefresh = YES;
    [self applySessionPreferences];
    _forceCandidateRuleRefresh = NO;
    [self refreshClient:self.client];
}

- (NSMenu *)menu {
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"Ztype"];
    if (QTRimeEngine.sharedEngine.isPreparing) {
        // #35：引擎准备中只在菜单第一行提示，不弹窗。
        NSMenuItem *preparing = [[NSMenuItem alloc] initWithTitle:@"正在准备…" action:nil keyEquivalent:@""];
        preparing.enabled = NO;
        [menu addItem:preparing];
    }
    // The input menu can open before this client receives a flagsChanged event
    // (for example, after activating with Caps Lock already on). Query the
    // hardware state for display only; opening a menu must not commit input.
    BOOL capsLock = (NSEvent.modifierFlags & NSEventModifierFlagCapsLock) != 0;
    NSString *mode = capsLock ? @"大写锁定" : (_english ? @"英文" : @"中文");
    NSMenuItem *about = [[NSMenuItem alloc] initWithTitle:[NSString stringWithFormat:@"%@ · %@", QTVersionMenuName(NSBundle.mainBundle, QTVersionManifest(NSBundle.mainBundle)), mode] action:nil keyEquivalent:@""];
    about.enabled = NO;
    [menu addItem:about];
    NSString *switchKeys = QTPreferences.sharedPreferences.shiftToggleEnabled ? @"Shift / ⇧空格" : @"⇧空格";
    NSString *switchTitle = [NSString stringWithFormat:@"切换到%@（%@）", _english ? @"中文" : @"英文", switchKeys];
    NSMenuItem *toggle = [[NSMenuItem alloc] initWithTitle:switchTitle
        action:@selector(toggleEnglish:) keyEquivalent:@""];
    toggle.target = self;
    [menu addItem:toggle];
    [menu addItem:NSMenuItem.separatorItem];
    NSArray *options = @[@[@"英文标点", QTPreferenceASCIIPunctuation], @[@"全角字符", QTPreferenceFullWidth],
                        @[@"繁体输出", QTPreferenceTraditionalChinese], @[@"英文释义", QTPreferenceShowEnglishGlosses]];
    NSDictionary *values = QTPreferences.sharedPreferences.snapshot;
    for (NSArray *option in options) {
        NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:option[0] action:@selector(togglePreference:) keyEquivalent:@""];
        item.target = self; item.representedObject = option[1];
        item.state = [values[option[1]] boolValue] ? NSControlStateValueOn : NSControlStateValueOff;
        [menu addItem:item];
    }
    [menu addItem:NSMenuItem.separatorItem];
    for (NSArray *entry in @[@[@"所选文字转为繁体", @YES], @[@"所选文字转为简体", @NO]]) {
        NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:entry[0] action:@selector(convertSelection:) keyEquivalent:@""];
        item.target = self; item.representedObject = entry[1]; [menu addItem:item];
    }
    NSMenuItem *history = [[NSMenuItem alloc] initWithTitle:@"本机剪贴板…" action:@selector(openClipboardHistory:) keyEquivalent:@""];
    history.target = self; [menu addItem:history];
    NSMenuItem *ai = [[NSMenuItem alloc] initWithTitle:@"翻译与润色…" action:@selector(openAI:) keyEquivalent:@""];
    ai.target = self; [menu addItem:ai];
    NSMenuItem *speech = [[NSMenuItem alloc] initWithTitle:@"语音输入…" action:@selector(openSpeech:) keyEquivalent:@""];
    speech.target = self; [menu addItem:speech];
    NSMenuItem *settings = [[NSMenuItem alloc] initWithTitle:@"设置…" action:@selector(openPreferences:) keyEquivalent:@""];
    settings.target = self; [menu addItem:settings];
    return menu;
}

- (void)togglePreference:(id)sender {
    NSMenuItem *item = [sender isKindOfClass:NSMenuItem.class] ? sender :
        ([sender isKindOfClass:NSDictionary.class] ? sender[(NSString *)kIMKCommandMenuItemName] : nil);
    if (!item) return;
    NSString *key = item.representedObject;
    if (![key isKindOfClass:NSString.class]) return;
    [self commitComposition:self.client];
    NSError *error;
    if (![QTPreferences.sharedPreferences applyValues:@{key: [QTPreferences.sharedPreferences.snapshot[key] boolValue] ? @NO : @YES} error:&error]) {
        NSAlert *alert = [NSAlert new]; alert.messageText = @"设置未保存"; alert.informativeText = error.localizedDescription; [alert runModal];
    }
    [self applySessionPreferences];
}
- (void)convertSelection:(id)sender {
    NSMenuItem *item = [sender isKindOfClass:NSMenuItem.class] ? sender :
        ([sender isKindOfClass:NSDictionary.class] ? sender[(NSString *)kIMKCommandMenuItemName] : nil);
    if (!item) return;
    [self commitComposition:self.client]; [self cancelShiftTap];
    [QTTextClientBridge convertSelectionInClient:self.client traditional:[item.representedObject boolValue]];
}
- (void)openClipboardHistory:(id)sender {
    [self commitComposition:self.client]; [self cancelShiftTap];
    [NSApp sendAction:@selector(showQuietTypeClipboardHistory:) to:NSApp.delegate from:self];
}
- (void)openAI:(id)sender {
    [self commitComposition:self.client]; [self cancelShiftTap];
    NSString *selected = @"";
    @try {
        if ([self.client respondsToSelector:@selector(selectedRange)] && [self.client respondsToSelector:@selector(attributedSubstringFromRange:)]) {
            NSRange range = [self.client selectedRange];
            if (range.location != NSNotFound && range.length > 0 && range.length <= 8000) {
                NSAttributedString *value = [self.client attributedSubstringFromRange:range];
                if (value.length == range.length) selected = value.string;
            }
        }
    } @catch (NSException *exception) { selected = @""; }
    [NSApp sendAction:@selector(showQuietTypeAI:) to:NSApp.delegate from:selected];
}
#pragma mark - 语音输入（QTVoiceInputHost）

- (void)voiceInputWillStart {
    [self cancelShiftTap];
    [self commitComposition:self.client];
}
- (NSRect)voiceInputAnchorRect { return [self candidateAnchorInClient:self.client]; }
- (void)voiceInputInsertText:(NSString *)text {
    id client = self.client;
    if (!text.length || ![client respondsToSelector:@selector(insertText:replacementRange:)]) return;
    [self clearRecentUndo];
    [_fragmentLearning reset];
    [client insertText:[self displayText:text] replacementRange:NSMakeRange(NSNotFound, 0)];
}
- (NSArray<NSString *> *)voiceInputLexicon {
    QTPreferences *preferences = QTPreferences.sharedPreferences;
    if (!preferences.voiceLexiconCorrection) return @[];
    NSString *directory = QTRimeEngine.sharedEngine.userDataDirectory;
    NSString *choices = directory.length ? [directory stringByAppendingPathComponent:@"quiettype_choices.json"] : nil;
    return QTVoiceLexicon(choices, preferences.customPhrases, 2000);
}

- (void)openSpeech:(id)sender {
    [self commitComposition:self.client]; [self cancelShiftTap];
    [NSApp sendAction:@selector(showQuietTypeSpeech:) to:NSApp.delegate from:self];
}
- (void)openPreferences:(id)sender {
    [self commitComposition:self.client];
    [self cancelShiftTap];
    [NSApp sendAction:@selector(showQuietTypePreferences:) to:NSApp.delegate from:self];
}
@end
