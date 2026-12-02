#import "QTPreferencesWindow.h"
#import "QTTextImport.h"
#import "QTForeignDictionary.h"
#import "QTRimeEngine.h"
#import "QTVersionInfo.h"
#import <objc/message.h>

NSString *const QTPreferencesFeatureAIConfiguration = @"aiConfiguration";
NSString *const QTPreferencesPaneInput = @"input";
NSString *const QTPreferencesPaneAppearance = @"appearance";
NSString *const QTPreferencesPaneKeys = @"keys";
NSString *const QTPreferencesPaneSymbols = @"symbols";
NSString *const QTPreferencesPaneSmart = @"smart";
NSString *const QTPreferencesPanePhrases = @"phrases";
NSString *const QTPreferencesPaneVoice = @"voice";
NSString *const QTPreferencesPaneAI = @"ai";
NSString *const QTPreferencesPanePrivacy = @"privacy";
NSString *const QTPreferencesPaneAdvanced = @"advanced";
NSString *const QTPreferencesPaneAbout = @"about";
NSString *const QTPreferencesSelectedPaneDefaultsKey = @"QTPreferencesSelectedPane";
NSString *const QTPreferencesWindowFrameDefaultsKey = @"QTPreferencesWindowFrame";

// #80 版式：左侧栏 + 右侧一页一类；每页内容必须放得下（tests/settings_window_test.m 检查），不再有整页滚动。
static const CGFloat QTSettingsWidth = 780, QTSettingsHeight = 600;
static const CGFloat QTSidebarWidth = 196, QTBottomBarHeight = 56, QTHeaderHeight = 54;
static const CGFloat QTPageMargin = 24, QTGroupPadding = 14;

@interface QTPreferencesFlippedView : NSView
@end
@implementation QTPreferencesFlippedView
- (BOOL)isFlipped { return YES; }
@end

// 侧栏选中行：圆角浅色强调底、文字不反白（浅色 / 深色、窗口在不在前台都看得清）。
@interface QTPreferencesSidebarRow : NSTableRowView
@end
@implementation QTPreferencesSidebarRow
- (BOOL)isEmphasized { return NO; }
- (void)drawSelectionInRect:(NSRect)dirtyRect {
    NSRect rect = NSInsetRect(self.bounds, 0, 1);
    [[NSColor.controlAccentColor colorWithAlphaComponent:0.22] setFill];
    [[NSBezierPath bezierPathWithRoundedRect:rect xRadius:6 yRadius:6] fill];
}
@end

// 侧栏单独一个数据源：主窗口对象同时是两张 cell-based 表（短语、规则）的数据源，
// 不能再实现 view-based 的 tableView:viewForTableColumn:row:。
@interface QTPreferencesSidebar : NSObject <NSTableViewDataSource, NSTableViewDelegate>
@property(nonatomic, copy) NSArray<NSArray<NSString *> *> *items; // @[identifier, title, symbol]
@property(nonatomic, copy) void (^selectionHandler)(NSString *identifier);
@end
@implementation QTPreferencesSidebar
- (NSInteger)numberOfRowsInTableView:(NSTableView *)tableView { return (NSInteger)_items.count; }
- (NSView *)tableView:(NSTableView *)tableView viewForTableColumn:(NSTableColumn *)column row:(NSInteger)row {
    NSTableCellView *cell = [tableView makeViewWithIdentifier:@"pane" owner:nil];
    if (!cell) {
        cell = [[NSTableCellView alloc] initWithFrame:NSMakeRect(0, 0, 160, 28)];
        cell.identifier = @"pane";
        NSImageView *image = [[NSImageView alloc] initWithFrame:NSMakeRect(10, 6, 18, 18)];
        image.imageScaling = NSImageScaleProportionallyDown;
        image.contentTintColor = NSColor.controlAccentColor;
        NSTextField *text = [NSTextField labelWithString:@""];
        text.frame = NSMakeRect(36, 6, 130, 18);
        text.font = [NSFont systemFontOfSize:13];
        text.autoresizingMask = NSViewWidthSizable;
        text.lineBreakMode = NSLineBreakByTruncatingTail;
        [cell addSubview:image]; [cell addSubview:text];
        cell.imageView = image; cell.textField = text;
    }
    NSArray *item = _items[(NSUInteger)row];
    cell.textField.stringValue = item[1];
    NSImage *symbol = [NSImage imageWithSystemSymbolName:item[2] accessibilityDescription:item[1]];
    cell.imageView.image = symbol;
    return cell;
}
- (NSTableRowView *)tableView:(NSTableView *)tableView rowViewForRow:(NSInteger)row {
    return [QTPreferencesSidebarRow new];
}
- (void)tableViewSelectionDidChange:(NSNotification *)notification {
    NSTableView *table = notification.object;
    if (table.selectedRow >= 0 && (NSUInteger)table.selectedRow < _items.count && _selectionHandler)
        _selectionHandler(_items[(NSUInteger)table.selectedRow][0]);
}
@end

@interface QTPreferencesWindow () <NSTableViewDataSource, NSTableViewDelegate, NSWindowDelegate>
@end

@implementation QTPreferencesWindow {
    QTPreferencesFlippedView *_form;           // 正在搭建的那一页
    NSString *_formPane;
    NSBox *_group;                             // 正在搭建的分组卡片
    NSTextField *_groupTitle;
    CGFloat _groupTop, _groupStart;
    NSMutableDictionary<NSString *, NSControl *> *_controls;
    NSMutableDictionary<NSString *, NSString *> *_paneForKey;
    NSMutableDictionary<NSString *, QTPreferencesFlippedView *> *_panes;
    NSMutableDictionary<NSString *, NSNumber *> *_paneHeights;
    NSMutableArray<NSArray<NSString *> *> *_paneItems;
    QTPreferencesSidebar *_sidebar;
    NSTableView *_sidebarTable;
    NSTextField *_header;
    NSView *_pageArea;
    NSView *_accuracySlot;
    NSView *_accuracyView;   // 宿主挂进来的统计视图；页面可能还没搭，先存着，搭页时放进去
    NSTextView *_applications;
    NSTableView *_phraseTable;
    NSTableView *_ruleTable;
    NSMutableArray *_rules;
    NSMutableArray<NSMutableDictionary *> *_phrases;
    NSSecureTextField *_keyField;
    NSTextField *_status;
    NSButton *_saveButton;
    NSDictionary *_loadedValues;
    CGFloat _nextY;
}

