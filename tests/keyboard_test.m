// Real controller and librime; simulated IMK transport, not a GUI acceptance test.
#define QT_NO_LEARNING_TEST_MAIN
#import "controller_learning_test.m"
#undef QT_NO_LEARNING_TEST_MAIN

@interface QTKeyboardClient : QTClient
@property(nonatomic) BOOL mappedInside;
@property(nonatomic) BOOL mappingUnavailable;
@end
@implementation QTKeyboardClient
- (NSRange)markedRange {
    return self.marked.length ? NSMakeRange(self.committed.length, self.marked.length) : NSMakeRange(NSNotFound, 0);
}
- (NSInteger)characterIndexForPoint:(NSPoint)point tracking:(IMKLocationToOffsetMappingMode)mode inMarkedRange:(BOOL *)inside {
    *inside = self.mappedInside;
    return self.mappingUnavailable ? NSNotFound : (NSInteger)self.committed.length;
}
@end

static NSTimeInterval clockTime = 100;
static BOOL key(QTInputController *c, QTClient *client, NSString *text, unsigned short code,
                NSEventModifierFlags flags, BOOL repeat) {
    clockTime += 0.01;
    NSEvent *event = [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint modifierFlags:flags
        timestamp:clockTime windowNumber:0 context:nil characters:text charactersIgnoringModifiers:text
        isARepeat:repeat keyCode:code];
    return [c handleEvent:event client:client];
}
static BOOL modifier(QTInputController *c, QTClient *client, unsigned short code,
                     NSEventModifierFlags flags, NSTimeInterval elapsed) {
    clockTime += elapsed;
    NSEvent *event = [NSEvent keyEventWithType:NSEventTypeFlagsChanged location:NSZeroPoint modifierFlags:flags
        timestamp:clockTime windowNumber:0 context:nil characters:@"" charactersIgnoringModifiers:@""
        isARepeat:NO keyCode:code];
    return [c handleEvent:event client:client];
}
static void tapShift(QTInputController *c, QTClient *client, unsigned short code) {
    modifier(c, client, code, NSEventModifierFlagShift, 1);
    modifier(c, client, code, 0, 0.12);
}
static void expectMode(QTInputController *c, QTClient *client, BOOL english) {
    BOOL handled = key(c, client, @"n", kVK_ANSI_N, 0, NO);
    NSCAssert(handled == !english, @"Expected %@ mode by actual letter disposition", english ? @"English" : @"Chinese");
    if (handled) {
        NSCAssert(client.marked.length && [c candidates:client].count, @"Chinese letter produces marked candidates");
        key(c, client, @"", kVK_Escape, 0, NO);
    } else NSCAssert(!client.marked.length, @"English passes through with no stale mark");
}
static uint32_t hostKeyDowns = 0;
static uint32_t testKeyDownCount(void) { return hostKeyDowns; }
// Otty consumes Shift+Return and Shift+Tab: the controller sees Shift go down
// and up, but the system still counted the Return press (#8).
static void testHostConsumedShiftChord(QTInputController *c, QTClient *client) {
    QTKeyDownCount = testKeyDownCount;
    expectMode(c, client, NO);
    modifier(c, client, kVK_Shift, NSEventModifierFlagShift, 1);
    ++hostKeyDowns;
    modifier(c, client, kVK_Shift, 0, 0.12);
    expectMode(c, client, NO);
    tapShift(c, client, kVK_Shift);
    expectMode(c, client, YES);
    tapShift(c, client, kVK_Shift);
    expectMode(c, client, NO);
}
static void mouse(QTInputController *c, QTClient *client) {
    NSEvent *event = [NSEvent mouseEventWithType:NSEventTypeLeftMouseDown location:NSMakePoint(12, 12)
        modifierFlags:0 timestamp:(clockTime += 0.02) windowNumber:0 context:nil eventNumber:1 clickCount:1 pressure:1];
    NSCAssert(![c handleEvent:event client:client], @"Mouse reaches host after composition handling");
}
// IMK can forward flagsChanged with no usable physical modifier keyCode.
// These are transport-shape regressions, not a claim about live event delivery.
static void testModifierDeltaFallback(QTInputController *c, QTClient *client) {
    const unsigned short pairs[][2] = {
        {0, 0}, {kVK_Shift, 0}, {0, kVK_RightShift},
        {kVK_ANSI_N, kVK_ANSI_N},
    };
    for (NSUInteger i = 0; i < sizeof(pairs) / sizeof(pairs[0]); ++i) {
        modifier(c, client, pairs[i][0], NSEventModifierFlagShift, 1);
        BOOL handled = modifier(c, client, pairs[i][1], 0, 0.12);
        NSCAssert(handled, @"Shift delta tap must toggle with IMK keyCode pair %hu/%hu", pairs[i][0], pairs[i][1]);
        expectMode(c, client, YES);
        tapShift(c, client, kVK_Shift); expectMode(c, client, NO);
    }
    // A repeated aggregate notification without a physical side transition is
    // not a second press. It must neither toggle early nor discard the tap.
    for (NSNumber *code in @[@0, @(kVK_Shift)]) {
        modifier(c, client, code.unsignedShortValue, NSEventModifierFlagShift, 1);
        NSCAssert(!modifier(c, client, code.unsignedShortValue, NSEventModifierFlagShift, 0.02), @"Repeated flags do not toggle");
        NSCAssert(modifier(c, client, code.unsignedShortValue, 0, 0.10), @"A duplicate aggregate notification preserves a lone Shift tap");
        expectMode(c, client, YES);
        tapShift(c, client, kVK_Shift); expectMode(c, client, NO);
    }
    modifier(c, client, 0, 0, 1); expectMode(c, client, NO);
    modifier(c, client, 0, NSEventModifierFlagShift, 1);
    modifier(c, client, 0, 0, 0.6); expectMode(c, client, NO);
    // A different real modifier must not be reclassified from Shift delta.
    modifier(c, client, kVK_Control, NSEventModifierFlagShift, 1);
    modifier(c, client, kVK_Control, 0, 0.12); expectMode(c, client, NO);
    // Known but different physical sides are not interchangeable.
    modifier(c, client, kVK_Shift, NSEventModifierFlagShift, 1);
    modifier(c, client, kVK_RightShift, 0, 0.12); expectMode(c, client, NO);
    modifier(c, client, kVK_Shift, NSEventModifierFlagShift, 1);
    modifier(c, client, kVK_RightShift, NSEventModifierFlagShift, 0.02);
    modifier(c, client, kVK_RightShift, NSEventModifierFlagShift, 0.02);
    modifier(c, client, 0, 0, 0.02); expectMode(c, client, NO);
    // Losing the physical keyCode must not bypass any chord/cancellation gate.
    modifier(c, client, 0, NSEventModifierFlagShift, 1);
    NSUInteger before = client.committed.length;
    BOOL handled = key(c, client, @"A", kVK_ANSI_A, NSEventModifierFlagShift, NO);
    NSCAssert(!handled || ([[client.committed substringFromIndex:before] isEqualToString:@"A"] && !client.marked.length),
              @"Unknown-keyCode Shift plus a letter still produces a temporary capital");
    modifier(c, client, 0, 0, 0.05); expectMode(c, client, NO);
    for (NSNumber *mod in @[@(NSEventModifierFlagCommand), @(NSEventModifierFlagControl), @(NSEventModifierFlagOption)]) {
        modifier(c, client, 0, NSEventModifierFlagShift, 1);
        modifier(c, client, 0, NSEventModifierFlagShift | mod.unsignedIntegerValue, 0.02);
        modifier(c, client, 0, NSEventModifierFlagShift, 0.02);
        modifier(c, client, 0, 0, 0.02); expectMode(c, client, NO);
    }
    modifier(c, client, 0, NSEventModifierFlagShift, 1); mouse(c, client);
    modifier(c, client, 0, 0, 0.05); expectMode(c, client, NO);
    modifier(c, client, 0, NSEventModifierFlagShift, 1);
    [c deactivateServer:client]; [c activateServer:client];
    modifier(c, client, 0, 0, 0.05); expectMode(c, client, NO);
}

