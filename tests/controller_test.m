// Headless controller contract test: real librime, fake IMK transport/panel.
// It does NOT assert compatibility with actual applications or draw any UI.
#import <Cocoa/Cocoa.h>
#import <InputMethodKit/InputMethodKit.h>
#import <Carbon/Carbon.h>
#import "../src/QTRimeEngine.h"
#import "../src/QTGlossary.h"
#import "../src/QTCandidatePanel.h"
#import "../src/QTPreferences.h"

@interface QTMockIMKInputController : NSObject
@property(nonatomic, strong) id client;
- (id)initWithServer:(id)server delegate:(id)delegate client:(id)client;
- (void)activateServer:(id)sender;
- (NSDictionary *)markForStyle:(NSInteger)style atRange:(NSRange)range;
- (void)deactivateServer:(id)sender;
- (void)inputControllerWillClose;
@end
@implementation QTMockIMKInputController
- (id)initWithServer:(id)server delegate:(id)delegate client:(id)client {
    self = [super init];
    if (self) {
        _client = client;
        NSString *directory = [QTRimeEngine.sharedEngine.userDataDirectory stringByAppendingPathComponent:@"test-preferences"];
        NSCAssert(directory.length, @"Tests require a disposable initialized engine profile");
        [QTPreferences setSharedPreferences:[[QTPreferences alloc] initWithDirectory:directory error:NULL]];
    }
    return self;
}
- (void)activateServer:(id)sender {}
- (void)deactivateServer:(id)sender {}
- (void)inputControllerWillClose {}
- (NSDictionary *)markForStyle:(NSInteger)style atRange:(NSRange)range { return nil; }
@end

@interface QTMockCandidates : NSObject
@property(nonatomic) CGFloat candidateFontSize;
@property(nonatomic, copy) NSString *theme;
@property(nonatomic, copy) void (^ruleHandler)(NSUInteger, NSString *);
@property(nonatomic, copy) void (^selectionHandler)(NSUInteger);
@property(nonatomic, copy) void (^pageHandler)(NSInteger);
@property(nonatomic, strong) NSArray *data;
@property(nonatomic) BOOL visible;
@property(nonatomic) NSInteger highlightedIndex;
@property(nonatomic) NSInteger page;
@property(nonatomic) BOOL hasNextPage;
@property(nonatomic) NSRect anchor;
// #28：模拟真实面板「横条放得下几个」和「网格第一行放几个」不一样；0 表示全部放一行。
@property(nonatomic) NSUInteger barLimit;
@property(nonatomic) NSUInteger gridFirstRow;
@property(nonatomic) BOOL centersOnAnchor;
@property(nonatomic) BOOL hidesNumbers; // #43
@property(nonatomic) BOOL hidesHighlight; // #65
@property(nonatomic, copy) NSString *preedit; // #65
- (void)showCandidates:(NSArray *)candidates highlightedIndex:(NSInteger)highlighted preedit:(NSString *)preedit
            anchorRect:(NSRect)anchor page:(NSInteger)page hasNextPage:(BOOL)hasNext;
- (void)hide;
@property(nonatomic) BOOL gridMode;
@property(nonatomic, copy) void (^gridHandler)(BOOL);
@property(nonatomic, readonly) NSUInteger visibleCount;
@property(nonatomic, readonly) NSUInteger firstRowCount;
- (void)setHighlightedIndex:(NSInteger)index;
- (QTPanelMove)moveHighlight:(QTPanelDirection)direction;
- (NSArray<NSNumber *> *)numberedIndices;
@end
static __weak QTMockCandidates *QTTestPanel;
@implementation QTMockCandidates
- (id)init { self = [super init]; if (self) QTTestPanel = self; return self; }
- (void)showCandidates:(NSArray *)candidates highlightedIndex:(NSInteger)highlighted preedit:(NSString *)preedit
            anchorRect:(NSRect)anchor page:(NSInteger)page hasNextPage:(BOOL)hasNext {
    _preedit = preedit; _data = candidates; _highlightedIndex = highlighted; _page = page; _hasNextPage = hasNext; _visible = YES; _anchor = anchor;
}
- (void)hide { _visible = NO; }
// The mock shows every candidate in one row, like a wide compact bar.
- (NSUInteger)visibleCount {
    if (!_visible) return 0;
    return !_gridMode && _barLimit ? MIN(_barLimit, _data.count) : _data.count;
}
- (NSUInteger)firstRowCount { return _gridMode && _gridFirstRow ? MIN(_gridFirstRow, self.visibleCount) : self.visibleCount; }
- (void)setHighlightedIndex:(NSInteger)index { if (index >= 0 && index < (NSInteger)self.visibleCount) _highlightedIndex = index; }
- (QTPanelMove)moveHighlight:(QTPanelDirection)direction {
    // #32：设了 gridFirstRow 时，网格里 ↑ 按行走：第一行再往上是 BeforeStart。
    if (_gridMode && _gridFirstRow && direction == QTPanelDirectionUp) {
        if (_highlightedIndex < (NSInteger)self.firstRowCount) return QTPanelMoveBeforeStart;
        _highlightedIndex = MAX(0, _highlightedIndex - (NSInteger)self.firstRowCount);
        return QTPanelMoveDone;
    }
    BOOL forward = direction == QTPanelDirectionRight || direction == QTPanelDirectionDown;
    NSInteger next = _highlightedIndex + (forward ? 1 : -1);
    if (next < 0) return QTPanelMoveBeforeStart;
    if (next >= (NSInteger)self.visibleCount) return QTPanelMovePastEnd;
    _highlightedIndex = next;
    return QTPanelMoveDone;
}
- (NSArray<NSNumber *> *)numberedIndices {
    NSMutableArray *indices = [NSMutableArray array];
    for (NSUInteger i = 0; i < _data.count; ++i) [indices addObject:@(i)];
    return indices;
}
@end

// Framework declarations have already been imported. Only the controller's
// implementation is compiled against these test transport substitutes.
#define IMKInputController QTMockIMKInputController
#define QTCandidatePanel QTMockCandidates
#import "../src/QTVoiceInput.m"
#import "../src/QTVoicePhrases.m"
#import "../src/QTAccuracyMetrics.m"
#import "../src/QTInputController.m"
#undef QTCandidatePanel
#undef IMKInputController

@interface QTClient : NSObject
@property(nonatomic, strong) NSMutableString *committed;
@property(nonatomic, copy) NSString *marked;
@property(nonatomic) NSUInteger inserts;
- (void)insertText:(id)text replacementRange:(NSRange)range;
- (void)setMarkedText:(id)text selectionRange:(NSRange)selection replacementRange:(NSRange)range;
- (NSRange)selectedRange;
- (NSAttributedString *)attributedSubstringFromRange:(NSRange)range;
@end
@implementation QTClient
- (id)init { self = [super init]; if (self) { _committed = [NSMutableString string]; _marked = @""; } return self; }
- (void)insertText:(id)text replacementRange:(NSRange)range {
    [_committed appendString:[text isKindOfClass:NSAttributedString.class] ? [text string] : text];
    _marked = @""; ++_inserts;
}
- (void)setMarkedText:(id)text selectionRange:(NSRange)selection replacementRange:(NSRange)range {
    _marked = [text isKindOfClass:NSAttributedString.class] ? [text string] : text;
    NSCAssert(selection.location <= _marked.length, @"Caret must use valid UTF-16 position");
}
- (NSRange)selectedRange { return NSMakeRange(_committed.length + _marked.length, 0); }
- (NSAttributedString *)attributedSubstringFromRange:(NSRange)range {
    NSString *document = [_committed stringByAppendingString:_marked];
    if (range.location == NSNotFound || range.location > document.length || range.length > document.length - range.location)
        return nil;
    return [[NSAttributedString alloc] initWithString:[document substringWithRange:range]];
}
@end