- (instancetype)initWithPreferences:(QTPreferences *)preferences enabledFeatures:(NSSet<NSString *> *)features {
    NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, QTSettingsWidth, QTSettingsHeight)
        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable
        backing:NSBackingStoreBuffered defer:NO];
    self = [super initWithWindow:window];
    if (!self) return nil;
    _preferences = preferences;
    _enabledFeatures = [features copy];
    _controls = [NSMutableDictionary dictionary];
    _paneForKey = [NSMutableDictionary dictionary];
    _panes = [NSMutableDictionary dictionary];
    _paneHeights = [NSMutableDictionary dictionary];
    _paneItems = [NSMutableArray array];
    _phrases = [NSMutableArray array];
    _rules = [NSMutableArray array];
    _stateDefaults = NSUserDefaults.standardUserDefaults;
    window.title = @"Ztype 设置";
    window.releasedWhenClosed = NO;
    window.delegate = self;
    [window center];

    NSView *content = window.contentView;
    [self buildSidebarInView:content];
    CGFloat rightWidth = QTSettingsWidth - QTSidebarWidth;
    _header = [NSTextField labelWithString:@""];
    _header.font = [NSFont systemFontOfSize:20 weight:NSFontWeightBold];
    _header.frame = NSMakeRect(QTSidebarWidth + QTPageMargin, QTSettingsHeight - QTHeaderHeight + 4, rightWidth - 2 * QTPageMargin, 28);
    [content addSubview:_header];
    _pageArea = [[NSView alloc] initWithFrame:NSMakeRect(QTSidebarWidth, QTBottomBarHeight, rightWidth, self.paneContentHeight)];
    [content addSubview:_pageArea];
    [self buildBottomBarInView:content rightWidth:rightWidth];

    // 常用的在前；危险、少用的在「高级」；最后是「关于」。只有窗口第一次显示的那一页在这里搭好，
    // 别的页第一次切过去时才搭（features 里一项都没开的页不出现在侧栏）。
    [self declarePane:QTPreferencesPaneInput title:@"输入" symbol:@"keyboard" features:@[QTPreferenceShiftToggleEnabled, QTPreferenceASCIIPunctuation, QTPreferenceFullWidth, QTPreferenceTraditionalChinese, QTPreferenceFuzzyRetroflex, QTPreferenceFuzzyNL, QTPreferenceFuzzyNasals, QTPreferenceFuzzyFH, QTPreferenceFuzzyRL, QTPreferenceFuzzyHuangWang] builder:@selector(buildInputPane)];
    [self declarePane:QTPreferencesPaneAppearance title:@"外观" symbol:@"paintbrush" features:@[QTPreferenceTheme, QTPreferenceCandidateFontSize, QTPreferenceShowEnglishGlosses] builder:@selector(buildAppearancePane)];
    [self declarePane:QTPreferencesPaneKeys title:@"按键" symbol:@"command" features:@[QTPreferenceSemicolonQuoteSelection, QTPreferenceCommandTapSelection, QTPreferencePageMinusEqual, QTPreferencePageBrackets, QTPreferencePageCommaPeriod, QTPreferencePageTab] builder:@selector(buildKeysPane)];
    [self declarePane:QTPreferencesPaneSymbols title:@"符号与格式" symbol:@"textformat" features:@[QTPreferencePairSymbols, QTPreferenceASCIIBetweenDigits, QTPreferenceSlashEnumeration, QTPreferenceSpaceChineseEnglish, QTPreferenceSpaceChineseNumber, QTPreferenceContinueList] builder:@selector(buildSymbolsPane)];
    [self declarePane:QTPreferencesPaneSmart title:@"智能输入" symbol:@"sparkles" features:@[QTPreferenceNeuralRerank, QTPreferenceAssociationEnabled, QTPreferenceEmojiCandidates, QTPreferenceTaxonomyTerms, QTPreferenceLearningEnabled, QTPreferencePasteLearningEnabled] builder:@selector(buildSmartPane)];
    [self declarePane:QTPreferencesPanePhrases title:@"短语与候选" symbol:@"text.bubble" features:@[QTPreferenceCustomPhrases, QTPreferenceCandidateRules] builder:@selector(buildPhrasesPane)];
    [self declarePane:QTPreferencesPaneVoice title:@"语音输入" symbol:@"mic" features:@[QTPreferenceVoiceHotkey, QTPreferenceVoiceLexiconCorrection, QTPreferenceSystemSpeechEnabled] builder:@selector(buildVoicePane)];
    [self declarePane:QTPreferencesPaneAI title:@"AI 服务" symbol:@"brain" features:@[QTPreferencesFeatureAIConfiguration] builder:@selector(buildAIPane)];
    [self declarePane:QTPreferencesPanePrivacy title:@"隐私与数据" symbol:@"hand.raised" features:nil builder:@selector(buildPrivacyPane)];
    [self declarePane:QTPreferencesPaneAdvanced title:@"高级" symbol:@"gearshape.2" features:@[QTPreferenceEnglishApplicationBundleIDs, QTPreferenceLearningEnabled] builder:@selector(buildAdvancedPane)];
    [self declarePane:QTPreferencesPaneAbout title:@"关于" symbol:@"info.circle" features:nil builder:@selector(buildAboutPane)];

    _sidebar.items = _paneItems;
    [_sidebarTable reloadData];
    [self reloadFromPreferences];
    if (_paneItems.count) [self selectPaneWithIdentifier:_paneItems[0][0] remember:NO];
    return self;
}

#pragma mark - Pane contents

- (void)buildInputPane {
    [self beginGroup:@"中英切换"];
    [self addCheckbox:QTPreferenceShiftToggleEnabled title:@"单按 Shift 切换中文 / 英文"];
    [self endGroup];
    [self beginGroup:@"标点与字符"];
    [self addCheckbox:QTPreferenceASCIIPunctuation title:@"使用英文标点（关闭时使用中文标点）"];
    [self addCheckbox:QTPreferenceFullWidth title:@"使用全角字符（关闭时使用半角）"];
    [self addCheckbox:QTPreferenceTraditionalChinese title:@"输出繁体中文（关闭时输出简体）"];
    [self endGroup];
    [self beginGroup:@"模糊拼音（打错也能出对的字）"];
    [self addCheckbox:QTPreferenceFuzzyRetroflex title:@"平翘舌（z / zh、c / ch、s / sh）"];
    [self addCheckbox:QTPreferenceFuzzyNL title:@"n / l"];
    [self addCheckbox:QTPreferenceFuzzyNasals title:@"前后鼻音（an / ang、en / eng、in / ing）"];
    [self addCheckbox:QTPreferenceFuzzyFH title:@"f / h（fei / hui、fan / huan、feng / hong）"];
    [self addCheckbox:QTPreferenceFuzzyRL title:@"r / l（ran / lan、rou / lou）"];
    [self addCheckbox:QTPreferenceFuzzyHuangWang title:@"huang / wang"];
    [self endGroup];
}

- (void)buildAppearancePane {
    [self beginGroup:@"候选框"];
    if ([_enabledFeatures containsObject:QTPreferenceTheme]) [self addChoice:QTPreferenceTheme title:@"主题" options:@[
        @[@"跟随系统", @"system"], @[@"浅色", @"light"], @[@"深色", @"dark"]]];
    if ([_enabledFeatures containsObject:QTPreferenceCandidateFontSize]) {
        NSMutableArray *sizes = [NSMutableArray array];
        for (NSInteger value = 11; value <= 22; ++value) [sizes addObject:@[[NSString stringWithFormat:@"%ld", (long)value], @(value)]];
        [self addChoice:QTPreferenceCandidateFontSize title:@"候选字号" options:sizes];
    }
    [self addCheckbox:QTPreferenceShowEnglishGlosses title:@"在中文候选后显示英文释义"];
    [self endGroup];
}