static void rawSwitch(QTInputController *c, QTClient *client, BOOL caps) {
    QTTestTypeText(c, client, @"nihao");
    NSUInteger offset = client.committed.length, count = client.inserts;
    if (caps) modifier(c, client, kVK_CapsLock, NSEventModifierFlagCapsLock, 1);
    else tapShift(c, client, kVK_Shift);
    NSCAssert([[client.committed substringFromIndex:offset] isEqualToString:@"nihao"] &&
              client.inserts == count + 1 && !client.marked.length && !QTTestPanel.visible,
              @"Switch emits pending spelling once without silently choosing 你好");
    if (caps) modifier(c, client, kVK_CapsLock, 0, 1);
    else tapShift(c, client, kVK_Shift);
}

// #35：引擎还在准备时，单按 Shift 切英文、打开大写锁定、点到拼音外面，都先把缓冲的
// 拼音按字母原样上屏（和引擎在时「切英文时未完成的拼音按字母上屏」一致），不丢、不重复。
static void testPendingBoundaries(QTInputController *c, QTKeyboardClient *client, NSString *shared, NSString *profile) {
    QTRimeEngine *engine = QTRimeEngine.sharedEngine;
    NSError *error;
    NSCAssert(([QTPreferences.sharedPreferences applyValues:@{QTPreferenceShiftToggleEnabled: @YES} error:&error]), @"%@", error);
    for (NSUInteger boundary = 0; boundary < 3; ++boundary) {
        dispatch_semaphore_t gate = dispatch_semaphore_create(0);
        [QTRimeEngine setPreparationTestHook:^{ dispatch_semaphore_wait(gate, DISPATCH_TIME_FOREVER); }];
        [engine prepareWithSharedDirectory:shared userDirectory:profile completion:nil];
        NSCAssert(engine.isPreparing, @"Engine held while preparing");
        [c activateServer:client];
        QTTestTypeText(c, client, @"nihao");
        NSCAssert([client.marked isEqualToString:@"nihao"], @"Pinyin is buffered while preparing");
        NSUInteger offset = client.committed.length, count = client.inserts;
        if (boundary == 0) {
            tapShift(c, client, kVK_Shift);
            NSCAssert(!key(c, client, @"a", kVK_ANSI_A, 0, NO), @"After Shift the mode is English and letters pass through");
            tapShift(c, client, kVK_Shift);
        } else if (boundary == 1) {
            modifier(c, client, kVK_CapsLock, NSEventModifierFlagCapsLock, 1);
            NSCAssert(!key(c, client, @"A", kVK_ANSI_A, NSEventModifierFlagCapsLock, NO), @"Caps Lock letters pass through");
            modifier(c, client, kVK_CapsLock, 0, 1);
        } else {
            client.mappedInside = YES; mouse(c, client);
            NSCAssert(client.inserts == count && [client.marked isEqualToString:@"nihao"], @"A click inside the buffered pinyin keeps it");
            client.mappedInside = NO; mouse(c, client);
            mouse(c, client);
        }
        NSCAssert([[client.committed substringFromIndex:offset] isEqualToString:@"nihao"] && client.inserts == count + 1 &&
                  !client.marked.length, @"Boundary %lu commits the buffered pinyin once as typed (%@)", (unsigned long)boundary,
                  [client.committed substringFromIndex:offset]);
        dispatch_semaphore_signal(gate);
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:180];
        while (engine.isPreparing && deadline.timeIntervalSinceNow > 0)
            [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
        NSCAssert(engine.isReady && client.inserts == count + 1, @"Nothing is replayed after a boundary flush");
        expectMode(c, client, NO);
        [c deactivateServer:client];
        [engine stop];
    }
    [QTRimeEngine setPreparationTestHook:nil];
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        NSCAssert(argc == 3, @"shared-dir disposable-profile");
        NSError *error;
        QTRimeEngine *engine = QTRimeEngine.sharedEngine;
        NSCAssert([engine startWithSharedDirectory:@(argv[1]) userDirectory:@(argv[2]) error:&error], @"%@", error);
        [QTGlossary setSharedGlossary:[[QTGlossary alloc] initWithEntries:@{}]];
        QTKeyboardClient *client = [QTKeyboardClient new];
        QTInputController *c = [[QTInputController alloc] initWithServer:nil delegate:nil client:client];
        [c activateServer:client];
        NSUInteger mask = [c recognizedEvents:client];
        NSCAssert((mask & NSEventMaskFlagsChanged) && (mask & NSEventMaskKeyDown) && (mask & NSEventMaskLeftMouseDown),
                  @"IMK must deliver modifiers and explicit click-outside handling");
        expectMode(c, client, NO);
        tapShift(c, client, kVK_Shift); expectMode(c, client, YES);
        tapShift(c, client, kVK_RightShift); expectMode(c, client, NO);
        testModifierDeltaFallback(c, client);
        testHostConsumedShiftChord(c, client);
        // A missing press, a long hold, and two overlapping Shift keys must not toggle.
        modifier(c, client, kVK_Shift, 0, 1); expectMode(c, client, NO);
        modifier(c, client, kVK_Shift, NSEventModifierFlagShift, 1);
        modifier(c, client, kVK_Shift, 0, 0.6); expectMode(c, client, NO);
        modifier(c, client, kVK_Shift, NSEventModifierFlagShift, 1);
        modifier(c, client, kVK_RightShift, NSEventModifierFlagShift, 0.02);
        modifier(c, client, kVK_RightShift, NSEventModifierFlagShift, 0.02);
        modifier(c, client, kVK_Shift, 0, 0.02); expectMode(c, client, NO);
        modifier(c, client, kVK_Shift, NSEventModifierFlagShift, 1);
        NSUInteger upperStart = client.committed.length;
        BOOL upperHandled = key(c, client, @"A", kVK_ANSI_A, NSEventModifierFlagShift, NO);
        NSCAssert(!upperHandled || ([[client.committed substringFromIndex:upperStart] isEqualToString:@"A"] && !client.marked.length),
                  @"Temporary uppercase reaches host or commits exactly A; handled=%d marked=%@ committed=%@", upperHandled,
                  client.marked, [client.committed substringFromIndex:upperStart]);
        modifier(c, client, kVK_Shift, 0, 0.05); expectMode(c, client, NO);
        for (NSNumber *mod in @[@(NSEventModifierFlagCommand), @(NSEventModifierFlagControl), @(NSEventModifierFlagOption)]) {
            modifier(c, client, kVK_Shift, NSEventModifierFlagShift, 1);
            NSCAssert(!key(c, client, @"c", kVK_ANSI_C, NSEventModifierFlagShift | mod.unsignedIntegerValue, NO),
                      @"System/app shortcut passes through");
            modifier(c, client, kVK_Shift, 0, 0.05); expectMode(c, client, NO);
        }
        // Pure modifier chord with no ordinary key is also not a Shift tap.
        modifier(c, client, kVK_Shift, NSEventModifierFlagShift, 1);
        modifier(c, client, kVK_Command, NSEventModifierFlagCommand | NSEventModifierFlagShift, 0.02);
        modifier(c, client, kVK_Command, NSEventModifierFlagShift, 0.02);
        modifier(c, client, kVK_Shift, 0, 0.02); expectMode(c, client, NO);
        // The existing alias toggles once, even with repeat + subsequent Shift release.
        modifier(c, client, kVK_Shift, NSEventModifierFlagShift, 1);
        NSCAssert(key(c, client, @" ", kVK_Space, NSEventModifierFlagShift, NO), @"Alias handled");
        key(c, client, @" ", kVK_Space, NSEventModifierFlagShift, YES);
        modifier(c, client, kVK_Shift, 0, 0.04); expectMode(c, client, YES);
        tapShift(c, client, kVK_Shift); expectMode(c, client, NO);
        rawSwitch(c, client, NO); rawSwitch(c, client, YES);
        // Keep confirmed Chinese prefix when switching the unconfirmed suffix.
        QTTestTypeText(c, client, @"woyongobsiadian");
        NSCAssert(selectWord(c, client, @"我用", NO) && client.marked.length, @"Prefix remains part of pending composition");
        NSUInteger offset = client.committed.length, count = client.inserts;
        tapShift(c, client, kVK_Shift);
        NSCAssert([[client.committed substringFromIndex:offset] isEqualToString:@"我用obsiadian"] && client.inserts == count + 1,
                  @"Explicitly chosen prefix survives raw suffix commit");
        tapShift(c, client, kVK_Shift);
        // Caps is a temporary overlay, preserving both underlying language modes.
        for (NSUInteger english = 0; english < 2; ++english) {
            if (english) tapShift(c, client, kVK_Shift);
            modifier(c, client, kVK_CapsLock, NSEventModifierFlagCapsLock, 1);
            NSCAssert(!key(c, client, @"A", kVK_ANSI_A, NSEventModifierFlagCapsLock, NO), @"Caps uppercase passthrough");
            NSCAssert(!key(c, client, @"a", kVK_ANSI_A, NSEventModifierFlagCapsLock | NSEventModifierFlagShift, NO),
                      @"Caps+Shift lowercase passthrough");
            modifier(c, client, kVK_Shift, NSEventModifierFlagCapsLock, 0.05);
            modifier(c, client, kVK_CapsLock, 0, 1); expectMode(c, client, english);
        }
        tapShift(c, client, kVK_Shift); expectMode(c, client, NO);
        modifier(c, client, kVK_Shift, NSEventModifierFlagShift, 1); mouse(c, client);
        modifier(c, client, kVK_Shift, 0, 0.05); expectMode(c, client, NO);
        modifier(c, client, kVK_Shift, NSEventModifierFlagShift, 1);
        [c deactivateServer:client]; [c activateServer:client];
        modifier(c, client, kVK_Shift, 0, 0.05); expectMode(c, client, NO);
        // Changing the mask must not regress click-outside commit or duplicate it.
        QTTestTypeText(c, client, @"nihao"); count = client.inserts;
        client.mappedInside = YES; mouse(c, client);
        NSCAssert(client.inserts == count && client.marked.length, @"Click inside mark keeps composition");
        client.mappedInside = NO; mouse(c, client);
        NSCAssert(client.inserts == count + 1 && !client.marked.length, @"Click outside commits once");
        mouse(c, client); NSCAssert(client.inserts == count + 1, @"Second delivery cannot duplicate commit");
        QTTestTypeText(c, client, @"nihao"); count = client.inserts;
        BOOL track = YES;
        [c mouseDownOnCharacterIndex:client.committed.length coordinate:NSZeroPoint withModifier:0 continueTracking:&track client:client];
        NSCAssert(!track && client.inserts == count && client.marked.length, @"IMK indexed inside click remains pending");
        [c mouseDownOnCharacterIndex:0 coordinate:NSZeroPoint withModifier:0 continueTracking:&track client:client];
        NSCAssert(client.inserts == count + 1 && !client.marked.length, @"Indexed outside click commits once");
        QTPreferences *preferences = QTPreferences.sharedPreferences;
        NSCAssert(([preferences applyValues:@{QTPreferenceShiftToggleEnabled: @NO,
            QTPreferenceSemicolonQuoteSelection: @YES, QTPreferenceCommandTapSelection: @YES,
            QTPreferenceCandidateFontSize: @22} error:&error]), @"Save tested preferences: %@", error);
        tapShift(c, client, kVK_Shift); expectMode(c, client, NO);
        for (NSUInteger method = 0; method < 4; ++method) {
            QTTestTypeText(c, client, @"shi");
            NSCAssert(QTTestPanel.candidateFontSize == 22, @"Font preference reaches the candidate panel");
            NSArray *choices = [c candidates:client];
            NSUInteger index = method % 2 ? 2 : 1;
            NSString *chosen = QTOriginalCandidate(choices[index]);
            offset = client.committed.length;
            if (method < 2) key(c, client, index == 1 ? @";" : @"'", index == 1 ? kVK_ANSI_Semicolon : kVK_ANSI_Quote, 0, NO);
            else {
                unsigned short code = index == 1 ? kVK_Command : kVK_RightCommand;
                modifier(c, client, code, NSEventModifierFlagCommand, 1);
                modifier(c, client, code, 0, 0.12);
            }
            NSCAssert([[client.committed substringFromIndex:offset] isEqualToString:chosen] && !client.marked.length,
                      @"Optional candidate shortcut chooses its actual page index");
        }
        NSCAssert(([preferences applyValues:@{QTPreferenceTraditionalChinese: @YES} error:&error]), @"Save traditional output");
        QTTestTypeText(c, client, @"fupan"); offset = client.committed.length;
        NSCAssert([[[c candidates:client][0] string] hasPrefix:@"復盤"], @"Traditional candidate label");
        key(c, client, @"1", kVK_ANSI_1, 0, NO);
        NSCAssert([[client.committed substringFromIndex:offset] isEqualToString:@"復盤"], @"Displayed and committed traditional text agree: got %@; pending %@", [client.committed substringFromIndex:offset], [c originalString:client].string);
        NSCAssert(([preferences applyValues:@{QTPreferenceASCIIPunctuation: @YES} error:&error]), @"Save ASCII punctuation");
        offset = client.committed.length;
        BOOL punctuationHandled = key(c, client, @",", kVK_ANSI_Comma, 0, NO);
        if (!punctuationHandled) [client insertText:@"," replacementRange:NSMakeRange(NSNotFound, NSNotFound)];
        NSCAssert([[client.committed substringFromIndex:offset] isEqualToString:@","], @"English punctuation setting takes effect");
        NSCAssert(([preferences applyValues:@{QTPreferenceFullWidth: @YES} error:&error]), @"Save full width");
        offset = client.committed.length;
        BOOL digitHandled = key(c, client, @"3", kVK_ANSI_3, 0, NO);
        if (!digitHandled) [client insertText:@"3" replacementRange:NSMakeRange(NSNotFound, NSNotFound)];
        NSCAssert([[client.committed substringFromIndex:offset] isEqualToString:@"３"],
                  @"Full-width digit should be ３, got %@", [client.committed substringFromIndex:offset]);
        NSCAssert(([preferences applyValues:@{QTPreferenceTraditionalChinese: @NO, QTPreferenceFullWidth: @NO,
            QTPreferenceASCIIPunctuation: @NO, QTPreferenceSemicolonQuoteSelection: @NO,
            QTPreferenceCustomPhrases: @[@{@"code": @"dz", @"text": @"本地短语测试", @"priority": @100},
                @{@"code": @"dz1a", @"text": @"字母数字短语", @"priority": @100},
                @{@"code": @"12", @"text": @"数字短语", @"priority": @100}]} error:&error]), @"Feature preferences saved");
        QTTestTypeText(c, client, @"shi");
        NSString *pinned = QTOriginalCandidate([c candidates:client][2]);
        QTTestPanel.ruleHandler(2, @"pin");
        NSCAssert([QTOriginalCandidate([c candidates:client][0]) isEqualToString:pinned], @"Pin moves real candidate immediately");
        offset = client.committed.length; QTTestPanel.selectionHandler(0);
        NSCAssert([[client.committed substringFromIndex:offset] isEqualToString:pinned], @"Pinned index commits correct native text");
        QTTestTypeText(c, client, @"shi"); QTTestPanel.ruleHandler(0, @"hide");
        for (NSAttributedString *candidate in [c candidates:client]) NSCAssert(![QTOriginalCandidate(candidate) isEqualToString:pinned], @"Hidden rule applies in native menu");
        key(c, client, @"", kVK_Escape, 0, NO);
        QTTestTypeText(c, client, @"dz");
        NSCAssert([QTOriginalCandidate([c candidates:client][0]) isEqualToString:@"本地短语测试"], @"Exact custom phrase is native first candidate");
        offset = client.committed.length; key(c, client, @" ", kVK_Space, 0, NO);
        NSCAssert([[client.committed substringFromIndex:offset] isEqualToString:@"本地短语测试"], @"Custom phrase selected normally");
        QTTestTypeText(c, client, @"dz1a");
        NSCAssert([[c originalString:client].string isEqualToString:@"dz1a"], @"Explicit numeric code retains composition");
        NSCAssert([QTOriginalCandidate([c candidates:client][0]) isEqualToString:@"字母数字短语"], @"Alphanumeric custom phrase native first");
        offset = client.committed.length; key(c, client, @" ", kVK_Space, 0, NO);
        NSCAssert([[client.committed substringFromIndex:offset] isEqualToString:@"字母数字短语"], @"Alphanumeric custom phrase commits once");
        QTTestTypeText(c, client, @"12");
        NSCAssert([QTOriginalCandidate([c candidates:client][0]) isEqualToString:@"数字短语"], @"Explicit all-digit code remains selectable");
        offset = client.committed.length; key(c, client, @" ", kVK_Space, 0, NO);
        NSCAssert([[client.committed substringFromIndex:offset] isEqualToString:@"数字短语"], @"Digit custom phrase commits once");
        QTTestTypeText(c, client, @"v1+2*3");
        NSCAssert([[c originalString:client].string isEqualToString:@"v1+2*3"], @"V digits/operators remain composition: %@", [c originalString:client].string);
        NSCAssert([QTOriginalCandidate([c candidates:client][0]) isEqualToString:@"7"], @"Calculator candidate matches expression");
        offset = client.committed.length; QTTestPanel.selectionHandler(0);
        NSCAssert([[client.committed substringFromIndex:offset] isEqualToString:@"7"] && !client.marked.length, @"Calculator click is a single commit");
        QTTestTypeText(c, client, @"vsymbol");
        NSCAssert([c candidates:client].count == 9 && QTTestPanel.hasNextPage, @"Symbol candidates use native paging");
        QTTestPanel.pageHandler(1); NSCAssert(QTTestPanel.gridMode && [c candidates:client].count > 9, @"Symbols beyond the bar are reachable in the grid");
        if (QTTestPanel.hasNextPage) { QTTestPanel.pageHandler(1); NSCAssert(QTTestPanel.page == 1, @"The grid scrolls further"); }
        key(c, client, @"", kVK_Escape, 0, NO); key(c, client, @"", kVK_Escape, 0, NO);
        // #43 v 模式：v2 符号组不标编号、= 翻页；数字继续输入；日期、算式。
        QTTestTypeText(c, client, @"v2");
        NSCAssert([QTOriginalCandidate([c candidates:client][0]) isEqualToString:@"①"] && QTTestPanel.hidesNumbers, @"v2 numbered symbols without number labels");
        key(c, client, @"=", kVK_ANSI_Equal, 0, NO);
        NSCAssert(QTTestPanel.gridMode && [[c originalString:client].string isEqualToString:@"v2"], @"= pages v2 instead of typing (%@)", [c originalString:client].string);
        key(c, client, @"", kVK_Escape, 0, NO); key(c, client, @"", kVK_Escape, 0, NO);
        QTTestTypeText(c, client, @"v1314");
        NSCAssert([[c originalString:client].string isEqualToString:@"v1314"] &&
                  [QTOriginalCandidate([c candidates:client][0]) isEqualToString:@"一千三百一十四"], @"Digits continue v input: v1314");
        key(c, client, @"", kVK_Escape, 0, NO);
        QTTestTypeText(c, client, @"v2026.11.2");
        NSCAssert([QTOriginalCandidate([c candidates:client][0]) isEqualToString:@"2026年11月2日"], @"v2026.11.2 date first");
        key(c, client, @"", kVK_Escape, 0, NO);
        QTTestTypeText(c, client, @"vcalc1-2");
        NSCAssert([QTOriginalCandidate([c candidates:client][0]) isEqualToString:@"-1"], @"vcalc1-2 keeps - as an operator");
        key(c, client, @"", kVK_Escape, 0, NO);
        QTTestTypeText(c, client, @"shi");
        NSCAssert(!QTTestPanel.hidesNumbers, @"Numbers return for pinyin");
        key(c, client, @"", kVK_Escape, 0, NO);
        // #43 u 模式：部件拼音出字，选中上屏。
        QTTestTypeText(c, client, @"ushijiu");
        NSCAssert([QTOriginalCandidate([c candidates:client][0]) isEqualToString:@"尻"], @"ushijiu -> 尻 first");
        offset = client.committed.length; key(c, client, @" ", kVK_Space, 0, NO);
        NSCAssert([[client.committed substringFromIndex:offset] isEqualToString:@"尻"], @"u-mode candidate commits");
        NSCAssert(([preferences applyValues:@{QTPreferencePageMinusEqual: @NO, QTPreferencePageCommaPeriod: @YES,
            QTPreferencePageTab: @YES} error:&error]), @"Paging preference saved");
        QTTestTypeText(c, client, @"shi"); key(c, client, @".", kVK_ANSI_Period, 0, NO);
        NSCAssert(QTTestPanel.gridMode, @"Period page option unfolds the grid");
        // #36：网格里 Shift+Tab 逐个往前，退到网格第一个之前才收起。
        NSInteger stepped = QTTestPanel.highlightedIndex;
        key(c, client, @"\t", kVK_Tab, 0, NO);
        NSCAssert(QTTestPanel.gridMode && QTTestPanel.highlightedIndex == stepped + 1, @"#36 Tab moves one forward in the grid");
        NSUInteger backs = 0;
        while (QTTestPanel.gridMode && backs < 200) { key(c, client, @"\t", kVK_Tab, NSEventModifierFlagShift, NO); ++backs; }
        NSCAssert(!QTTestPanel.gridMode && backs == (NSUInteger)stepped + 2, @"Shift Tab steps back one at a time, then folds (%lu)", (unsigned long)backs);
        key(c, client, @"", kVK_Escape, 0, NO);
        [c deactivateServer:client]; [engine stop];
        testPendingBoundaries(c, client, @(argv[1]), @(argv[2]));
        puts("PASS: Shift tap/IMK keyCode delta/chords/hold/both sides, Caps independent overlay, raw and partial commit, alias repeat, mouse and focus boundaries, #35 boundaries while the engine prepares (real controller/librime, simulated IMK)");
    }
    return 0;
}