static BOOL sendKey(QTInputController *controller, QTClient *client, NSString *text, unsigned short code, NSEventModifierFlags modifiers) {
    NSEvent *event = [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint modifierFlags:modifiers
        timestamp:0 windowNumber:0 context:nil characters:text charactersIgnoringModifiers:text isARepeat:NO keyCode:code];
    return [controller handleEvent:event client:client];
}
// Escape folds an open grid first; repeat until the composition is gone.
static __attribute__((unused)) void QTTestCancel(QTInputController *controller, QTClient *client) {
    for (NSUInteger i = 0; i < 3 && client.marked.length; ++i)
        [controller handleEvent:[NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint modifierFlags:0 timestamp:0
            windowNumber:0 context:nil characters:@"" charactersIgnoringModifiers:@"" isARepeat:NO keyCode:kVK_Escape] client:client];
}
static void QTTestTypeText(QTInputController *controller, QTClient *client, NSString *text) {
    for (NSUInteger i = 0; i < text.length; ++i)
        NSCAssert(sendKey(controller, client, [text substringWithRange:NSMakeRange(i, 1)], kVK_ANSI_A, 0), @"Pinyin accepted");
}

// #27 G8：能设置光标行矩形的客户端；respondsToLine 为假时假装不实现这个方法，
// throwsOnLine 为真时调用抛异常（模拟对方 App 卡死）。
@interface QTLineRectClient : QTClient
@property(nonatomic) NSRect lineRect;
@property(nonatomic) BOOL respondsToLine;
@property(nonatomic) BOOL throwsOnLine;
@end
@implementation QTLineRectClient
- (BOOL)respondsToSelector:(SEL)selector {
    if (selector == @selector(attributesForCharacterIndex:lineHeightRectangle:)) return _respondsToLine;
    return [super respondsToSelector:selector];
}
- (NSDictionary *)attributesForCharacterIndex:(NSUInteger)index lineHeightRectangle:(NSRect *)rect {
    if (_throwsOnLine) [NSException raise:NSPortTimeoutException format:@"simulated hung client"];
    if (rect) *rect = _lineRect;
    return @{};
}
@end

static NSPoint QTTestMousePoint;
static NSPoint QTTestMouseLocation(void) { return QTTestMousePoint; }

static NSRect QTTestShowAnchor(QTInputController *controller, QTClient *client) {
    QTTestTypeText(controller, client, @"nihao");
    NSCAssert(QTTestPanel.visible, @"Candidates are shown");
    NSRect anchor = QTTestPanel.anchor;
    QTTestCancel(controller, client);
    return anchor;
}

// #27 G8：App 不告诉光标位置时，用本输入上下文上一次的有效位置；
// 从没有过就放在鼠标所在屏幕可见区下方正中（离底边 1/4 高，水平居中）。
static __attribute__((unused)) void QTTestAnchorFallback(void) {
    NSCAssert(!QTAnchorIsValid(NSZeroRect) && !QTAnchorIsValid(NSMakeRect(0, 0, 0, 17)) &&
              !QTAnchorIsValid(NSMakeRect(NAN, 300, 0, 17)) && !QTAnchorIsValid(NSMakeRect(300, INFINITY, 0, 17)) &&
              !QTAnchorIsValid(NSMakeRect(-1e7, -1e7, 0, 17)), @"Zero, NaN, infinite and off-screen line rects are invalid");
    NSScreen *screen = NSScreen.screens.firstObject;
    if (!screen) { printf("SKIP: #27 G8 anchor fallback needs a screen\n"); return; }
    NSRect frame = screen.frame;
    NSRect caret = NSMakeRect(NSMinX(frame) + 120, NSMinY(frame) + 400, 0, 17);
    NSCAssert(QTAnchorIsValid(caret), @"A zero-width on-screen insertion point is valid");
    NSCAssert(QTAnchorIsValid(NSMakeRect(NSMinX(frame) + 120, NSMinY(frame) + 400, 0, 0)), @"An on-screen point is valid");

    NSPoint (*savedMouse)(void) = QTMouseLocation;
    QTMouseLocation = QTTestMouseLocation;
    QTTestMousePoint = NSMakePoint(NSMidX(frame), NSMidY(frame));
    NSRect visible = screen.visibleFrame;
    NSRect expected = NSMakeRect(NSMidX(visible), NSMinY(visible) + round(NSHeight(visible) / 4), 0, 0);

    QTLineRectClient *client = [QTLineRectClient new];
    client.respondsToLine = YES;
    QTInputController *controller = [[QTInputController alloc] initWithServer:nil delegate:nil client:client];
    [controller activateServer:client];

    // 第一次就没有位置：鼠标屏幕下方正中，居中放置。
    client.lineRect = NSZeroRect;
    NSCAssert(NSEqualRects(QTTestShowAnchor(controller, client), expected) && QTTestPanel.centersOnAnchor,
              @"Without any valid position the panel goes to the bottom middle of the mouse's screen");
    // 有效位置照常用，左对齐。
    client.lineRect = caret;
    NSCAssert(NSEqualRects(QTTestShowAnchor(controller, client), caret) && !QTTestPanel.centersOnAnchor,
              @"A valid caret line is used as is");
    // 之后各种无效：用上一次的有效位置。
    client.lineRect = NSZeroRect;
    NSCAssert(NSEqualRects(QTTestShowAnchor(controller, client), caret) && !QTTestPanel.centersOnAnchor,
              @"A zero rect reuses the last valid position");
    client.lineRect = NSMakeRect(0, 0, 0, 17);
    NSCAssert(NSEqualRects(QTTestShowAnchor(controller, client), caret), @"An origin-only line rect reuses the last valid position");
    client.lineRect = NSMakeRect(-1e7, -1e7, 0, 17);
    NSCAssert(NSEqualRects(QTTestShowAnchor(controller, client), caret), @"An off-screen line rect reuses the last valid position");
    client.respondsToLine = NO;
    NSCAssert(NSEqualRects(QTTestShowAnchor(controller, client), caret), @"A client without line rects reuses the last valid position");
    client.respondsToLine = YES; client.throwsOnLine = YES;
    NSCAssert(NSEqualRects(QTTestShowAnchor(controller, client), caret), @"A throwing client reuses the last valid position");
    client.throwsOnLine = NO;

    // 焦点离开后清掉，回来又没有位置：回到鼠标屏幕兜底。
    [controller deactivateServer:client];
    [controller activateServer:client];
    client.lineRect = NSZeroRect;
    NSCAssert(NSEqualRects(QTTestShowAnchor(controller, client), expected) && QTTestPanel.centersOnAnchor,
              @"Focus loss forgets the last position");

    // 另一个输入上下文（新控制器）不继承别处的位置。
    client.lineRect = caret;
    QTTestShowAnchor(controller, client);
    QTLineRectClient *other = [QTLineRectClient new];
    other.respondsToLine = YES;
    QTInputController *second = [[QTInputController alloc] initWithServer:nil delegate:nil client:other];
    [second activateServer:other];
    NSCAssert(NSEqualRects(QTTestShowAnchor(second, other), expected), @"Last positions are per input context");
    [second deactivateServer:other];
    [controller deactivateServer:client];
    QTMouseLocation = savedMouse;
    printf("PASS: #27 G8 candidate anchor fallback (last valid position, mouse screen bottom middle)\n");
}

static NSString *QTOriginalCandidate(NSAttributedString *candidate) {
    NSString *original = [candidate attribute:@"QuietTypeCandidateText" atIndex:0 effectiveRange:NULL];
    NSCAssert([original isKindOfClass:NSString.class] && original.length, @"Display candidates retain original Chinese text");
    return original;
}