- (void)buildKeysPane {
    [self beginGroup:@"候选词选择"];
    [self addCheckbox:QTPreferenceSemicolonQuoteSelection title:@"分号 / 单引号选择第 2 / 第 3 候选"];
    [self addCheckbox:QTPreferenceCommandTapSelection title:@"单按左 / 右 Command 选择第 2 / 第 3 候选"];
    [self endGroup];
    [self beginGroup:@"展开候选（网格里逐个移动）"];
    [self addCheckbox:QTPreferencePageMinusEqual title:@"减号 / 等号"];
    [self addCheckbox:QTPreferencePageBrackets title:@"左右中括号"];
    [self addCheckbox:QTPreferencePageCommaPeriod title:@"逗号 / 句号"];
    [self addCheckbox:QTPreferencePageTab title:@"Shift Tab / Tab"];
    [self endGroup];
}

- (void)buildSymbolsPane {
    [self beginGroup:@"符号"];
    [self addCheckbox:QTPreferencePairSymbols title:@"成对补全括号和引号"];
    [self addCheckbox:QTPreferenceASCIIBetweenDigits title:@"数字之间使用英文小数点和冒号"];
    [self addCheckbox:QTPreferenceSlashEnumeration title:@"中文模式斜杠键输入顿号"];
    [self endGroup];
    [self beginGroup:@"排版"];
    [self addCheckbox:QTPreferenceSpaceChineseEnglish title:@"中文与英文间自动加空格"];
    [self addCheckbox:QTPreferenceSpaceChineseNumber title:@"中文与数字间自动加空格"];
    [self addCheckbox:QTPreferenceContinueList title:@"换行时继续列表编号"];
    [self endGroup];
}

- (void)buildSmartPane {
    [self beginGroup:@"候选"];
    if ([_enabledFeatures containsObject:QTPreferenceNeuralRerank]) [self addCheckbox:QTPreferenceNeuralRerank title:@"本地模型按上文调整整句候选（不联网）"];
    [self addCheckbox:QTPreferenceAssociationEnabled title:@"上屏后联想下一个词（按 Tab 或鼠标选，数字、空格、回车照常）"];
    [self addCheckbox:QTPreferenceEmojiCandidates title:@"Emoji 候选（在微信里给微信表情代码）"];
    [self addCheckbox:QTPreferenceTaxonomyTerms title:@"收录生物分类名（××属、××科）"];
    [self endGroup];
    [self beginGroup:@"学习"];
    [self addCheckbox:QTPreferenceLearningEnabled title:@"记住我的选词习惯"];
    [self addCheckbox:QTPreferencePasteLearningEnabled title:@"从粘贴的文字学习新词"];
    if ([_enabledFeatures containsObject:QTPreferenceLearningEnabled]) {
        [self addDescription:@"暂停学习时暂用基础词频，已有记忆仍保留。导入词库在「高级」里。"];
        [self addButtons:@[@[@"导出词库…", @"export"], @[@"备份词库…", @"backup"]] action:@selector(manageDictionary:)];
    }
    [self endGroup];
}

- (void)buildPhrasesPane {
    if ([_enabledFeatures containsObject:QTPreferenceCustomPhrases]) [self addPhraseEditor];
    if ([_enabledFeatures containsObject:QTPreferenceCandidateRules]) [self addRuleEditor];
}

- (void)buildVoicePane {
    if ([_enabledFeatures containsObject:QTPreferenceVoiceHotkey]) {
        [self beginGroup:@"本地语音输入"];
        [self addChoice:QTPreferenceVoiceHotkey title:@"长按说话的键" options:@[
            @[@"Fn（🌐）", @"fn"], @[@"右边的 Option", @"rightOption"], @[@"右边的 Command", @"rightCommand"],
            @[@"右边的 Control", @"rightControl"], @[@"关闭语音输入", @"off"]]];
        [self addCheckbox:QTPreferenceVoiceLexiconCorrection title:@"纠正同音、近音错字（用我的词库和内置的古诗文、成语）"];
        NSString *note = @"按住说话，松开后文字直接打到光标处。用系统自带的端侧模型识别，声音不离开这台 Mac；第一次使用会请求麦克风权限。";
        NSNumber *fnUsage = CFBridgingRelease(CFPreferencesCopyAppValue(CFSTR("AppleFnUsageType"), CFSTR("com.apple.HIToolbox")));
        if (![fnUsage isKindOfClass:NSNumber.class] || fnUsage.integerValue != 0)
            note = [note stringByAppendingString:@"\n用 Fn 时：请到「系统设置 › 键盘」把「按下 🌐 键时」改成「不执行任何操作」，否则系统会同时切换输入法或弹出听写。"];
        [self addDescription:note];
        [self endGroup];
    }
    if ([_enabledFeatures containsObject:QTPreferenceSystemSpeechEnabled]) {
        [self beginGroup:@"系统语音"];
        [self addCheckbox:QTPreferenceSystemSpeechEnabled title:@"启用系统语音输入"];
        [self addDescription:@"仅在主动使用语音功能时请求麦克风与系统语音权限。"];
        [self endGroup];
    }
}

- (void)buildAIPane {
    if ([_enabledFeatures containsObject:QTPreferencesFeatureAIConfiguration]) [self addAIEditor];
}

- (void)buildPrivacyPane {
    [self beginGroup:@"剪贴板"];
    [self addCheckbox:QTPreferenceClipboardHistoryEnabled title:@"在本机保存新复制的文本（最多 100 条，保留 7 天）"];
    [self endGroup];
    [self beginGroup:nil];
    [self addDescription:@"设置、学习到的词和统计只保存在这台 Mac 上，不上传。"];
    [self endGroup];
    [self addAccuracySlot];
}

- (void)buildAdvancedPane {
    if ([_enabledFeatures containsObject:QTPreferenceEnglishApplicationBundleIDs]) [self addApplicationsEditor];
    if ([_enabledFeatures containsObject:QTPreferenceLearningEnabled]) {
        [self beginGroup:@"导入词库"];
        [self addDescription:@"导入会先备份原生词库，再合并标准拼音和选词次数。"];
        [self addButtons:@[@[@"导入词库…", @"merge"], @[@"从其他输入法导入…", @"foreign"]] action:@selector(manageDictionary:)];
        [self endGroup];
    }
}

- (void)buildAboutPane {
    [self addAboutSection];
}


#pragma mark - Frame

- (CGFloat)paneContentHeight { return QTSettingsHeight - QTBottomBarHeight - QTHeaderHeight; }

