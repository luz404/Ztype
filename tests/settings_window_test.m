// #80 设置窗口分页回归：每个偏好键都在某一页里、能读写（自动列举，防丢项）；每页放得下、不用整页滚动；
// 切换分类不崩、记住上次的分类；#70 挂载点；打开窗口 / 切换分类耗时。
// 用临时偏好目录、窗口状态放内存（QTMemoryDefaults），不碰真实设置、不留 plist；窗口透明、不抢焦点。
// 用法：settings-window-test TEMP_DIR            —— 回归 + 计时
//       settings-window-test TEMP_DIR --snapshot OUT_DIR —— 每个分类浅色 / 深色各一张截图（docs/设计规范截图/设置-*.png）
#import <Cocoa/Cocoa.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import "../src/QTPreferencesWindow.h"

@interface QTPreferencesWindow (TestActions)
- (void)reloadFromPreferences;
- (void)saveSettings:(id)sender;
@end

// 窗口状态（上次的分类、窗口位置）只放内存，不在 ~/Library/Preferences 留文件。
@interface QTMemoryDefaults : NSUserDefaults
@property(nonatomic, strong) NSMutableDictionary *values;
@end
@implementation QTMemoryDefaults
- (id)objectForKey:(NSString *)key { return _values[key]; }
- (NSString *)stringForKey:(NSString *)key { id value = _values[key]; return [value isKindOfClass:NSString.class] ? value : nil; }
- (void)setObject:(id)value forKey:(NSString *)key { if (!_values) _values = [NSMutableDictionary dictionary]; _values[key] = value; }
- (void)removeObjectForKey:(NSString *)key { [_values removeObjectForKey:key]; }
@end

static int failures = 0, checks = 0;
static void Check(BOOL condition, NSString *message) {
    checks++;
    if (!condition) { failures++; fprintf(stderr, "FAIL: %s\n", message.UTF8String); }
}
static double Now(void) { return CACurrentMediaTime() * 1000; }
static double Percentile(NSArray<NSNumber *> *values, double p) {
    NSArray *sorted = [values sortedArrayUsingSelector:@selector(compare:)];
    return [sorted[(NSUInteger)MIN(sorted.count - 1, (NSUInteger)(sorted.count * p))] doubleValue];
}
static NSArray<NSView *> *AllSubviews(NSView *view) {
    NSMutableArray *views = [NSMutableArray array];
    for (NSView *child in view.subviews) { [views addObject:child]; [views addObjectsFromArray:AllSubviews(child)]; }
    return views;
}
static id Find(NSView *root, NSString *identifier) {
    for (NSView *view in AllSubviews(root)) if ([view.identifier isEqualToString:identifier]) return view;
    return nil;
}
static NSSet *AllFeatures(QTPreferences *preferences) {
    NSMutableSet *features = [NSMutableSet setWithArray:preferences.snapshot.allKeys];
    [features addObject:QTPreferencesFeatureAIConfiguration];
    return features;
}
// 窗口画出来但看不见、不接鼠标：不打扰正在用这台 Mac 的人。
static void PrepareInvisible(QTPreferencesWindow *settings) {
    settings.window.alphaValue = 0;
    settings.window.ignoresMouseEvents = YES;
    [settings.window orderFrontRegardless];
}
static void Display(QTPreferencesWindow *settings) {
    [settings.window displayIfNeeded];
    [CATransaction flush];
}