static void QTVerifyCandidateLabels(NSArray<NSAttributedString *> *candidates, QTGlossary *glossary) {
    for (NSUInteger i = 0; i < candidates.count; ++i) {
        NSAttributedString *candidate = candidates[i];
        NSString *original = QTOriginalCandidate(candidate);
        NSNumber *index = [candidate attribute:@"QuietTypeCandidateIndex" atIndex:0 effectiveRange:NULL];
        NSCAssert(index && index.unsignedIntegerValue == i, @"Labels retain the displayed page's original numeric positions");
        NSCAssert([candidate.string hasPrefix:original], @"Chinese remains first in a decorated label");
        // The grid stays compact and omits glosses; the bar shows them.
        NSString *gloss = QTTestPanel.gridMode ? nil : [glossary glossForText:original];
        if (gloss.length) {
            NSCAssert([candidate.string containsString:gloss], @"The inline gloss is the one for this exact Chinese candidate");
            NSCAssert([candidate attribute:NSForegroundColorAttributeName atIndex:original.length effectiveRange:NULL] != nil,
                      @"English annotation carries a separate text color");
            // #27 G4：释义段带标签，面板据此截断；字号最小 10。
            NSCAssert([[candidate attribute:QTCandidateAnnotationAttribute atIndex:candidate.length - 1 effectiveRange:NULL] isEqual:@"gloss"] &&
                      ![candidate attribute:QTCandidateAnnotationAttribute atIndex:0 effectiveRange:NULL],
                      @"英文释义段（只有释义段）带 gloss 标签");
            NSFont *font = [candidate attribute:NSFontAttributeName atIndex:candidate.length - 1 effectiveRange:NULL];
            NSCAssert(font.pointSize == MAX(10, QTPreferences.sharedPreferences.candidateFontSize - 4), @"释义字号 = 候选字号 − 4，最小 10");
        } else {
            NSCAssert([candidate.string isEqualToString:original], @"Unknown words remain unchanged instead of receiving guessed translations");
        }
    }
}