- (void)buildSidebarInView:(NSView *)content {
    NSVisualEffectView *background = [[NSVisualEffectView alloc] initWithFrame:NSMakeRect(0, 0, QTSidebarWidth, QTSettingsHeight)];
    background.material = NSVisualEffectMaterialSidebar;
    background.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    background.state = NSVisualEffectStateFollowsWindowActiveState;
    [content addSubview:background];
    NSBox *divider = [[NSBox alloc] initWithFrame:NSMakeRect(QTSidebarWidth - 1, 0, 1, QTSettingsHeight)];
    divider.boxType = NSBoxSeparator;
    [content addSubview:divider];
    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(10, 0, QTSidebarWidth - 21, QTSettingsHeight - 14)];
    scroll.drawsBackground = NO;
    scroll.hasVerticalScroller = NO;
    scroll.borderType = NSNoBorder;
    _sidebarTable = [[NSTableView alloc] initWithFrame:scroll.bounds];
    _sidebarTable.identifier = @"sidebar";
    // 不用 SourceList 样式：它的选中是一块毛玻璃，离屏截图里画成黑色；选中底色自己画（QTPreferencesSidebarRow）。
    _sidebarTable.style = NSTableViewStylePlain;
    _sidebarTable.intercellSpacing = NSMakeSize(0, 2);
    _sidebarTable.selectionHighlightStyle = NSTableViewSelectionHighlightStyleRegular;
    _sidebarTable.headerView = nil;
    _sidebarTable.rowHeight = 30;
    _sidebarTable.backgroundColor = NSColor.clearColor;
    _sidebarTable.allowsEmptySelection = NO;
    _sidebarTable.focusRingType = NSFocusRingTypeNone;
    NSTableColumn *column = [[NSTableColumn alloc] initWithIdentifier:@"pane"];
    column.width = QTSidebarWidth - 21;
    [_sidebarTable addTableColumn:column];
    _sidebar = [QTPreferencesSidebar new];
    __weak QTPreferencesWindow *weakSelf = self;
    _sidebar.selectionHandler = ^(NSString *identifier) { [weakSelf selectPaneWithIdentifier:identifier]; };
    _sidebarTable.dataSource = _sidebar;
    _sidebarTable.delegate = _sidebar;
    scroll.documentView = _sidebarTable;
    [background addSubview:scroll];
}

- (void)buildBottomBarInView:(NSView *)content rightWidth:(CGFloat)rightWidth {
    NSBox *line = [[NSBox alloc] initWithFrame:NSMakeRect(QTSidebarWidth, QTBottomBarHeight - 1, rightWidth, 1)];
    line.boxType = NSBoxSeparator;
    [content addSubview:line];
    _status = [NSTextField wrappingLabelWithString:@""];
    _status.frame = NSMakeRect(QTSidebarWidth + QTPageMargin, 6, rightWidth - 2 * QTPageMargin - 214, 42);
    _status.font = [NSFont systemFontOfSize:12];
    [content addSubview:_status];
    NSButton *close = [NSButton buttonWithTitle:@"关闭" target:self action:@selector(closeSettings:)];
    close.frame = NSMakeRect(QTSettingsWidth - QTPageMargin - 200, 13, 80, 30);
    [content addSubview:close];
    _saveButton = [NSButton buttonWithTitle:@"保存设置" target:self action:@selector(saveSettings:)];
    _saveButton.frame = NSMakeRect(QTSettingsWidth - QTPageMargin - 112, 13, 112, 30);
    _saveButton.keyEquivalent = @"s";
    _saveButton.keyEquivalentModifierMask = NSEventModifierFlagCommand;
    [content addSubview:_saveButton];
}

#pragma mark - Panes

- (void)declarePane:(NSString *)identifier title:(NSString *)title symbol:(NSString *)symbol
           features:(nullable NSArray<NSString *> *)features builder:(SEL)builder {
    // features 为 nil 的页总在；否则至少开了一项才进侧栏（这台机器上没有可显示项的页不出现）。
    if (features && ![_enabledFeatures intersectsSet:[NSSet setWithArray:features]]) return;
    [_paneItems addObject:@[identifier, title, symbol, NSStringFromSelector(builder)]];
}

// 第一次用到某一页时才搭控件，并按上次载入的值显示（不影响别的页上没保存的改动）。
- (QTPreferencesFlippedView *)ensurePane:(NSString *)identifier {
    if (_panes[identifier] || !_pageArea) return _panes[identifier];
    NSArray *item = nil;
    for (NSArray *candidate in _paneItems) if ([candidate[0] isEqualToString:identifier]) item = candidate;
    if (!item) return nil;
    _form = [[QTPreferencesFlippedView alloc] initWithFrame:_pageArea.bounds];
    _form.identifier = [@"pane." stringByAppendingString:identifier];
    _form.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    _form.hidden = YES;
    _formPane = identifier;
    _nextY = 4;
    ((void (*)(id, SEL))objc_msgSend)(self, NSSelectorFromString(item[3]));
    QTPreferencesFlippedView *pane = _form;
    [_pageArea addSubview:pane];
    _panes[identifier] = pane;
    _paneHeights[identifier] = @(_nextY);
    _form = nil; _formPane = nil;
    for (NSString *key in _paneForKey) if ([_paneForKey[key] isEqualToString:identifier]) [self loadKey:key];
    return pane;
}

- (void)buildAllPanes {
    for (NSString *identifier in self.paneIdentifiers) [self ensurePane:identifier];
}

- (NSArray<NSString *> *)paneIdentifiers {
    NSMutableArray *identifiers = [NSMutableArray array];
    for (NSArray *item in _paneItems) [identifiers addObject:item[0]];
    return identifiers;
}

- (NSString *)titleForPane:(NSString *)identifier {
    for (NSArray *item in _paneItems) if ([item[0] isEqualToString:identifier]) return item[1];
    return identifier;
}

- (NSView *)viewForPane:(NSString *)identifier { return [self ensurePane:identifier]; }
- (CGFloat)usedHeightForPane:(NSString *)identifier { [self ensurePane:identifier]; return [_paneHeights[identifier] doubleValue]; }
- (NSString *)paneIdentifierForPreferenceKey:(NSString *)key { [self buildAllPanes]; return _paneForKey[key]; }

- (void)selectPaneWithIdentifier:(NSString *)identifier { [self selectPaneWithIdentifier:identifier remember:YES]; }

- (void)selectPaneWithIdentifier:(NSString *)identifier remember:(BOOL)remember {
    NSUInteger row = [self.paneIdentifiers indexOfObject:identifier ?: @""];
    if (row == NSNotFound) return;
    if (![_selectedPaneIdentifier isEqualToString:identifier]) {
        NSView *pane = [self ensurePane:identifier];
        if (_selectedPaneIdentifier) _panes[_selectedPaneIdentifier].hidden = YES;
        pane.hidden = NO;
        _selectedPaneIdentifier = [identifier copy];
        _header.stringValue = [identifier isEqualToString:QTPreferencesPaneAbout] ? @"关于 Ztype" : [self titleForPane:identifier];
    }
    if (_sidebarTable.selectedRow != (NSInteger)row)
        [_sidebarTable selectRowIndexes:[NSIndexSet indexSetWithIndex:row] byExtendingSelection:NO];
    // 只记用户看得到的窗口里的切换（没显示过的窗口、测试里的离屏构建不写）。
    if (remember && self.window.isVisible) [_stateDefaults setObject:identifier forKey:QTPreferencesSelectedPaneDefaultsKey];
}

#pragma mark - Builders

- (CGFloat)rowX { return QTPageMargin + QTGroupPadding; }
- (CGFloat)rowWidth { return NSWidth(_pageArea.bounds) - 2 * (QTPageMargin + QTGroupPadding); }