static void Snapshot(QTPreferencesWindow *settings, NSString *directory) {
    PrepareInvisible(settings);
    // #70 的位置画一个占位框，截图里看得出挂在哪。
    NSBox *placeholder = [[NSBox alloc] initWithFrame:NSMakeRect(0, 0, 540, 260)];
    placeholder.boxType = NSBoxCustom; placeholder.borderColor = NSColor.tertiaryLabelColor; placeholder.borderWidth = 1;
    placeholder.cornerRadius = 8; placeholder.fillColor = NSColor.clearColor; placeholder.titlePosition = NSNoTitle;
    NSTextField *text = [NSTextField labelWithString:@"QTAccuracyMetricsView（#70 准确度统计）挂载位置"];
    text.textColor = NSColor.tertiaryLabelColor; text.frame = NSMakeRect(16, 226, 420, 20);
    text.autoresizingMask = NSViewMinYMargin;
    [placeholder.contentView addSubview:text];
    [settings setAccuracyMetricsView:placeholder];
    NSView *content = settings.window.contentView;
    // 窗口底色是窗口框架画的，只截内容视图时补一块同色的底（只在截图里）。
    NSBox *backdrop = [[NSBox alloc] initWithFrame:content.bounds];
    backdrop.boxType = NSBoxCustom; backdrop.borderWidth = 0; backdrop.titlePosition = NSNoTitle;
    backdrop.fillColor = NSColor.windowBackgroundColor;
    [content addSubview:backdrop positioned:NSWindowBelow relativeTo:nil];
    for (NSString *pane in settings.paneIdentifiers) {
        for (NSArray *look in @[@[NSAppearanceNameAqua, @"浅色"], @[NSAppearanceNameDarkAqua, @"深色"]]) {
            settings.window.appearance = [NSAppearance appearanceNamed:look[0]];
            [settings selectPaneWithIdentifier:pane];
            [content layoutSubtreeIfNeeded];
            __block NSBitmapImageRep *rep;
            [settings.window.appearance performAsCurrentDrawingAppearance:^{
                rep = [content bitmapImageRepForCachingDisplayInRect:content.bounds];
                [content cacheDisplayInRect:content.bounds toBitmapImageRep:rep];
            }];
            NSString *name = [NSString stringWithFormat:@"设置-%@-%@.png", [[settings titleForPane:pane] stringByReplacingOccurrencesOfString:@" " withString:@""], look[1]];
            [[rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:[directory stringByAppendingPathComponent:name] atomically:YES];
            printf("%s\n", name.UTF8String);
        }
    }
}

int main(int argc, const char **argv) { @autoreleasepool {
    if (argc != 2 && argc != 4) { fprintf(stderr, "usage: settings-window-test TEMP_DIR [--snapshot OUT_DIR]\n"); return 2; }
    NSString *root = @(argv[1]);
    [NSApplication sharedApplication];
    NSApp.activationPolicy = NSApplicationActivationPolicyAccessory;
    // showPreferences 会激活应用；测试里不抢别人的焦点。
    method_setImplementation(class_getInstanceMethod(NSApplication.class, @selector(activateIgnoringOtherApps:)), imp_implementationWithBlock(^(id app, BOOL flag) {}));
    method_setImplementation(class_getInstanceMethod(NSWindow.class, @selector(makeKeyAndOrderFront:)), imp_implementationWithBlock(^(NSWindow *window, id sender) { [window orderFrontRegardless]; }));
    QTMemoryDefaults *state = [QTMemoryDefaults new];
    QTPreferences *preferences = [[QTPreferences alloc] initWithDirectory:[root stringByAppendingPathComponent:@"preferences"] error:NULL];
    NSSet *features = AllFeatures(preferences);

    if (argc == 4) {
        QTPreferencesWindow *settings = [[QTPreferencesWindow alloc] initWithPreferences:preferences enabledFeatures:features];
        settings.stateDefaults = state;
        Snapshot(settings, @(argv[3]));
        [settings close];
        return 0;
    }

    // ---- 1. 打开窗口耗时（第一次，含 AppKit 首次加载控件类）----
    double t0 = Now();
    QTPreferencesWindow *settings = [[QTPreferencesWindow alloc] initWithPreferences:preferences enabledFeatures:features];
    settings.stateDefaults = state;
    double t1 = Now();
    PrepareInvisible(settings);
    [settings showPreferences];
    Display(settings);
    double t2 = Now();
    NSView *content = settings.window.contentView;
    printf("打开窗口：构建 %.1f ms，显示第一页 %.1f ms，合计 %.1f ms；控件 %lu 个\n", t1 - t0, t2 - t1, t2 - t0, (unsigned long)AllSubviews(content).count);
    Check(t2 - t0 < 300, [NSString stringWithFormat:@"打开窗口 %.1f ms 应 < 300 ms", t2 - t0]);

    // ---- 2. 分类：侧栏、顺序、第一页 ----
    NSArray *expectedPanes = @[QTPreferencesPaneInput, QTPreferencesPaneAppearance, QTPreferencesPaneKeys, QTPreferencesPaneSymbols,
        QTPreferencesPaneSmart, QTPreferencesPanePhrases, QTPreferencesPaneVoice, QTPreferencesPaneAI, QTPreferencesPanePrivacy,
        QTPreferencesPaneAdvanced, QTPreferencesPaneAbout];
    Check([settings.paneIdentifiers isEqualToArray:expectedPanes], [NSString stringWithFormat:@"侧栏分类顺序：%@", settings.paneIdentifiers]);
    Check([settings.selectedPaneIdentifier isEqualToString:QTPreferencesPaneInput], @"没有记录时打开第一页「输入」");
    NSTableView *sidebar = Find(content, @"sidebar");
    Check(sidebar && sidebar.numberOfRows == (NSInteger)expectedPanes.count, @"侧栏行数 = 分类数");
    NSMutableArray *titles = [NSMutableArray array];
    for (NSString *pane in settings.paneIdentifiers) [titles addObject:[settings titleForPane:pane]];
    printf("分类：%s\n", [titles componentsJoinedByString:@" / "].UTF8String);

    // ---- 3. 每个偏好键都在窗口里（自动列举 snapshot 的全部键）----
    // 不在窗口里的只有这两个：文件格式版本号、输入方案（只有一个方案，没有可选项）。
    NSSet *notInWindow = [NSSet setWithArray:@[@"schemaVersion", QTPreferenceInputScheme]];
    NSDictionary *defaults = preferences.snapshot;
    NSUInteger listed = 0;
    for (NSString *key in [defaults.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        if ([notInWindow containsObject:key]) continue;
        listed++;
        NSString *pane = [settings paneIdentifierForPreferenceKey:key];
        Check(pane != nil, [NSString stringWithFormat:@"偏好键 %@ 在某一页里", key]);
        if (!pane) continue;
        Check([settings.paneIdentifiers containsObject:pane], [NSString stringWithFormat:@"%@ 所在的页 %@ 在侧栏里", key, pane]);
        NSView *control = Find([settings viewForPane:pane], [@"pref." stringByAppendingString:key]);
        Check(control != nil, [NSString stringWithFormat:@"%@ 的控件在「%@」页里", key, [settings titleForPane:pane]]);
    }
    printf("偏好键：%lu 个都在窗口里（另有 %lu 个不在窗口：schemaVersion、inputScheme）\n", (unsigned long)listed, (unsigned long)notInWindow.count);

    // ---- 4. 读写：每个开关 / 选项 / 文本框改成非默认值 → 保存 → 偏好变了 → 重新载入 → 控件照旧 ----
    NSMutableDictionary *expected = [NSMutableDictionary dictionary];
    for (NSString *key in defaults) {
        NSString *pane = [settings paneIdentifierForPreferenceKey:key];
        id control = pane ? Find([settings viewForPane:pane], [@"pref." stringByAppendingString:key]) : nil;
        if ([control isKindOfClass:NSPopUpButton.class]) {
            NSPopUpButton *popup = control;
            [popup selectItemAtIndex:(popup.indexOfSelectedItem + 1) % popup.numberOfItems];
            expected[key] = [key isEqualToString:QTPreferenceCandidateFontSize] ? @(popup.titleOfSelectedItem.integerValue) : popup.selectedItem.representedObject;
        } else if ([control isKindOfClass:NSButton.class]) {
            NSButton *box = control;
            box.state = box.state == NSControlStateValueOn ? NSControlStateValueOff : NSControlStateValueOn;
            expected[key] = @(box.state == NSControlStateValueOn);
        } else if ([control isKindOfClass:NSTextField.class]) {
            NSString *value = [key isEqualToString:QTPreferenceAIBaseURL] ? @"https://example.com/v1" : @"test-model";
            [control setStringValue:value]; expected[key] = value;
        }
    }
    NSTextView *applications = Find(content, [@"pref." stringByAppendingString:QTPreferenceEnglishApplicationBundleIDs]);
    applications.string = @"com.apple.Terminal\n  com.example.editor \n";
    expected[QTPreferenceEnglishApplicationBundleIDs] = @[@"com.apple.Terminal", @"com.example.editor"];
    NSMutableArray *phrases = [settings valueForKey:@"phrases"];
    [phrases addObject:[@{@"code": @"dz", @"text": @"本地自定义短语", @"priority": @100} mutableCopy]];
    expected[QTPreferenceCustomPhrases] = @[@{@"code": @"dz", @"text": @"本地自定义短语", @"priority": @100}];
    [settings saveSettings:nil];
    NSDictionary *saved = preferences.snapshot;
    NSUInteger roundTrips = 0;
    for (NSString *key in expected) {
        Check([saved[key] isEqual:expected[key]], [NSString stringWithFormat:@"保存后 %@ = %@（实际 %@）", key, expected[key], saved[key]]);
        roundTrips++;
    }
    // 规则表：偏好里先有一条，窗口载入后看得到，删掉再保存就没了。
    NSDictionary *rule = @{@"scheme": @"quiet_pinyin", @"input": @"ni", @"text": @"你", @"action": @"pin"};
    Check([preferences applyValues:@{QTPreferenceCandidateRules: @[rule]} error:NULL], @"写入一条候选规则");
    [settings reloadFromPreferences];
    NSTableView *rules = Find(content, [@"pref." stringByAppendingString:QTPreferenceCandidateRules]);
    Check(rules.numberOfRows == 1, @"规则表载入 1 条");
    [rules selectRowIndexes:[NSIndexSet indexSetWithIndex:0] byExtendingSelection:NO];
    [settings performSelector:@selector(removeRules:) withObject:nil];
    [settings saveSettings:nil];
    Check([preferences.snapshot[QTPreferenceCandidateRules] count] == 0, @"删掉规则保存后偏好里没有了");
    roundTrips++;
    // 重新载入：控件显示偏好里的值。
    [settings reloadFromPreferences];
    for (NSString *key in expected) {
        NSString *pane = [settings paneIdentifierForPreferenceKey:key];
        id control = Find([settings viewForPane:pane], [@"pref." stringByAppendingString:key]);
        if ([control isKindOfClass:NSPopUpButton.class] && ![key isEqualToString:QTPreferenceCandidateFontSize])
            Check([[control selectedItem].representedObject isEqual:expected[key]], [NSString stringWithFormat:@"重新载入 %@", key]);
        else if ([control isKindOfClass:NSPopUpButton.class])
            Check([[control titleOfSelectedItem] integerValue] == [expected[key] integerValue], @"重新载入字号");
        else if ([control isKindOfClass:NSButton.class])
            Check(([control state] == NSControlStateValueOn) == [expected[key] boolValue], [NSString stringWithFormat:@"重新载入 %@", key]);
    }
    Check([applications.string isEqualToString:@"com.apple.Terminal\ncom.example.editor"], @"重新载入默认英文应用");
    Check([[settings valueForKey:@"phrases"] count] == 1, @"重新载入自定义短语");
    printf("读写：%lu 个键改成非默认值后保存、重新载入都对\n", (unsigned long)roundTrips);
    // 升级后设置照旧：用同一个偏好目录新开一份，值都还在。
    QTPreferences *reopened = [[QTPreferences alloc] initWithDirectory:preferences.directory error:NULL];
    Check([reopened.snapshot isEqualToDictionary:preferences.snapshot], @"新实例读到同样的设置（键名没变）");

    // ---- 5. 每页放得下：内容不超出页面、不需要整页滚动 ----
    for (NSString *pane in settings.paneIdentifiers) {
        NSView *view = [settings viewForPane:pane];
        CGFloat used = [settings usedHeightForPane:pane], maxY = 0, maxX = 0;
        for (NSView *child in view.subviews) { maxY = MAX(maxY, NSMaxY(child.frame)); maxX = MAX(maxX, NSMaxX(child.frame)); }
        Check(used <= settings.paneContentHeight && maxY <= settings.paneContentHeight && maxX <= NSWidth(view.bounds),
            [NSString stringWithFormat:@"「%@」放得下：用 %.0f / 底 %.0f / 右 %.0f，可用 %.0f×%.0f", [settings titleForPane:pane], used, maxY, maxX, NSWidth(view.bounds), settings.paneContentHeight]);
        Check(view.enclosingScrollView == nil, [NSString stringWithFormat:@"「%@」没有整页滚动", [settings titleForPane:pane]]);
        printf("  %s：%.0f / %.0f pt\n", [settings titleForPane:pane].UTF8String, used, settings.paneContentHeight);
    }

    // ---- 6. 切换分类：每次只显示一页、标题对、不崩；计时 ----
    // 第一次切到某页要现搭这一页（只搭打开时那一页，其余用到才搭），单独计时。
    QTPreferencesWindow *fresh = [[QTPreferencesWindow alloc] initWithPreferences:preferences enabledFeatures:features];
    fresh.stateDefaults = state; PrepareInvisible(fresh); Display(fresh);
    NSMutableArray *firstVisits = [NSMutableArray array];
    for (NSString *pane in fresh.paneIdentifiers) { double a = Now(); [fresh selectPaneWithIdentifier:pane]; Display(fresh); [firstVisits addObject:@(Now() - a)]; }
    [fresh close];
    // 先在「输入」页改了没保存，再第一次打开别的页：「输入」页的改动还在，保存时一起写入。
    QTPreferencesWindow *edits = [[QTPreferencesWindow alloc] initWithPreferences:preferences enabledFeatures:features];
    edits.stateDefaults = state;
    NSButton *shift = Find([edits viewForPane:QTPreferencesPaneInput], [@"pref." stringByAppendingString:QTPreferenceShiftToggleEnabled]);
    BOOL shiftBefore = [preferences.snapshot[QTPreferenceShiftToggleEnabled] boolValue];
    shift.state = shiftBefore ? NSControlStateValueOff : NSControlStateValueOn;
    [edits selectPaneWithIdentifier:QTPreferencesPaneSymbols];
    NSButton *pair = Find([edits viewForPane:QTPreferencesPaneSymbols], [@"pref." stringByAppendingString:QTPreferencePairSymbols]);
    BOOL pairBefore = [preferences.snapshot[QTPreferencePairSymbols] boolValue];
    pair.state = pairBefore ? NSControlStateValueOff : NSControlStateValueOn;
    Check((shift.state == NSControlStateValueOn) == !shiftBefore, @"现搭别的页不冲掉「输入」页没保存的改动");
    [edits saveSettings:nil];
    Check([preferences.snapshot[QTPreferenceShiftToggleEnabled] boolValue] == !shiftBefore && [preferences.snapshot[QTPreferencePairSymbols] boolValue] == !pairBefore,
        @"两页的改动一起保存");
    [edits close];
    printf("第一次切到各页（现搭）：p50 %.2f ms，最长 %.2f ms\n", Percentile(firstVisits, .5), Percentile(firstVisits, 1));
    Check(Percentile(firstVisits, 1) < 100, @"第一次切到任何一页 < 100 ms");
    [firstVisits removeAllObjects];
    NSMutableArray *switches = [NSMutableArray array];
    for (int round = 0; round < 21; round++) {
        for (NSString *pane in settings.paneIdentifiers) {
            double a = Now();
            [settings selectPaneWithIdentifier:pane];
            Display(settings);
            if (round) [switches addObject:@(Now() - a)]; else [firstVisits addObject:@(Now() - a)];
            if (round) continue;
            NSUInteger visible = 0;
            for (NSString *other in settings.paneIdentifiers) if (![settings viewForPane:other].hidden) visible++;
            Check(visible == 1 && ![settings viewForPane:pane].hidden, [NSString stringWithFormat:@"切到「%@」只显示这一页", [settings titleForPane:pane]]);
            Check(sidebar.selectedRow == (NSInteger)[settings.paneIdentifiers indexOfObject:pane], @"侧栏选中行跟着走");
        }
    }
    // 侧栏点选（表格选中行变化）也能切页。
    [sidebar selectRowIndexes:[NSIndexSet indexSetWithIndex:3] byExtendingSelection:NO];
    Check([settings.selectedPaneIdentifier isEqualToString:settings.paneIdentifiers[3]], @"侧栏选中第 4 行就切到第 4 页");
    [settings selectPaneWithIdentifier:@"no-such-pane"];
    Check([settings.selectedPaneIdentifier isEqualToString:settings.paneIdentifiers[3]], @"未知分类不切换、不崩");
    double switchP50 = Percentile(switches, .5), switchP95 = Percentile(switches, .95);
    printf("切换分类（已搭好）：%lu 次，p50 %.2f ms，p95 %.2f ms，最长 %.2f ms\n", (unsigned long)switches.count, switchP50, switchP95, Percentile(switches, 1));
    Check(switchP95 < 16, [NSString stringWithFormat:@"切换分类 p95 %.2f ms 应 < 16 ms（一帧）", switchP95]);
    // 「关于」页标题保持 #31 的「关于 Ztype」。
    [settings selectPaneWithIdentifier:QTPreferencesPaneAbout];
    BOOL aboutTitle = NO;
    for (NSView *view in AllSubviews(content))
        if ([view isKindOfClass:NSTextField.class] && !view.hidden && [((NSTextField *)view).stringValue isEqualToString:@"关于 Ztype"]) aboutTitle = YES;
    Check(aboutTitle, @"关于页标题「关于 Ztype」");

    // ---- 7. 滚轮：页面本身不滚（以前长页面滚到列表上就被列表吃掉）----
    [settings selectPaneWithIdentifier:QTPreferencesPaneAdvanced];
    NSView *advanced = [settings viewForPane:QTPreferencesPaneAdvanced];
    NSRect before = advanced.frame;
    for (int i = 0; i < 60; i++) {
        CGEventRef cg = CGEventCreateScrollWheelEvent(NULL, kCGScrollEventUnitPixel, 1, i < 30 ? -12 : 12);
        NSEvent *event = [NSEvent eventWithCGEvent:cg]; CFRelease(cg);
        [advanced scrollWheel:event];
    }
    Check(NSEqualRects(before, advanced.frame), @"滚轮不移动整页");

    // ---- 8. 记住上次的分类 ----
    [settings selectPaneWithIdentifier:QTPreferencesPaneSymbols];
    Check([[state stringForKey:QTPreferencesSelectedPaneDefaultsKey] isEqualToString:QTPreferencesPaneSymbols], @"切页时记下分类");
    [settings.window setFrameOrigin:NSMakePoint(123, 145)];
    [settings close];
    Check(state.values[QTPreferencesWindowFrameDefaultsKey] != nil, @"关窗时记下窗口位置");
    QTPreferencesWindow *again = [[QTPreferencesWindow alloc] initWithPreferences:preferences enabledFeatures:features];
    again.stateDefaults = state;
    again.window.alphaValue = 0; again.window.ignoresMouseEvents = YES; // 不先放到屏幕上：showPreferences 才会恢复位置
    [again showPreferences];
    Check([again.selectedPaneIdentifier isEqualToString:QTPreferencesPaneSymbols], @"再打开回到「符号与格式」");
    Check(NSEqualPoints(again.window.frame.origin, NSMakePoint(123, 145)), [NSString stringWithFormat:@"再打开回到上次的位置：%@", NSStringFromPoint(again.window.frame.origin)]);
    [state setObject:@"removed-in-future" forKey:QTPreferencesSelectedPaneDefaultsKey];
    [again showPreferences];
    Check([again.selectedPaneIdentifier isEqualToString:QTPreferencesPaneSymbols], @"记录的分类不存在时不崩，停在当前页");
    [again close];

    // ---- 9. 功能没开的分类不出现；键照样不丢（没开的功能本来就不显示）----
    NSMutableSet *noVoice = [features mutableCopy];
    [noVoice minusSet:[NSSet setWithArray:@[QTPreferenceVoiceHotkey, QTPreferenceVoiceLexiconCorrection, QTPreferenceSystemSpeechEnabled, QTPreferencesFeatureAIConfiguration]]];
    QTPreferencesWindow *slim = [[QTPreferencesWindow alloc] initWithPreferences:preferences enabledFeatures:noVoice];
    slim.stateDefaults = state;
    Check(![slim.paneIdentifiers containsObject:QTPreferencesPaneVoice] && ![slim.paneIdentifiers containsObject:QTPreferencesPaneAI],
        @"没有语音 / AI 功能时不显示这两页");
    Check(slim.paneIdentifiers.count == expectedPanes.count - 2, @"其余分类都在");
    [state setObject:QTPreferencesPaneVoice forKey:QTPreferencesSelectedPaneDefaultsKey];
    PrepareInvisible(slim);
    [slim showPreferences];
    Check([slim.selectedPaneIdentifier isEqualToString:QTPreferencesPaneInput], @"上次是「语音输入」但这台没有：打开第一页");
    [slim close];

    // ---- 10. #70 挂载点 ----
    NSView *slot = Find([settings viewForPane:QTPreferencesPanePrivacy], @"accuracyMetricsSlot");
    Check(slot != nil && slot.subviews.count == 0, @"「隐私与数据」页有空的准确度统计位置");
    NSView *metrics = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 10, 10)];
    [settings setAccuracyMetricsView:metrics];
    Check(metrics.superview == slot && NSEqualRects(metrics.frame, slot.bounds), @"挂上的统计视图放满这块位置");
    [settings setAccuracyMetricsView:nil];
    Check(metrics.superview == nil && slot.subviews.count == 0, @"传 nil 取下");
    // 宿主（main.m）是建好窗口马上挂、这时「隐私与数据」页还没搭：搭页时要放进去（12-01 用户发现统计页是空的）。
    {
        QTPreferencesWindow *early = [[QTPreferencesWindow alloc] initWithPreferences:preferences enabledFeatures:features];
        NSView *earlyMetrics = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 10, 10)];
        [early setAccuracyMetricsView:earlyMetrics];
        NSView *earlySlot = Find([early viewForPane:QTPreferencesPanePrivacy], @"accuracyMetricsSlot");
        Check(earlySlot != nil && earlyMetrics.superview == earlySlot, @"窗口刚建好就挂、页面后搭：统计视图仍在「隐私与数据」页");
        [early close];
    }

    // ---- 11. 再开一次（已热身）的耗时，对照第一次 ----
    double w0 = Now();
    QTPreferencesWindow *warm = [[QTPreferencesWindow alloc] initWithPreferences:preferences enabledFeatures:features];
    warm.stateDefaults = state;
    PrepareInvisible(warm); [warm showPreferences]; Display(warm);
    printf("再开一次（已热身）：%.1f ms\n", Now() - w0);
    [warm close];

    if (failures) { fprintf(stderr, "settings window test: %d/%d failure(s)\n", failures, checks); return 1; }
    printf("settings window test: %d checks passed\n", checks);
} return 0; }