static void QTTestGlossaryLookup(NSString *profile) {
    QTGlossary *fixture = [[QTGlossary alloc] initWithEntries:@{
        @"复盘": @"retrospective; game review",
        @"权限": @"permission",
        @"全县": @"the whole county"
    }];
    NSCAssert(fixture.entryCount == 3, @"All exact entries are available");
    NSCAssert([[fixture glossForText:@"复盘"] isEqualToString:@"retrospective; game review"], @"Exact Chinese word lookup");
    NSCAssert(![fixture glossForText:@"付盘"], @"An unknown homophone must not inherit the gloss for 复盘");
    NSCAssert([[fixture glossForText:@"权限"] isEqualToString:@"permission"] &&
              [[fixture glossForText:@"全县"] isEqualToString:@"the whole county"], @"Different known homophones retain their own meanings");
    NSCAssert(![fixture glossForText:@"fupan"] && ![fixture glossForText:@"quanxian"], @"Pinyin is never used as a translation key");
    NSCAssert(![fixture glossForText:@"不存在的词条_QuietType_Test_9A73"], @"Unknown text has no fabricated gloss");
    QTGlossary *missing = [[QTGlossary alloc] initWithContentsOfURL:
        [NSURL fileURLWithPath:[profile stringByAppendingPathComponent:@"does-not-exist.json"]]];
    NSCAssert(missing.entryCount == 0 && ![missing glossForText:@"复盘"], @"Missing resource produces a usable empty glossary");
    NSString *badPath = [profile stringByAppendingPathComponent:@"malformed-glossary.json"];
    [@"{not valid JSON" writeToFile:badPath atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    QTGlossary *malformed = [[QTGlossary alloc] initWithContentsOfURL:[NSURL fileURLWithPath:badPath]];
    NSCAssert(malformed.entryCount == 0 && ![malformed glossForText:@"复盘"], @"Malformed resource also fails open");
}

static void QTTestFupanCommitPaths(QTInputController *controller, QTClient *client, QTGlossary *glossary, BOOL expectGlosses) {
    for (NSUInteger path = 0; path < 3; ++path) {
        QTTestTypeText(controller, client, @"fupan");
        NSArray<NSAttributedString *> *candidates = [controller candidates:client];
        QTVerifyCandidateLabels(candidates, glossary);
        NSCAssert(candidates.count && [QTOriginalCandidate(candidates[0]) isEqualToString:@"复盘"], @"fupan resolves to 复盘 first");
        NSAttributedString *candidate = candidates[0];
        NSCAssert(![client.marked containsString:@"retrospective"] && ![client.marked containsString:@"game review"],
                  @"English labels never enter the client's marked composition");
        if (expectGlosses) {
            NSCAssert([candidate.string containsString:@"retrospective"] && [candidate.string containsString:@"game review"],
                      @"复盘 has both work and board-game senses in its inline English gloss");
        } else {
            NSCAssert([candidate.string isEqualToString:@"复盘"], @"Missing glossary preserves the normal Chinese candidate");
        }
        NSUInteger start = client.committed.length;
        if (path == 0) QTTestPanel.selectionHandler(0);
        else if (path == 1) sendKey(controller, client, @" ", kVK_Space, 0);
        else sendKey(controller, client, @"1", kVK_ANSI_1, 0);
        NSCAssert([[client.committed substringFromIndex:start] isEqualToString:@"复盘"],
                  @"Mouse, space and numeric selection each commit only Chinese, never the English label");
        NSCAssert(!client.marked.length, @"Selecting the whole word completes composition");
    }
}

static void QTTestHoverNeverChangesSpaceCommit(QTInputController *controller, QTClient *client) {
    // #24：鼠标悬停不再有任何回调，空格只上屏键盘高亮的候选；单击仍上屏点中的候选。
    NSCAssert(![QTInputController instancesRespondToSelector:@selector(candidateSelectionChanged:)],
              @"控制器不再接收悬停高亮回调");
    for (NSUInteger path = 0; path < 3; ++path) {
        QTTestTypeText(controller, client, @"shi");
        if (path == 1) sendKey(controller, client, @"=", kVK_ANSI_Equal, 0);
        NSArray<NSAttributedString *> *candidates = [controller candidates:client];
        NSCAssert(QTTestPanel.visible && candidates.count > 2, @"候选框显示且至少有三个候选");
        // 不翻页时键盘高亮是第一个候选；翻页（=）后由键盘把高亮移到新一页的开头。
        NSInteger keyboard = QTTestPanel.highlightedIndex;
        NSCAssert(path == 1 ? keyboard > 0 : keyboard == 0, @"键盘高亮位置 (path %lu, %ld)", (unsigned long)path, (long)keyboard);
        NSUInteger chosen = path == 2 ? 2 : (NSUInteger)keyboard;
        NSString *expected = QTOriginalCandidate(candidates[chosen]);
        NSUInteger before = client.committed.length;
        if (path == 2) QTTestPanel.selectionHandler(chosen);
        else sendKey(controller, client, @" ", kVK_Space, 0);
        NSString *actual = [client.committed substringFromIndex:before];
        NSCAssert([actual isEqualToString:expected] && !client.marked.length,
                  @"空格上屏键盘高亮的候选、单击上屏点中的候选（期望 %@，实际 %@）", expected, actual);
    }
}

static void QTTestModernWords(QTInputController *controller, QTClient *client, QTGlossary *glossary, BOOL expectGlosses) {
    NSArray *cases = @[@[@"weixin", @"微信", @"WeChat"], @[@"weibo", @"微博", @"Weibo"],
                      @[@"houxuanci", @"候选词", @"candidate word"], @[@"dashuju", @"大数据", @"big data"]];
    for (NSUInteger i = 0; i < cases.count; ++i) {
        NSArray *item = cases[i];
        QTTestTypeText(controller, client, item[0]);
        NSArray<NSAttributedString *> *candidates = [controller candidates:client];
        NSCAssert(candidates.count && [QTOriginalCandidate(candidates[0]) isEqualToString:item[1]],
                  @"Modern vocabulary must rank correctly in a fresh profile: %@ -> %@", item[0], item[1]);
        QTVerifyCandidateLabels(candidates, glossary);
        if (expectGlosses) NSCAssert([candidates[0].string containsString:item[2]], @"Exact modern-word gloss remains visible");
        NSUInteger before = client.committed.length;
        NSUInteger insertions = client.inserts;
        if (i % 2 == 0) QTTestPanel.selectionHandler(0);
        else sendKey(controller, client, @" ", kVK_Space, 0);
        NSCAssert([[client.committed substringFromIndex:before] isEqualToString:item[1]] && client.inserts == insertions + 1,
                  @"Modern candidate commits exactly once and without its English gloss");
    }
    if (expectGlosses) {
        NSCAssert(![[glossary glossForText:@"威信"] containsString:@"WeChat"] &&
                  ![[glossary glossForText:@"微波"] containsString:@"Weibo"] &&
                  ![[glossary glossForText:@"微薄"] containsString:@"Weibo"], @"Homophones retain their own English meanings");
    }
}

static void QTTestGlossaryNeverChangesCandidates(QTInputController *controller, QTClient *client, QTGlossary *glossary) {
    QTTestTypeText(controller, client, @"weibo");
    NSUInteger candidateCount = 0;
    BOOL foundWei = NO;
    for (NSUInteger page = 0; page < 400; ++page) {
        // Reference: the engine's own text at each absolute index the bar or
        // grid currently shows (the controller windows the Rime menu).
        RimeSessionId session = [[controller valueForKey:@"session"] unsignedLongLongValue];
        NSMutableArray<NSString *> *engineWords = [NSMutableArray array];
        for (NSNumber *absolute in [controller valueForKey:@"displayIndices"]) {
            RimeCandidateListIterator iterator = {0};
            NSCAssert(QTRimeEngine.sharedEngine.api->candidate_list_from_index(session, &iterator, absolute.intValue) &&
                      QTRimeEngine.sharedEngine.api->candidate_list_next(&iterator), @"Reference candidate available");
            [engineWords addObject:@(iterator.candidate.text)];
            QTRimeEngine.sharedEngine.api->candidate_list_end(&iterator);
        }
        BOOL lastPage = !QTTestPanel.hasNextPage;

        // Only the last item receives a translation. It must neither move to
        // the front nor cause all untranslated Chinese items to disappear.
        QTGlossary *sparse = [[QTGlossary alloc] initWithEntries:
            engineWords.count ? @{engineWords.lastObject: @"translation deliberately available only for the last candidate"} : @{}];
        for (QTGlossary *variant in @[glossary, sparse, [[QTGlossary alloc] initWithEntries:@{}]]) {
            [QTGlossary setSharedGlossary:variant];
            [controller refreshClient:(id)client];
            NSArray *labels = [controller candidates:client];
            NSCAssert(labels.count == engineWords.count, @"Every Chinese engine candidate survives glossary decoration");
            for (NSUInteger index = 0; index < labels.count; ++index) {
                NSCAssert([QTOriginalCandidate(labels[index]) isEqualToString:engineWords[index]],
                          @"English availability cannot change Chinese ordering or pagination");
            }
        }
        [QTGlossary setSharedGlossary:glossary];
        [controller refreshClient:(id)client];
        candidateCount += engineWords.count;
        foundWei |= [engineWords containsObject:@"微"];
        if (lastPage) break;
        NSCAssert(page < 399, @"Fixture must reach its last page");
        QTTestPanel.pageHandler(1);
    }
    NSCAssert(candidateCount > 9 && foundWei, @"Full Chinese pagination includes 微, with or without any English glossary");
    // Escape folds an open grid first, then clears the composition.
    for (NSUInteger i = 0; i < 3 && client.marked.length; ++i) sendKey(controller, client, @"", kVK_Escape, 0);
}

static NSUInteger QTFindCandidateOnPages(QTInputController *controller, QTClient *client, NSString *word) {
    for (NSUInteger page = 0; page < 400; ++page) {
        NSArray *candidates = [controller candidates:client];
        for (NSUInteger index = 0; index < candidates.count; ++index)
            if ([QTOriginalCandidate(candidates[index]) isEqualToString:word]) return index;
        if (!QTTestPanel.hasNextPage) return NSNotFound;
        QTTestPanel.pageHandler(1);
    }
    return NSNotFound;
}

static void QTTestPartialWordSelection(QTInputController *controller, QTClient *client) {
    NSUInteger before = client.committed.length;
    NSUInteger insertions = client.inserts;
    QTTestTypeText(controller, client, @"weibo");
    NSUInteger microIndex = QTFindCandidateOnPages(controller, client, @"微");
    NSCAssert(microIndex != NSNotFound, @"Full weibo input must expose partial candidate 微");
    QTTestPanel.selectionHandler(microIndex);
    NSCAssert(client.inserts == insertions && client.committed.length == before,
              @"Selecting 微 inside weibo must not prematurely commit a separate character");
    NSCAssert([client.marked hasPrefix:@"微"] && [client.marked containsString:@"bo"],
              @"Partial selection preserves 微 and the unconverted bo within the same composition");

    NSUInteger boIndex = QTFindCandidateOnPages(controller, client, @"博");
    NSCAssert(boIndex != NSNotFound, @"Remaining bo input must expose 博");
    QTTestPanel.selectionHandler(boIndex);
    NSCAssert(client.inserts == insertions + 1 &&
              [[client.committed substringFromIndex:before] isEqualToString:@"微博"] && !client.marked.length,
              @"微 then 博 in one composition commits one complete 微博 word exactly once (%lu inserts, committed %@, marked %@)", (unsigned long)(client.inserts - insertions), [client.committed substringFromIndex:before], client.marked);
}

// #36：在网格里按一个往前键直到收起；收起前每按一下高亮减一。返回按了几下。
static NSUInteger QTTestStepBackUntilFolded(QTInputController *controller, QTClient *client, NSString *text,
                                            unsigned short code, NSEventModifierFlags flags) {
    NSUInteger presses = 0;
    while (QTTestPanel.gridMode) {
        NSCAssert(presses < 200, @"Stepping back must eventually fold the grid");
        NSInteger before = QTTestPanel.highlightedIndex;
        NSInteger page = QTTestPanel.page;
        NSCAssert(sendKey(controller, client, text, code, flags), @"Step key handled");
        ++presses;
        if (QTTestPanel.gridMode && QTTestPanel.page == page)
            NSCAssert(QTTestPanel.highlightedIndex == before - 1, @"#36 each step moves back exactly one (%ld -> %ld)",
                      (long)before, (long)QTTestPanel.highlightedIndex);
    }
    return presses;
}

static NSString *QTTestGridState(QTInputController *controller, QTClient *client) {
    NSArray *candidates = [controller candidates:client];
    NSInteger index = QTTestPanel.highlightedIndex;
    NSString *text = index >= 0 && index < (NSInteger)candidates.count ? QTOriginalCandidate(candidates[index]) : @"";
    return [NSString stringWithFormat:@"grid=%d page=%ld index=%ld %@", QTTestPanel.gridMode, (long)QTTestPanel.page, (long)index, text];
}

// #36：网格展开后 = 等同 →、- 等同 ←（逐个移动，到可见末尾滚一行）；退到第一个之前收起并恢复 #32 的高亮。
static void QTTestEqualStepsInGrid(QTInputController *controller, QTClient *client) {
    QTTestPanel.barLimit = 5; QTTestPanel.gridFirstRow = 4;
    // 1. 同一组按键分别用 = / - 和 → / ← 跑，每一步的高亮、滚动、候选都一样。
    NSMutableArray *runs[2] = {[NSMutableArray array], [NSMutableArray array]};
    NSUInteger forwardSteps = 0;
    for (NSUInteger viaArrow = 0; viaArrow < 2; ++viaArrow) {
        QTTestTypeText(controller, client, @"shi");
        sendKey(controller, client, @"=", kVK_ANSI_Equal, 0);
        NSCAssert(QTTestPanel.gridMode && QTTestPanel.highlightedIndex == 4, @"#28 = unfolds on the grid's second row");
        // 一路按 = 走过可见末尾、滚三行；→ 那一轮按同样多下。
        for (NSUInteger i = 0; viaArrow ? i < forwardSteps : QTTestPanel.page < 3; ++i) {
            NSCAssert(i < 400, @"= eventually scrolls the grid");
            if (viaArrow) sendKey(controller, client, @"", kVK_RightArrow, 0);
            else sendKey(controller, client, @"=", kVK_ANSI_Equal, 0);
            [runs[viaArrow] addObject:QTTestGridState(controller, client)];
            if (!viaArrow) forwardSteps = i + 1;
        }
        NSCAssert(QTTestPanel.page == 3, @"#36 = past the visible end scrolls one row each time (page %ld)", (long)QTTestPanel.page);
        // 往回：滚过的三行逐行退回，再逐个退到网格第一个。
        while (QTTestPanel.page > 0 || QTTestPanel.highlightedIndex > 0) {
            NSCAssert(runs[viaArrow].count < 400, @"Stepping back terminates");
            if (viaArrow) sendKey(controller, client, @"", kVK_LeftArrow, 0);
            else sendKey(controller, client, @"-", kVK_ANSI_Minus, 0);
            [runs[viaArrow] addObject:QTTestGridState(controller, client)];
        }
        NSCAssert(QTTestPanel.gridMode && QTTestPanel.page == 0 && QTTestPanel.highlightedIndex == 0,
                  @"#36 stepping back reaches the grid's first candidate (%@)", QTTestGridState(controller, client));
        if (viaArrow) {
            sendKey(controller, client, @"", kVK_LeftArrow, 0);
            NSCAssert(QTTestPanel.gridMode, @"← at the grid's first candidate stays in the grid");
        } else {
            sendKey(controller, client, @"-", kVK_ANSI_Minus, 0);
            NSCAssert(!QTTestPanel.gridMode && QTTestPanel.highlightedIndex == 0,
                      @"#36 - before the grid's first candidate folds and restores the pre-grid highlight (#32)");
        }
        QTTestCancel(controller, client);
    }
    NSCAssert([runs[0] isEqualToArray:runs[1]], @"#36 = / - step exactly like → / ←:\n%@\n%@", runs[0], runs[1]);

    // 2. 横条里先 → 两下再按 =：展开；- 退回去收起后高亮回到第 3 个，空格上屏它。
    QTTestTypeText(controller, client, @"shi");
    NSString *third = QTOriginalCandidate([controller candidates:client][2]);
    sendKey(controller, client, @"", kVK_RightArrow, 0); sendKey(controller, client, @"", kVK_RightArrow, 0);
    sendKey(controller, client, @"=", kVK_ANSI_Equal, 0);
    NSCAssert(QTTestPanel.gridMode, @"= unfolds from the bar");
    QTTestStepBackUntilFolded(controller, client, @"-", kVK_ANSI_Minus, 0);
    NSCAssert(QTTestPanel.highlightedIndex == 2, @"#32 folding by - restores the third candidate");
    NSUInteger before = client.committed.length;
    sendKey(controller, client, @" ", kVK_Space, 0);
    NSCAssert([[client.committed substringFromIndex:before] isEqualToString:third], @"Space commits the restored candidate");

    // 3. = 若干下后回车上屏高亮的那个；空格也一样。
    for (NSUInteger viaSpace = 0; viaSpace < 2; ++viaSpace) {
        QTTestTypeText(controller, client, @"shi");
        sendKey(controller, client, @"=", kVK_ANSI_Equal, 0);
        for (NSUInteger i = 0; i < 3; ++i) sendKey(controller, client, @"=", kVK_ANSI_Equal, 0);
        NSCAssert(QTTestPanel.highlightedIndex == 7, @"Three more = move three candidates");
        NSString *expected = QTOriginalCandidate([controller candidates:client][7]);
        before = client.committed.length;
        if (viaSpace) sendKey(controller, client, @" ", kVK_Space, 0); else sendKey(controller, client, @"\r", kVK_Return, 0);
        NSCAssert([[client.committed substringFromIndex:before] isEqualToString:expected] && !client.marked.length,
                  @"#36 %s commits the highlighted candidate after stepping", viaSpace ? "Space" : "Return");
    }

    // 4. [ ]、, .、Tab / Shift+Tab（设置打开后）都一样逐个移动；物理 PageDown / PageUp 仍整屏翻。
    NSError *error;
    QTPreferences *preferences = QTPreferences.sharedPreferences;
    NSCAssert(([preferences applyValues:@{QTPreferencePageCommaPeriod: @YES, QTPreferencePageTab: @YES} error:&error]), @"%@", error);
    NSArray *pairs = @[@[@"]", @(kVK_ANSI_RightBracket), @0, @"[", @(kVK_ANSI_LeftBracket), @0],
                       @[@".", @(kVK_ANSI_Period), @0, @",", @(kVK_ANSI_Comma), @0],
                       @[@"\t", @(kVK_Tab), @0, @"\t", @(kVK_Tab), @(NSEventModifierFlagShift)]];
    for (NSArray *pair in pairs) {
        QTTestTypeText(controller, client, @"shi");
        NSCAssert(sendKey(controller, client, pair[0], [pair[1] unsignedShortValue], [pair[2] unsignedIntegerValue]) &&
                  QTTestPanel.gridMode && QTTestPanel.highlightedIndex == 4, @"%@ unfolds from the bar", pair[0]);
        sendKey(controller, client, pair[0], [pair[1] unsignedShortValue], [pair[2] unsignedIntegerValue]);
        NSCAssert(QTTestPanel.highlightedIndex == 5 && QTTestPanel.page == 0, @"#36 %@ in the grid moves one forward", pair[0]);
        NSCAssert(QTTestStepBackUntilFolded(controller, client, pair[3], [pair[4] unsignedShortValue], [pair[5] unsignedIntegerValue]) == 6,
                  @"#36 %@ steps back one at a time, then folds", pair[3]);
        QTTestCancel(controller, client);
    }
    NSCAssert(([preferences applyValues:@{QTPreferencePageCommaPeriod: @NO, QTPreferencePageTab: @NO} error:&error]), @"%@", error);
    QTTestTypeText(controller, client, @"shi");
    sendKey(controller, client, @"=", kVK_ANSI_Equal, 0);
    sendKey(controller, client, @"", kVK_PageDown, 0);
    NSCAssert(QTTestPanel.gridMode && QTTestPanel.page == 1 && QTTestPanel.highlightedIndex == 0,
              @"PageDown in the grid still turns a whole screen");
    sendKey(controller, client, @"", kVK_PageUp, 0);
    NSCAssert(QTTestPanel.gridMode && QTTestPanel.page == 0, @"PageUp turns back a whole screen");
    QTTestPanel.pageHandler(1);
    NSCAssert(QTTestPanel.page == 1 && QTTestPanel.highlightedIndex == 0, @"Wheel paging in the grid still turns a whole screen");
    QTTestCancel(controller, client);
    QTTestPanel.barLimit = 0; QTTestPanel.gridFirstRow = 0;
    printf("PASS: #36 = / - step one candidate at a time in the grid, same as → / ←; [ ] , . Tab too; PageDown and wheel still page\n");
}

// #28：横条可见数和网格第一行个数不同时，= 和 → 走到横条末尾展开网格后，
// 高亮都在网格第二行第一个，空格上屏的就是它。
static void QTTestGridExpandsOnSecondRow(QTInputController *controller, QTClient *client) {
    NSUInteger bars[] = {9, 5};
    for (NSUInteger b = 0; b < 2; ++b) {
        for (NSUInteger viaArrow = 0; viaArrow < 2; ++viaArrow) {
            QTTestPanel.barLimit = bars[b]; QTTestPanel.gridFirstRow = 8;
            QTTestTypeText(controller, client, @"shi");
            NSUInteger visible = QTTestPanel.visibleCount;
            NSCAssert(visible == bars[b], @"Mock bar shows %lu candidates", (unsigned long)bars[b]);
            if (viaArrow) for (NSUInteger i = 0; i < visible; ++i) sendKey(controller, client, @"", kVK_RightArrow, 0);
            else sendKey(controller, client, @"=", kVK_ANSI_Equal, 0);
            NSArray *grid = [controller candidates:client];
            NSCAssert(QTTestPanel.gridMode && grid.count > 8 && QTTestPanel.highlightedIndex == 8,
                      @"#28 unfolding (%s, bar %lu) highlights the first item of the grid's second row, got %ld",
                      viaArrow ? "right arrow" : "=", (unsigned long)visible, (long)QTTestPanel.highlightedIndex);
            NSString *expected = QTOriginalCandidate(grid[8]);
            NSUInteger before = client.committed.length;
            sendKey(controller, client, @" ", kVK_Space, 0);
            NSCAssert([[client.committed substringFromIndex:before] isEqualToString:expected] && !client.marked.length,
                      @"#28 Space commits the second row's first candidate %@, got %@", expected, [client.committed substringFromIndex:before]);
        }
    }
    QTTestPanel.barLimit = 0; QTTestPanel.gridFirstRow = 0;
}

// #32：收起网格时高亮回到展开前横条上的那个；↑ 从网格第一行收起保持当前高亮。
static void QTTestGridCollapseRestoresHighlight(QTInputController *controller, QTClient *client) {
    QTTestPanel.barLimit = 9; QTTestPanel.gridFirstRow = 8;
    // 1. = 展开再 - 收起：回到第一个，空格上屏它。
    QTTestTypeText(controller, client, @"shi");
    NSString *first = QTOriginalCandidate([controller candidates:client][0]);
    sendKey(controller, client, @"=", kVK_ANSI_Equal, 0);
    NSCAssert(QTTestPanel.gridMode && QTTestPanel.highlightedIndex == 8, @"= unfolds on the grid's second row");
    // #36：- 逐个往前，退到网格第一个之前才收起。
    NSCAssert(QTTestStepBackUntilFolded(controller, client, @"-", kVK_ANSI_Minus, 0) == 9, @"#36 - steps back one at a time");
    NSCAssert(!QTTestPanel.gridMode && QTTestPanel.highlightedIndex == 0,
              @"#32 - after = restores the first candidate, got %ld", (long)QTTestPanel.highlightedIndex);
    NSUInteger before = client.committed.length;
    sendKey(controller, client, @" ", kVK_Space, 0);
    NSCAssert([[client.committed substringFromIndex:before] isEqualToString:first], @"#32 Space commits the restored first candidate");

    // 2. → 走到横条末尾展开再 - 收起：回到展开前的那个（横条 5 个时是第 5 个）。
    QTTestPanel.barLimit = 5;
    QTTestTypeText(controller, client, @"shi");
    NSString *fifth = QTOriginalCandidate([controller candidates:client][4]);
    for (NSUInteger i = 0; i < 5; ++i) sendKey(controller, client, @"", kVK_RightArrow, 0);
    NSCAssert(QTTestPanel.gridMode && QTTestPanel.highlightedIndex == 8, @"Right past the bar unfolds the grid");
    QTTestStepBackUntilFolded(controller, client, @"-", kVK_ANSI_Minus, 0);
    NSCAssert(!QTTestPanel.gridMode && QTTestPanel.highlightedIndex == 4,
              @"#32 - after right arrows restores the pre-grid highlight, got %ld", (long)QTTestPanel.highlightedIndex);
    before = client.committed.length;
    sendKey(controller, client, @" ", kVK_Space, 0);
    NSCAssert([[client.committed substringFromIndex:before] isEqualToString:fifth], @"#32 Space commits the restored candidate");

    // 3. ↓ 展开、在网格第一行移到第 4 个，↑ 收起：保持第 4 个。
    QTTestPanel.barLimit = 9;
    QTTestTypeText(controller, client, @"shi");
    NSString *fourth = QTOriginalCandidate([controller candidates:client][3]);
    sendKey(controller, client, @"", kVK_DownArrow, 0);
    NSCAssert(QTTestPanel.gridMode && QTTestPanel.highlightedIndex == 0, @"Down unfolds the grid in place");
    for (NSUInteger i = 0; i < 3; ++i) sendKey(controller, client, @"", kVK_RightArrow, 0);
    sendKey(controller, client, @"", kVK_UpArrow, 0);
    NSCAssert(!QTTestPanel.gridMode && QTTestPanel.highlightedIndex == 3,
              @"#32 Up from the grid's first row keeps the current highlight, got %ld", (long)QTTestPanel.highlightedIndex);
    before = client.committed.length;
    sendKey(controller, client, @" ", kVK_Space, 0);
    NSCAssert([[client.committed substringFromIndex:before] isEqualToString:fourth], @"#32 Space commits the kept candidate");

    // 4. Esc 同 -：横条第 3 个时按 = 展开，Esc 收起回到第 3 个；点 ⌃ 收起同样。
    for (NSUInteger viaClick = 0; viaClick < 2; ++viaClick) {
        QTTestTypeText(controller, client, @"shi");
        NSString *third = QTOriginalCandidate([controller candidates:client][2]);
        sendKey(controller, client, @"", kVK_RightArrow, 0); sendKey(controller, client, @"", kVK_RightArrow, 0);
        sendKey(controller, client, @"=", kVK_ANSI_Equal, 0);
        NSCAssert(QTTestPanel.gridMode && QTTestPanel.highlightedIndex == 8, @"= unfolds on the grid's second row");
        if (viaClick) QTTestPanel.gridHandler(NO); else sendKey(controller, client, @"", kVK_Escape, 0);
        NSCAssert(!QTTestPanel.gridMode && client.marked.length && QTTestPanel.highlightedIndex == 2,
                  @"#32 %s restores the pre-grid highlight, got %ld", viaClick ? "the collapse chevron" : "Escape", (long)QTTestPanel.highlightedIndex);
        before = client.committed.length;
        sendKey(controller, client, @" ", kVK_Space, 0);
        NSCAssert([[client.committed substringFromIndex:before] isEqualToString:third], @"#32 Space commits the restored candidate");
    }
    QTTestPanel.barLimit = 0; QTTestPanel.gridFirstRow = 0;
}

static void QTTestPageKeysAndNavigation(QTInputController *controller, QTClient *client) {
    // From the bar, = ] and PageDown unfold the grid on the next candidate (#20).
    // #36：网格里 - 逐个往前，退到第一个之前收起；PageUp 仍整屏，网格没滚过时一下收起。
    NSArray *characters = @[@"=", @"]", @""];
    unsigned short keyCodes[] = {kVK_ANSI_Equal, kVK_ANSI_RightBracket, kVK_PageDown};
    for (NSUInteger i = 0; i < characters.count; ++i) {
        QTTestTypeText(controller, client, @"shi");
        NSArray *bar = [[controller candidates:client] copy];
        NSCAssert(sendKey(controller, client, characters[i], keyCodes[i], 0), @"Forward page action handled");
        NSArray *grid = [controller candidates:client];
        NSCAssert(QTTestPanel.gridMode && grid.count > bar.count && QTTestPanel.highlightedIndex == (NSInteger)bar.count,
                  @"Paging past the bar unfolds the grid on the next candidate");
        if (i < 2) {
            NSCAssert(QTTestStepBackUntilFolded(controller, client, @"-", kVK_ANSI_Minus, 0) == bar.count + 1,
                      @"#36 - walks back to the first candidate, then folds");
        } else {
            NSCAssert(sendKey(controller, client, @"", kVK_PageUp, 0), @"PageUp handled");
        }
        NSCAssert(!QTTestPanel.gridMode && [[controller candidates:client] isEqualToArray:bar], @"Folding returns to the same bar");
        sendKey(controller, client, @"", kVK_Escape, 0);
    }

    // Arrows move the highlight; Return then commits that candidate.
    NSUInteger before = client.committed.length;
    QTTestTypeText(controller, client, @"shi");
    NSString *second = QTOriginalCandidate([controller candidates:client][1]);
    NSCAssert(sendKey(controller, client, @"", kVK_RightArrow, 0) && QTTestPanel.highlightedIndex == 1, @"Right arrow highlights the next candidate");
    NSCAssert(sendKey(controller, client, @"\r", kVK_Return, 0), @"Return handled after navigation");
    NSCAssert([[client.committed substringFromIndex:before] isEqualToString:second] && !client.marked.length,
              @"Return commits the highlighted candidate after navigation: %@", [client.committed substringFromIndex:before]);

    // Without navigation Return keeps committing the typed letters.
    before = client.committed.length;
    QTTestTypeText(controller, client, @"shi");
    sendKey(controller, client, @"\r", kVK_Return, 0);
    NSCAssert([[client.committed substringFromIndex:before] isEqualToString:@"shi"], @"Plain Return commits letters");

    // Right past the last bar candidate also unfolds the grid.
    QTTestTypeText(controller, client, @"shi");
    NSUInteger count = [controller candidates:client].count;
    for (NSUInteger i = 0; i < count; ++i) sendKey(controller, client, @"", kVK_RightArrow, 0);
    NSCAssert(QTTestPanel.gridMode && QTTestPanel.highlightedIndex == (NSInteger)count, @"Right past the end unfolds the grid");
    sendKey(controller, client, @"", kVK_Escape, 0);
    NSCAssert(!QTTestPanel.gridMode && [[controller originalString:client].string isEqualToString:@"shi"], @"Escape closes only the grid");

    // Down opens the grid directly.
    NSCAssert(sendKey(controller, client, @"", kVK_DownArrow, 0) && QTTestPanel.gridMode, @"Down opens the grid");
    NSCAssert([controller candidates:client].count > 9, @"The grid lists more than one bar of candidates");
    sendKey(controller, client, @"", kVK_Escape, 0);
    sendKey(controller, client, @"", kVK_Escape, 0);
}

// #27 G6、G7：本地工具注释带 tool 标签、字号跟候选字号；没有更多候选时 ↓ 不展开网格。
static void QTTestLocalToolAnnotationsAndDown(QTInputController *controller, QTClient *client) {
    QTTestTypeText(controller, client, @"vtime");
    NSArray<NSAttributedString *> *candidates = [controller candidates:client];
    NSCAssert(candidates.count && candidates.count <= 9 && !QTTestPanel.hasNextPage, @"vtime 只有一屏候选（%lu）", (unsigned long)candidates.count);
    BOOL tagged = NO;
    for (NSAttributedString *candidate in candidates) {
        NSRange range;
        id kind = [candidate attribute:QTCandidateAnnotationAttribute atIndex:candidate.length - 1 effectiveRange:&range];
        if (![kind isEqual:@"tool"]) continue;
        tagged = YES;
        NSFont *font = [candidate attribute:NSFontAttributeName atIndex:range.location effectiveRange:NULL];
        NSCAssert(font.pointSize == MAX(10, QTPreferences.sharedPreferences.candidateFontSize - 4), @"工具注释字号 = 候选字号 − 4（%.0f）", font.pointSize);
    }
    NSCAssert(tagged, @"vtime 的工具注释带 tool 标签");
    NSCAssert(sendKey(controller, client, @"", kVK_DownArrow, 0) && !QTTestPanel.gridMode, @"没有更多候选时 ↓ 不展开网格");
    sendKey(controller, client, @"", kVK_Escape, 0);
    NSCAssert(![controller originalString:client].string.length, @"Esc 清掉 vtime");

    QTTestTypeText(controller, client, @"shi");
    NSCAssert(QTTestPanel.hasNextPage, @"shi 还有更多候选，面板收到 hasNextPage");
    sendKey(controller, client, @"", kVK_Escape, 0);
}

// #44：纠错候选的标记被拿走、不显示；拼音行挂在候选上（zhenji 高亮「政绩」：zhen + 红色下划线 g + ji）。
static void QTTestCorrectionPinyinRow(QTInputController *controller, QTClient *client) {
    QTTestTypeText(controller, client, @"zhenji");
    NSArray<NSAttributedString *> *candidates = [controller candidates:client];
    NSAttributedString *target = nil, *plain = nil;
    for (NSAttributedString *candidate in candidates) {
        NSCAssert([candidate.string rangeOfString:@"QTP1"].location == NSNotFound &&
                  [candidate.string rangeOfCharacterFromSet:[NSCharacterSet controlCharacterSet]].location == NSNotFound,
                  @"标记不进显示文字：%@", candidate.string);
        if ([QTOriginalCandidate(candidate) isEqualToString:@"政绩"]) target = candidate;
        if ([QTOriginalCandidate(candidate) isEqualToString:@"真迹"]) plain = candidate;
    }
    NSCAssert(target, @"zhenji 第一页有「政绩」");
    NSAttributedString *row = [target attribute:QTCandidatePinyinAttribute atIndex:0 effectiveRange:NULL];
    NSCAssert([row.string isEqualToString:@"zheng'ji"], @"「政绩」的拼音行是 zheng'ji：%@", row.string);
    NSRange range;
    NSCAssert([[row attribute:QTPinyinMarkAttribute atIndex:4 effectiveRange:&range] isEqual:@"missing"] && range.length == 1,
              @"补出来的 g 标成漏打");
    NSCAssert(![row attribute:QTPinyinMarkAttribute atIndex:0 effectiveRange:&range] && range.length == 4, @"zhen 照常");
    NSCAssert(!plain || ![plain attribute:QTCandidatePinyinAttribute atIndex:0 effectiveRange:NULL], @"「真迹」没有纠错，不挂拼音行");
    NSCAssert([client.marked isEqualToString:@"zhen'ji"], @"输入框里的 marked text 不变：%@", client.marked);
    // 方向键移到「政绩」不改输入框里的拼音；面板自己按高亮切换拼音行。
    QTTestCancel(controller, client);
    QTTestTypeText(controller, client, @"zhengji");
    for (NSAttributedString *candidate in [controller candidates:client])
        if ([QTOriginalCandidate(candidate) isEqualToString:@"政绩"])
            NSCAssert(![candidate attribute:QTCandidatePinyinAttribute atIndex:0 effectiveRange:NULL], @"zhengji 是「政绩」的标准拼音，不标");
    QTTestCancel(controller, client);

    // 本地工具开着时 comment 会显示成注释：标记照样拿走，原来的 comment 留下。
    [controller setValue:@"tools" forKey:@"localToolProperty"];
    RimeCandidate fake = {0};
    fake.text = "测试候选甲";
    fake.comment = "\x1EQTP1\t0\t6\tzhen'ji\tzheng'ji\t-\x1F本机剪贴板";
    NSAttributedString *shown = [controller displayCandidate:&fake position:0];
    NSCAssert([shown.string isEqualToString:@"测试候选甲  本机剪贴板"], @"本地工具开着也不显示标记：%@", shown.string);
    fake.comment = "\x1EQTP1\t0\t6\tzhen'ji\tzheng'ji\t-\x1F";
    shown = [controller displayCandidate:&fake position:0];
    NSCAssert([shown.string isEqualToString:@"测试候选甲"], @"只有标记时不加注释：%@", shown.string);
    fake.comment = "\x1EQTP1\tbroken";
    shown = [controller displayCandidate:&fake position:0];
    NSCAssert([shown.string isEqualToString:@"测试候选甲"] && ![shown attribute:QTCandidatePinyinAttribute atIndex:0 effectiveRange:NULL],
              @"坏标记也拿走、不挂拼音行：%@", shown.string);
    [controller setValue:nil forKey:@"localToolProperty"];
}

static void QTTestEnumerationComma(QTInputController *controller, QTClient *client) {
    NSUInteger before = client.committed.length;
    sendKey(controller, client, @"\\", kVK_ANSI_Backslash, 0);
    NSCAssert([[client.committed substringFromIndex:before] isEqualToString:@"、"], @"Backslash is the Chinese enumeration comma: %@",
              [client.committed substringFromIndex:before]);
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        NSCAssert(argc == 5, @"Usage: controller-test shared-dir disposable-user-dir glossary.json with-glosses|without-glosses");
        BOOL expectGlosses = strcmp(argv[4], "with-glosses") == 0;
        NSError *error;
        QTRimeEngine *engine = QTRimeEngine.sharedEngine;
        NSCAssert([engine startWithSharedDirectory:@(argv[1]) userDirectory:@(argv[2]) error:&error], @"Engine failed: %@", error);
        QTTestGlossaryLookup(@(argv[2]));
        QTGlossary *glossary = [[QTGlossary alloc] initWithContentsOfURL:[NSURL fileURLWithPath:@(argv[3])]];
        NSCAssert(expectGlosses ? glossary.entryCount > 0 : glossary.entryCount == 0, @"Glossary resource presence matches test mode");
        [QTGlossary setSharedGlossary:glossary];
        QTClient *client = [QTClient new];
        QTInputController *controller = [[QTInputController alloc] initWithServer:nil delegate:nil client:client];
        [controller activateServer:client];

        QTTestTypeText(controller, client, @"nihao");
        NSCAssert(client.marked.length && [controller candidates:client].count > 0, @"Mark and candidates present");
        sendKey(controller, client, @" ", kVK_Space, 0);
        NSCAssert([client.committed isEqualToString:@"你好"] && !client.marked.length && client.inserts == 1, @"Space commits once");

        QTTestTypeText(controller, client, @"ni");
        sendKey(controller, client, @"", kVK_Delete, 0);
        NSCAssert([client.marked isEqualToString:@"n"], @"Backspace changes mark");
        sendKey(controller, client, @"", kVK_Escape, 0);
        NSCAssert(!client.marked.length && client.inserts == 1, @"Escape cancels without insertion");

        sendKey(controller, client, @" ", kVK_Space, NSEventModifierFlagShift);
        NSCAssert(!sendKey(controller, client, @"a", kVK_ANSI_A, 0), @"English passes through");
        sendKey(controller, client, @" ", kVK_Space, NSEventModifierFlagShift);
        QTTestTypeText(controller, client, @"nihao");
        NSCAssert(!sendKey(controller, client, @"c", kVK_ANSI_C, NSEventModifierFlagCommand), @"Command shortcut passes through");
        NSCAssert(client.inserts == 2 && !client.marked.length, @"Pending composition finalized once before shortcut");

        QTTestTypeText(controller, client, @"shi");
        sendKey(controller, client, @"=", kVK_ANSI_Equal, 0);
        NSArray *page = [controller candidates:client];
        QTVerifyCandidateLabels(page, glossary);
        NSString *chosen = QTOriginalCandidate(page[1]);
        NSUInteger beforeNumeric = client.committed.length;
        sendKey(controller, client, @"2", kVK_ANSI_2, 0);
        NSCAssert([[client.committed substringFromIndex:beforeNumeric] isEqualToString:chosen] && !client.marked.length,
                  @"Page and number correspond to the original Chinese candidate despite added labels");

        QTTestTypeText(controller, client, @"shi");
        NSArray *fullPage = [controller candidates:client];
        QTVerifyCandidateLabels(fullPage, glossary);
        NSCAssert(fullPage.count == 9, @"Inline glosses do not consume separate numbered candidate slots");
        NSString *ninth = QTOriginalCandidate(fullPage[8]);
        NSUInteger beforeNinth = client.committed.length;
        sendKey(controller, client, @"9", kVK_ANSI_9, 0);
        NSCAssert([[client.committed substringFromIndex:beforeNinth] isEqualToString:ninth] && !client.marked.length,
                  @"The last numbered slot selects its original Chinese candidate");

        QTTestTypeText(controller, client, @"nihao");
        NSAttributedString *clicked = [controller candidates:client][0];
        NSString *clickedOriginal = QTOriginalCandidate(clicked);
        NSUInteger beforeClick = client.committed.length;
        [controller candidateSelected:clicked];
        NSCAssert([[client.committed substringFromIndex:beforeClick] isEqualToString:clickedOriginal] && !client.marked.length,
                  @"Click commits the engine's original Chinese, not the decorated display string");

        QTTestTypeText(controller, client, @"nihao");
        NSAttributedString *visible = [controller candidates:client][0];
        NSString *visibleOriginal = QTOriginalCandidate(visible);
        NSUInteger beforeUnknown = client.committed.length;
        [controller candidateSelected:[[NSAttributedString alloc] initWithString:@"not an actual candidate label"]];
        NSCAssert(client.committed.length == beforeUnknown && client.marked.length,
                  @"An unrecognized callback label cannot commit or clear composition");
        NSAttributedString *stripped = [[NSAttributedString alloc] initWithString:visible.string];
        [controller candidateSelected:stripped];
        NSCAssert([[client.committed substringFromIndex:beforeUnknown] isEqualToString:visibleOriginal] && !client.marked.length,
                  @"A callback that loses attributes still identifies the full visible label and commits only its Chinese");

        QTTestTypeText(controller, client, @"shi");
        NSCAssert(QTTestPanel.visible && QTTestPanel.hasNextPage, @"Panel shows a pageable composition");
        QTTestPanel.pageHandler(1);
        NSCAssert(QTTestPanel.gridMode, @"Panel next-page action unfolds the grid");
        QTTestPanel.pageHandler(1);
        NSCAssert(QTTestPanel.page == 1, @"A further page action scrolls the grid");
        NSString *secondOnPage = QTOriginalCandidate(QTTestPanel.data[1]);
        NSUInteger beforePanelClick = client.committed.length;
        QTTestPanel.selectionHandler(1);
        NSCAssert([[client.committed substringFromIndex:beforePanelClick] isEqualToString:secondOnPage] && !QTTestPanel.visible,
                  @"Panel selection callback commits Chinese and hides completed composition");
        QTTestPanel.selectionHandler(99);
        NSCAssert(!client.marked.length, @"An invalid panel index is ignored");

        QTTestFupanCommitPaths(controller, client, glossary, expectGlosses);
        QTTestHoverNeverChangesSpaceCommit(controller, client);
        QTTestModernWords(controller, client, glossary, expectGlosses);
        QTTestGlossaryNeverChangesCandidates(controller, client, glossary);
        QTTestPartialWordSelection(controller, client);
        QTTestPageKeysAndNavigation(controller, client);
        QTTestGridExpandsOnSecondRow(controller, client);
        QTTestGridCollapseRestoresHighlight(controller, client);
        QTTestEqualStepsInGrid(controller, client);
        QTTestEnumerationComma(controller, client);
        QTTestLocalToolAnnotationsAndDown(controller, client);
        QTTestCorrectionPinyinRow(controller, client);

        QTTestTypeText(controller, client, @"nihao");
        NSUInteger beforeFocus = client.inserts;
        [controller deactivateServer:client];
        NSCAssert(client.inserts == beforeFocus + 1 && !client.marked.length, @"Focus loss finalizes pending text");
        [controller inputControllerWillClose];
        NSCAssert(client.inserts == beforeFocus + 1, @"Close after deactivate does not duplicate insertion");
        QTTestAnchorFallback();
        [engine stop];
        printf("PASS (%s): modern vocabulary and English glosses, Chinese ordering across all weibo pages independent of glossary, 微 then 博 in one composition without premature commit, hidden candidates revealed before keyboard paging, homophone isolation, unknown/missing/malformed-resource handling, fupan click/space/number Chinese-only commits, candidate indices/paging, space commits keyboard highlight with no hover callback (#24), composition/shortcuts/focus (mock IMK, real librime)\n", argv[4]);
    }
    return 0;
}