// 分组：小标题 + 圆角卡片（浅色 / 深色各自的底色），卡片里放这一组的行。
- (void)beginGroup:(nullable NSString *)title {
    _groupStart = _nextY;
    _groupTitle = nil;
    if (title.length) {
        NSTextField *label = [NSTextField labelWithString:title];
        label.font = [NSFont systemFontOfSize:12 weight:NSFontWeightSemibold];
        label.textColor = NSColor.secondaryLabelColor;
        label.frame = NSMakeRect(QTPageMargin + 4, _nextY, [self rowWidth], 18);
        [_form addSubview:label];
        _groupTitle = label;
        _nextY += 22;
    }
    _group = [[NSBox alloc] initWithFrame:NSZeroRect];
    _group.boxType = NSBoxCustom;
    _group.titlePosition = NSNoTitle;
    _group.cornerRadius = 8;
    _group.borderWidth = 1;
    _group.borderColor = [NSColor colorWithName:nil dynamicProvider:^NSColor *(NSAppearance *appearance) {
        BOOL dark = [[appearance bestMatchFromAppearancesWithNames:@[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]] isEqualToString:NSAppearanceNameDarkAqua];
        return dark ? [NSColor colorWithWhite:1 alpha:0.08] : [NSColor colorWithWhite:0 alpha:0.08];
    }];
    _group.fillColor = [NSColor colorWithName:nil dynamicProvider:^NSColor *(NSAppearance *appearance) {
        BOOL dark = [[appearance bestMatchFromAppearancesWithNames:@[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]] isEqualToString:NSAppearanceNameDarkAqua];
        return dark ? [NSColor colorWithWhite:1 alpha:0.05] : [NSColor colorWithWhite:1 alpha:0.75];
    }];
    [_form addSubview:_group];
    _groupTop = _nextY;
    _nextY += 9;
}

- (void)endGroup {
    if (!_group) return;
    // 这一组在这台机器上一项都没有（功能没开）：连小标题一起去掉。
    if (_nextY - _groupTop <= 9) {
        [_group removeFromSuperview]; [_groupTitle removeFromSuperview];
        _nextY = _groupStart; _group = nil; _groupTitle = nil;
        return;
    }
    _nextY += 5;
    _group.frame = NSMakeRect(QTPageMargin, _groupTop, NSWidth(_pageArea.bounds) - 2 * QTPageMargin, _nextY - _groupTop);
    _group = nil; _groupTitle = nil;
    _nextY += 16;
}

- (void)registerControl:(NSControl *)control key:(NSString *)key {
    _controls[key] = control;
    _paneForKey[key] = _formPane;
    control.identifier = [@"pref." stringByAppendingString:key];
}

- (void)addChoice:(NSString *)key title:(NSString *)title options:(NSArray *)options {
    [self addLabel:title frame:NSMakeRect([self rowX], _nextY + 4, 200, 20)];
    CGFloat width = 220;
    NSPopUpButton *popup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect([self rowX] + [self rowWidth] - width, _nextY, width, 28) pullsDown:NO];
    for (NSArray *option in options) { [popup addItemWithTitle:option[0]]; popup.lastItem.representedObject = option[1]; }
    [_form addSubview:popup];
    [self registerControl:popup key:key];
    _nextY += 34;
}

- (void)addCheckbox:(NSString *)key title:(NSString *)title {
    if (![_enabledFeatures containsObject:key]) return;
    NSButton *checkbox = [NSButton checkboxWithTitle:title target:nil action:nil];
    checkbox.frame = NSMakeRect([self rowX], _nextY, [self rowWidth], 22);
    checkbox.lineBreakMode = NSLineBreakByTruncatingTail;
    [_form addSubview:checkbox];
    [self registerControl:checkbox key:key];
    _nextY += 28;
}

- (void)addLabel:(NSString *)text frame:(NSRect)frame {
    NSTextField *label = [NSTextField labelWithString:text];
    label.frame = frame;
    [_form addSubview:label];
}

- (void)addDescription:(NSString *)text {
    NSTextField *label = [NSTextField wrappingLabelWithString:text];
    label.font = [NSFont systemFontOfSize:12];
    label.textColor = NSColor.secondaryLabelColor;
    CGFloat height = ceil([label.cell cellSizeForBounds:NSMakeRect(0, 0, [self rowWidth], CGFLOAT_MAX)].height);
    label.frame = NSMakeRect([self rowX], _nextY, [self rowWidth], height);
    [_form addSubview:label];
    _nextY += height + 8;
}

- (void)addButtons:(NSArray<NSArray<NSString *> *> *)specs action:(SEL)action {
    CGFloat x = [self rowX] - 6;
    for (NSArray *spec in specs) {
        NSButton *button = [NSButton buttonWithTitle:spec[0] target:self action:action];
        button.identifier = spec[1];
        [button sizeToFit];
        button.frame = NSMakeRect(x, _nextY, MAX(NSWidth(button.frame) + 12, 96), 28);
        [_form addSubview:button];
        x = NSMaxX(button.frame) + 6;
    }
    _nextY += 34;
}

- (NSTextField *)addTextField:(NSString *)key title:(NSString *)title placeholder:(NSString *)placeholder {
    [self addLabel:title frame:NSMakeRect([self rowX], _nextY + 4, 90, 20)];
    NSTextField *field = [[NSTextField alloc] initWithFrame:NSMakeRect([self rowX] + 96, _nextY, [self rowWidth] - 96, 24)];
    field.placeholderString = placeholder;
    [_form addSubview:field];
    [self registerControl:field key:key];
    _nextY += 32;
    return field;
}

- (NSScrollView *)addTableWithHeight:(CGFloat)height columns:(NSArray *)columns editable:(BOOL)editable {
    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect([self rowX], _nextY, [self rowWidth], height)];
    scroll.borderType = NSBezelBorder;
    scroll.hasVerticalScroller = YES;
    scroll.autohidesScrollers = YES;
    NSTableView *table = [[NSTableView alloc] initWithFrame:scroll.contentView.bounds];
    table.delegate = self; table.dataSource = self;
    table.allowsMultipleSelection = YES;
    table.usesAlternatingRowBackgroundColors = YES;
    table.style = NSTableViewStyleFullWidth;
    CGFloat total = 0; for (NSArray *spec in columns) total += [spec[2] doubleValue];
    for (NSArray *spec in columns) {
        NSTableColumn *column = [[NSTableColumn alloc] initWithIdentifier:spec[0]];
        column.title = spec[1];
        column.width = floor([spec[2] doubleValue] / total * ([self rowWidth] - 24));
        column.editable = editable;
        [table addTableColumn:column];
    }
    scroll.documentView = table;
    [_form addSubview:scroll];
    _nextY += height + 8;
    return scroll;
}

- (void)addPhraseEditor {
    [self beginGroup:@"自定义短语"];
    [self addDescription:@"编码用小写字母或数字；同一编码下优先级大的排前面。双击单元格编辑。"];
    _phraseTable = [self addTableWithHeight:128 columns:@[@[@"code", @"编码", @145], @[@"text", @"内容", @365], @[@"priority", @"优先级", @90]] editable:YES].documentView;
    _phraseTable.rowHeight = 22;
    _paneForKey[QTPreferenceCustomPhrases] = _formPane;
    _phraseTable.identifier = [@"pref." stringByAppendingString:QTPreferenceCustomPhrases];
    [self addButtons:@[@[@"添加短语", @"add"], @[@"删除选中", @"remove"], @[@"导入…", @"import"], @[@"导出…", @"export"]] action:@selector(phraseAction:)];
    [self endGroup];
}
- (void)phraseAction:(NSButton *)sender {
    NSString *operation = sender.identifier;
    if ([operation isEqualToString:@"add"]) [self addPhrase:sender];
    else if ([operation isEqualToString:@"remove"]) [self removePhrases:sender];
    else if ([operation isEqualToString:@"import"]) [self importPhrases:sender];
    else [self exportPhrases:sender];
}

- (void)addRuleEditor {
    [self beginGroup:@"固定与隐藏的候选"];
    [self addDescription:@"在候选上点右键可固定首选或隐藏；删除规则后恢复普通排序。"];
    _ruleTable = [self addTableWithHeight:86 columns:@[@[@"input", @"输入", @140], @[@"text", @"候选", @260], @[@"action", @"规则", @170]] editable:NO].documentView;
    _paneForKey[QTPreferenceCandidateRules] = _formPane;
    _ruleTable.identifier = [@"pref." stringByAppendingString:QTPreferenceCandidateRules];
    [self addButtons:@[@[@"移除选中规则", @"remove"]] action:@selector(removeRules:)];
    [self endGroup];
}
- (void)removeRules:(id)sender {
    [_rules removeObjectsAtIndexes:_ruleTable.selectedRowIndexes]; [_ruleTable reloadData];
}

- (void)addApplicationsEditor {
    [self beginGroup:@"默认使用英文的应用"];
    [self addDescription:@"切到这些应用时自动用英文。每行填一个应用 Bundle ID，例如 com.apple.Terminal。"];
    NSScrollView *list = [[NSScrollView alloc] initWithFrame:NSMakeRect([self rowX], _nextY, [self rowWidth], 96)];
    list.borderType = NSBezelBorder;
    list.hasVerticalScroller = YES;
    list.autohidesScrollers = YES;
    _applications = [[NSTextView alloc] initWithFrame:list.contentView.bounds];
    _applications.font = [NSFont monospacedSystemFontOfSize:12 weight:NSFontWeightRegular];
    _applications.richText = NO;
    _applications.automaticQuoteSubstitutionEnabled = NO;
    _applications.automaticDashSubstitutionEnabled = NO;
    _applications.automaticSpellingCorrectionEnabled = NO;
    _applications.verticallyResizable = YES;
    _applications.horizontallyResizable = NO;
    _applications.autoresizingMask = NSViewWidthSizable;
    _applications.identifier = [@"pref." stringByAppendingString:QTPreferenceEnglishApplicationBundleIDs];
    list.documentView = _applications;
    [_form addSubview:list];
    _paneForKey[QTPreferenceEnglishApplicationBundleIDs] = _formPane;
    _nextY += 104;
    [self endGroup];
}

- (void)addAIEditor {
    [self beginGroup:@"可选 AI 服务"];
    [self addDescription:@"仅主动调用 AI 时才联网。地址和模型保存在本机，密钥单独保存到系统钥匙串。"];
    [self addTextField:QTPreferenceAIBaseURL title:@"服务地址" placeholder:@"https://example.com/v1"];
    [self addTextField:QTPreferenceAIModel title:@"模型" placeholder:@"服务商提供的模型名称"];
    [self addLabel:@"API 密钥" frame:NSMakeRect([self rowX], _nextY + 4, 90, 20)];
    _keyField = [[NSSecureTextField alloc] initWithFrame:NSMakeRect([self rowX] + 96, _nextY, [self rowWidth] - 96, 24)];
    _keyField.placeholderString = @"输入新密钥（不会显示已保存密钥）";
    [_form addSubview:_keyField];
    _nextY += 32;
    CGFloat x = [self rowX] + 90;
    NSButton *save = [NSButton buttonWithTitle:@"单独保存密钥" target:self action:@selector(saveAPIKey:)];
    save.frame = NSMakeRect(x, _nextY, 130, 28); [_form addSubview:save];
    NSButton *remove = [NSButton buttonWithTitle:@"删除密钥" target:self action:@selector(removeAPIKey:)];
    remove.frame = NSMakeRect(x + 136, _nextY, 100, 28); [_form addSubview:remove];
    _nextY += 34;
    [self endGroup];
}

// #70 准确度统计的位置：诊断代理的 QTAccuracyMetricsView 由宿主用 setAccuracyMetricsView: 挂进来。
- (void)addAccuracySlot {
    _accuracySlot = [[NSView alloc] initWithFrame:NSMakeRect(QTPageMargin, _nextY, NSWidth(_pageArea.bounds) - 2 * QTPageMargin, 260)];
    _accuracySlot.identifier = @"accuracyMetricsSlot";
    _accuracySlot.autoresizingMask = NSViewWidthSizable;
    [_form addSubview:_accuracySlot];
    _nextY += 260;
    if (_accuracyView) [self mountAccuracyView];
}

- (void)mountAccuracyView {
    for (NSView *old in [_accuracySlot.subviews copy]) [old removeFromSuperview];
    if (!_accuracyView || !_accuracySlot) return;
    _accuracyView.frame = _accuracySlot.bounds;
    _accuracyView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [_accuracySlot addSubview:_accuracyView];
}

- (void)setAccuracyMetricsView:(NSView *)view {
    // 「隐私与数据」页按需搭（#80），挂的时候页面多半还没搭：先存着，搭页时 addAccuracySlot 再放进去。
    _accuracyView = view;
    [self mountAccuracyView];
}

+ (NSArray<NSString *> *)versionLinesForBundle:(NSBundle *)bundle engineVersion:(NSString *)engineVersion {
    NSDictionary *manifest = QTVersionManifest(bundle);
    return @[QTVersionAppLine(bundle, manifest), QTVersionEngineLine(engineVersion, manifest), QTVersionLexiconLine(manifest),
        QTVersionDomainLexiconLine(manifest)];
}

// #31: read-only, selectable version rows（#80 起单独一页「关于」）。
- (void)addAboutSection {
    [self beginGroup:@"版本"];
    NSArray *values = [QTPreferencesWindow versionLinesForBundle:NSBundle.mainBundle engineVersion:QTVersionRuntimeEngine()];
    NSArray *titles = @[@"输入法版本", @"引擎版本", @"词库版本", @"专业词库"];
    CGFloat valueX = [self rowX] + 90, valueWidth = [self rowWidth] - 90;
    for (NSUInteger index = 0; index < titles.count; index++) {
        [self addLabel:titles[index] frame:NSMakeRect([self rowX], _nextY, 86, 20)];
        NSTextField *value = [NSTextField wrappingLabelWithString:values[index]];
        value.identifier = [@"version." stringByAppendingFormat:@"%lu", (unsigned long)index];
        value.selectable = YES;
        value.textColor = NSColor.secondaryLabelColor;
        // #40: the domain-dictionary row carries the CC BY-SA attribution; wrap it, never truncate.
        CGFloat height = ceil([value.cell cellSizeForBounds:NSMakeRect(0, 0, valueWidth, CGFLOAT_MAX)].height);
        value.frame = NSMakeRect(valueX, _nextY, valueWidth, MAX(20, height));
        [_form addSubview:value];
        _nextY += MAX(20, height) + 8;
    }
    NSButton *copy = [NSButton buttonWithTitle:@"拷贝版本信息" target:self action:@selector(copyVersionInfo:)];
    copy.frame = NSMakeRect(valueX - 6, _nextY, 130, 28);
    [_form addSubview:copy];
    _nextY += 34;
    [self endGroup];
    [self beginGroup:nil];
    [self addDescription:@"Ztype 只在本机运行：不接云、不联网（AI 服务除外，且只在你主动调用时）。"];
    [self endGroup];
}

- (void)copyVersionInfo:(id)sender {
    NSPasteboard *board = NSPasteboard.generalPasteboard;
    [board clearContents];
    [board setString:QTVersionReport(NSBundle.mainBundle, QTVersionManifest(NSBundle.mainBundle), QTVersionRuntimeEngine()) forType:NSPasteboardTypeString];
    [self setStatus:@"版本信息已拷贝。" error:NO];
}

#pragma mark - Actions

- (void)manageDictionary:(NSButton *)sender {
    if (!QTRimeEngine.sharedEngine.isReady) { [self setStatus:@"本地引擎尚未就绪。" error:YES]; return; }
    NSString *operation = sender.identifier;
    if ([operation isEqualToString:@"foreign"]) {
        [QTForeignImport runImportFlowWithBackupDirectory:[_preferences.directory stringByAppendingPathComponent:@"Dictionary Backups"] window:sender.window];
        return;
    }
    BOOL merge = [operation isEqualToString:@"merge"];
    NSURL *url, *backupURL;
    if (merge) {
        NSOpenPanel *panel = [NSOpenPanel openPanel]; panel.canChooseDirectories = NO; panel.allowsMultipleSelection = NO;
        panel.message = @"选择 Rime 导出的文本词库（词条、标准拼音、选词次数）。";
        if ([panel runModal] != NSModalResponseOK) return;
        url = panel.URL;
        NSAlert *alert = [NSAlert new]; alert.messageText = @"合并本地学习词库";
        alert.informativeText = [NSString stringWithFormat:@"将合并 %@，同词频取较大值。操作前会在本机保存完整原生备份。", url.lastPathComponent];
        [alert addButtonWithTitle:@"备份并合并"]; [alert addButtonWithTitle:@"取消"];
        if ([alert runModal] != NSAlertFirstButtonReturn) return;
        NSString *directory = [_preferences.directory stringByAppendingPathComponent:@"Dictionary Backups"];
        NSError *error;
        if (![NSFileManager.defaultManager createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:@{NSFilePosixPermissions:@0700} error:&error]) {
            [self setStatus:error.localizedDescription error:YES]; return;
        }
        backupURL = [NSURL fileURLWithPath:[directory stringByAppendingPathComponent:[NSString stringWithFormat:@"quiet_pinyin-%@.userdb.txt", NSUUID.UUID.UUIDString]]];
    } else {
        NSSavePanel *panel = [NSSavePanel savePanel];
        panel.nameFieldStringValue = [operation isEqualToString:@"backup"] ? @"Ztype-备份.userdb.txt" : @"Ztype-学习词库.txt";
        if ([panel runModal] != NSModalResponseOK) return;
        url = panel.URL;
    }
    NSError *error;
    NSInteger result = [QTRimeEngine.sharedEngine performDictionaryOperation:operation URL:url backupURL:backupURL error:&error];
    if (result < 0) [self setStatus:error.localizedDescription ?: @"操作未完成；已有词库保留。" error:YES];
    else [self setStatus:merge ? [NSString stringWithFormat:@"已处理 %ld 条词库记录，合并前备份已保存到本机。", (long)result] : @"词库文件已保存。" error:NO];
}

- (void)importPhrases:(id)sender {
    [self.window makeFirstResponder:_saveButton];
    NSOpenPanel *panel = [NSOpenPanel openPanel]; panel.canChooseDirectories = NO; panel.allowsMultipleSelection = NO;
    panel.message = @"选择系统文本替换导出的 plist，或 Ztype 短语 JSON。";
    if ([panel runModal] != NSModalResponseOK) return;
    NSNumber *size; [panel.URL getResourceValue:&size forKey:NSURLFileSizeKey error:NULL];
    if (size.unsignedLongLongValue > 5 * 1024 * 1024) { [self setStatus:@"文件超过 5 MB。" error:YES]; return; }
    NSError *error;
    NSData *data = [NSData dataWithContentsOfURL:panel.URL options:0 error:&error];
    QTTextImportResult *result = data ? [QTTextImport previewData:data existingPhrases:_phrases error:&error] : nil;
    if (!result) { [self setStatus:error.localizedDescription ?: @"无法读取文件。" error:YES]; return; }
    NSAlert *preview = [NSAlert new]; preview.messageText = @"导入短语预览";
    preview.informativeText = [NSString stringWithFormat:@"新增 %lu 条，更新 %lu 条，重复 %lu 条，忽略无效 %lu 条。导入后可继续编辑，点击保存设置才写入。",
        result.addedCount, result.updatedCount, result.duplicateCount, result.invalidCount];
    [preview addButtonWithTitle:@"放入编辑列表"]; [preview addButtonWithTitle:@"取消"];
    if ([preview runModal] != NSAlertFirstButtonReturn) return;
    [_phrases removeAllObjects]; for (NSDictionary *entry in result.phrases) [_phrases addObject:[entry mutableCopy]];
    [_phraseTable reloadData]; [self setStatus:@"短语已导入编辑列表，点击保存设置后生效；关闭窗口可放弃。" error:NO];
}
- (void)exportPhrases:(id)sender {
    [self.window makeFirstResponder:_saveButton]; NSError *error;
    NSData *data = [QTTextImport JSONDataForPhrases:_phrases error:&error];
    if (!data) { [self setStatus:error.localizedDescription error:YES]; return; }
    NSSavePanel *panel = [NSSavePanel savePanel]; panel.nameFieldStringValue = @"Ztype-短语.json";
    if ([panel runModal] != NSModalResponseOK) return;
    if (![data writeToURL:panel.URL options:NSDataWritingAtomic error:&error]) [self setStatus:error.localizedDescription error:YES];
    else { [NSFileManager.defaultManager setAttributes:@{NSFilePosixPermissions: @0600} ofItemAtPath:panel.URL.path error:NULL]; [self setStatus:@"短语已导出。" error:NO]; }
}

- (void)loadKey:(NSString *)key {
    NSDictionary *values = _loadedValues;
    NSControl *control = _controls[key];
    if ([control isKindOfClass:NSPopUpButton.class]) {
        NSPopUpButton *popup = (id)control;
        if ([key isEqualToString:QTPreferenceCandidateFontSize]) [popup selectItemWithTitle:[values[key] description]];
        else for (NSMenuItem *item in popup.itemArray) if ([item.representedObject isEqual:values[key]]) [popup selectItem:item];
    }
    else if ([control isKindOfClass:NSButton.class]) [(NSButton *)control setState:[values[key] boolValue] ? NSControlStateValueOn : NSControlStateValueOff];
    else if (control) control.stringValue = values[key] ?: @"";
    else if ([key isEqualToString:QTPreferenceEnglishApplicationBundleIDs] && [values[key] isKindOfClass:NSArray.class])
        _applications.string = [values[key] componentsJoinedByString:@"\n"];
    else if ([key isEqualToString:QTPreferenceCustomPhrases]) [_phraseTable reloadData];
    else if ([key isEqualToString:QTPreferenceCandidateRules]) [_ruleTable reloadData];
}

- (void)reloadFromPreferences {
    _loadedValues = _preferences.snapshot;
    [_phrases removeAllObjects];
    for (NSDictionary *phrase in _preferences.customPhrases) [_phrases addObject:[phrase mutableCopy]];
    _rules = [_preferences.candidateRules mutableCopy];
    for (NSString *key in _controls) [self loadKey:key];
    for (NSString *key in @[QTPreferenceEnglishApplicationBundleIDs, QTPreferenceCustomPhrases, QTPreferenceCandidateRules]) [self loadKey:key];
    _keyField.stringValue = @"";
    _status.textColor = NSColor.secondaryLabelColor;
    _status.stringValue = _preferences.loadError ? _preferences.loadError.localizedDescription : @"设置保存在这台 Mac 上。";
}

- (void)showPreferences {
    [self reloadFromPreferences];
    // 回到上次打开的分类；没有记录或那一页这台机器上没有，就停在第一页。
    NSString *remembered = [_stateDefaults stringForKey:QTPreferencesSelectedPaneDefaultsKey];
    if ([self.paneIdentifiers containsObject:remembered ?: @""]) [self selectPaneWithIdentifier:remembered remember:NO];
    // 回到上次的位置（尺寸固定）；放在 stateDefaults 里而不是 setFrameAutosaveName，测试能换成内存里的。
    NSString *frame = self.window.isVisible ? nil : [_stateDefaults stringForKey:QTPreferencesWindowFrameDefaultsKey];
    if (frame.length) [self.window setFrameFromString:frame];
    [self showWindow:nil];
    [self.window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
}

- (NSInteger)numberOfRowsInTableView:(NSTableView *)tableView { return tableView == _ruleTable ? _rules.count : _phrases.count; }
- (id)tableView:(NSTableView *)tableView objectValueForTableColumn:(NSTableColumn *)column row:(NSInteger)row {
    if (tableView == _ruleTable) return row >= 0 && (NSUInteger)row < _rules.count ? ([column.identifier isEqualToString:@"action"] ? ([_rules[row][@"action"] isEqualToString:@"pin"] ? @"固定首选" : @"隐藏") : _rules[row][column.identifier]) : @"";
    return row >= 0 && (NSUInteger)row < _phrases.count ? _phrases[row][column.identifier] : @"";
}
- (void)tableView:(NSTableView *)tableView setObjectValue:(id)value forTableColumn:(NSTableColumn *)column row:(NSInteger)row {
    if (tableView == _ruleTable) return;
    if (row < 0 || (NSUInteger)row >= _phrases.count) return;
    NSString *text = [value isKindOfClass:NSString.class] ? value : [value description];
    // Keep invalid numeric input as text so Save reports it instead of silently
    // turning a typo into priority zero.
    if ([column.identifier isEqualToString:@"priority"]) {
        NSScanner *scanner = [NSScanner scannerWithString:text ?: @""];
        long long number;
        if ([scanner scanLongLong:&number] && scanner.isAtEnd) _phrases[row][column.identifier] = @(number);
        else _phrases[row][column.identifier] = text ?: @"";
    } else _phrases[row][column.identifier] = text ?: @"";
}

- (void)addPhrase:(id)sender {
    [self.window makeFirstResponder:_saveButton];
    [_phrases addObject:[@{@"code": @"", @"text": @"", @"priority": @100} mutableCopy]];
    [_phraseTable reloadData];
    NSInteger row = (NSInteger)_phrases.count - 1;
    [_phraseTable selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)row] byExtendingSelection:NO];
    [_phraseTable scrollRowToVisible:row];
    [_phraseTable editColumn:0 row:row withEvent:nil select:YES];
}

- (void)removePhrases:(id)sender {
    [self.window makeFirstResponder:_saveButton];
    [_phrases removeObjectsAtIndexes:_phraseTable.selectedRowIndexes];
    [_phraseTable reloadData];
}

- (void)setStatus:(NSString *)status error:(BOOL)isError {
    _status.stringValue = status;
    _status.textColor = isError ? NSColor.systemRedColor : NSColor.secondaryLabelColor;
}

- (void)saveSettings:(id)sender {
    if (![self.window makeFirstResponder:_saveButton]) return;
    NSMutableDictionary *values = [NSMutableDictionary dictionary];
    for (NSString *key in _controls) {
        NSControl *control = _controls[key];
        if ([control isKindOfClass:NSPopUpButton.class]) values[key] = [key isEqualToString:QTPreferenceCandidateFontSize] ?
            @([(NSPopUpButton *)control titleOfSelectedItem].integerValue) : [(NSPopUpButton *)control selectedItem].representedObject;
        else if ([control isKindOfClass:NSButton.class]) values[key] = [(NSButton *)control state] == NSControlStateValueOn ? @YES : @NO;
        else values[key] = control.stringValue;
    }
    if (_applications) {
        NSMutableArray *applications = [NSMutableArray array];
        for (NSString *line in [_applications.string componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
            NSString *entry = [line stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if (entry.length) [applications addObject:entry];
        }
        values[QTPreferenceEnglishApplicationBundleIDs] = applications;
    }
    if (_phraseTable) values[QTPreferenceCustomPhrases] = _phrases;
    if (_ruleTable) values[QTPreferenceCandidateRules] = _rules;
    NSMutableDictionary *changed = [NSMutableDictionary dictionary];
    for (NSString *key in values)
        if (![values[key] isEqual:_loadedValues[key]]) changed[key] = values[key];
    NSError *error;
    if (![_preferences applyValues:changed error:&error]) [self setStatus:error.localizedDescription error:YES];
    else { [self reloadFromPreferences]; [self setStatus:@"设置已保存。" error:NO]; }
}

- (void)saveAPIKey:(id)sender {
    if (!_keyField.stringValue.length) { [self setStatus:@"先输入要保存的新密钥。" error:YES]; return; }
    NSError *error;
    if (![_preferences setAPIKey:_keyField.stringValue error:&error]) [self setStatus:error.localizedDescription error:YES];
    else { _keyField.stringValue = @""; [self setStatus:@"密钥已保存到系统钥匙串；地址和模型需点击“保存设置”。" error:NO]; }
}

- (void)removeAPIKey:(id)sender {
    NSError *error;
    if (![_preferences setAPIKey:nil error:&error]) [self setStatus:error.localizedDescription error:YES];
    else { _keyField.stringValue = @""; [self setStatus:@"系统钥匙串中的密钥已删除。" error:NO]; }
}

- (void)closeSettings:(id)sender { _keyField.stringValue = @""; [self close]; }
- (void)windowWillClose:(NSNotification *)notification {
    _keyField.stringValue = @"";
    if (self.window.isVisible) [_stateDefaults setObject:self.window.stringWithSavedFrame forKey:QTPreferencesWindowFrameDefaultsKey];
}
@end
