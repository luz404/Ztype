#define main QTUnusedControllerMain
#import "controller_test.m"
#undef main

// #42：带 bundle id 的客户端（模拟微信、备忘录等）。
@interface QTBundleClient : QTClient
@property(nonatomic, copy) NSString *bundleIdentifier;
@end
@implementation QTBundleClient
@end

int main(int argc, const char **argv) { @autoreleasepool {
    NSCAssert(argc == 3, @"shared-dir isolated-profile"); NSError *error;
    QTRimeEngine *engine = QTRimeEngine.sharedEngine;
    NSCAssert([engine startWithSharedDirectory:@(argv[1]) userDirectory:@(argv[2]) error:&error], @"%@", error);
    [QTGlossary setSharedGlossary:[[QTGlossary alloc] initWithEntries:@{}]];
    QTClient *client = [QTClient new];
    QTInputController *controller = [[QTInputController alloc] initWithServer:nil delegate:nil client:client];
    [controller activateServer:client]; QTPreferences *preferences = QTPreferences.sharedPreferences;
    NSCAssert(([preferences applyValues:@{QTPreferenceFullWidth:@YES, QTPreferenceSpaceChineseNumber:@YES} error:&error]), @"%@", error);
    client.committed = [@"中文" mutableCopy]; NSUInteger before = client.inserts;
    NSCAssert(sendKey(controller, client, @"3", kVK_ANSI_3, 0), @"Mode-aware number edit handled");
    NSCAssert([client.committed isEqualToString:@"中文 ３"] && client.inserts == before + 1, @"Full-width number and spacing commit once");
    NSCAssert(([preferences applyValues:@{QTPreferenceFullWidth:@NO, QTPreferenceSpaceChineseNumber:@NO,
        QTPreferencePairSymbols:@YES, QTPreferenceASCIIPunctuation:@NO} error:&error]), @"%@", error);
    client.committed = [@"" mutableCopy];
    NSCAssert(sendKey(controller, client, @"\"", kVK_ANSI_Quote, NSEventModifierFlagShift) && [client.committed isEqualToString:@"“”"], @"Raw double quote follows Chinese punctuation mode");
    client.committed = [@"" mutableCopy];
    NSCAssert(sendKey(controller, client, @"'", kVK_ANSI_Quote, 0) && [client.committed isEqualToString:@"‘’"], @"Raw single quote follows Chinese punctuation mode");
    NSCAssert(([preferences applyValues:@{QTPreferenceASCIIPunctuation:@YES} error:&error]), @"%@", error);
    client.committed = [@"" mutableCopy];
    NSCAssert(sendKey(controller, client, @"\"", kVK_ANSI_Quote, NSEventModifierFlagShift) && [client.committed isEqualToString:@"\"\""], @"ASCII punctuation option keeps ASCII pair");
    // #40: 设置「收录生物分类名」传成 Rime 选项 quiet_taxonomy；默认关。
    BOOL (^offers)(NSString *, NSString *) = ^BOOL(NSString *input, NSString *word) {
        QTTestTypeText(controller, client, input);
        BOOL found = NO;
        for (NSAttributedString *candidate in [controller candidates:client])
            if ([QTOriginalCandidate(candidate) isEqualToString:word]) found = YES;
        QTTestCancel(controller, client);
        return found;
    };
    NSCAssert(![preferences.snapshot[QTPreferenceTaxonomyTerms] boolValue], @"生物分类名默认关");
    NSCAssert(!offers(@"youke", @"鼬科"), @"默认不出「鼬科」");
    NSCAssert(([preferences applyValues:@{QTPreferenceTaxonomyTerms:@YES} error:&error]), @"%@", error);
    NSCAssert(offers(@"youke", @"鼬科"), @"勾选后 youke 第一页有「鼬科」");
    NSCAssert(([preferences applyValues:@{QTPreferenceTaxonomyTerms:@NO} error:&error]), @"%@", error);
    NSCAssert(!offers(@"youke", @"鼬科"), @"取消勾选后又不出");
    // #42: Emoji 候选按当前应用切换：微信给 [微笑]，别的应用给系统 Emoji；关掉不出；不学习、不转繁体。
    NSCAssert([preferences.snapshot[QTPreferenceEmojiCandidates] boolValue], @"Emoji 候选默认开");
    NSCAssert([QTEmojiModeForApplication(@"com.tencent.xinWeChat", YES) isEqualToString:@"wechat"] &&
        [QTEmojiModeForApplication(@"com.tencent.xWeChat", YES) isEqualToString:@"wechat"] &&
        [QTEmojiModeForApplication(@"com.tencent.WeWorkMac", YES) isEqualToString:@"system"] &&
        [QTEmojiModeForApplication(nil, YES) isEqualToString:@"system"] &&
        [QTEmojiModeForApplication(@"com.tencent.xinWeChat", NO) isEqualToString:@"off"], @"Emoji mode by bundle id");
    NSCAssert([QTEmojiMaxVersion((NSOperatingSystemVersion){13, 2, 1}) isEqualToString:@"14.0"] &&
        [QTEmojiMaxVersion((NSOperatingSystemVersion){13, 3, 0}) isEqualToString:@"15.0"] &&
        [QTEmojiMaxVersion((NSOperatingSystemVersion){14, 3, 0}) isEqualToString:@"15.0"] &&
        [QTEmojiMaxVersion((NSOperatingSystemVersion){14, 4, 0}) isEqualToString:@"15.1"] &&
        [QTEmojiMaxVersion((NSOperatingSystemVersion){15, 4, 0}) isEqualToString:@"16.0"] &&
        [QTEmojiMaxVersion((NSOperatingSystemVersion){26, 3, 0}) isEqualToString:@"16.0"] &&
        [QTEmojiMaxVersion((NSOperatingSystemVersion){26, 4, 0}) isEqualToString:@"17.0"], @"Emoji version by macOS version");
    NSArray<NSString *> *(^shown)(QTClient *, NSString *) = ^NSArray<NSString *> *(QTClient *target, NSString *input) {
        QTTestTypeText(controller, target, input);
        NSMutableArray *texts = [NSMutableArray array];
        for (NSAttributedString *candidate in [controller candidates:target]) [texts addObject:QTOriginalCandidate(candidate)];
        return texts;
    };
    QTBundleClient *notes = [QTBundleClient new]; notes.bundleIdentifier = @"com.apple.Notes";
    QTBundleClient *wechat = [QTBundleClient new]; wechat.bundleIdentifier = @"com.tencent.xinWeChat";
    QTBundleClient *xwechat = [QTBundleClient new]; xwechat.bundleIdentifier = @"com.tencent.xWeChat";
    QTBundleClient *wework = [QTBundleClient new]; wework.bundleIdentifier = @"com.tencent.WeWorkMac";
    __block QTClient *current = client;
    void (^use)(QTClient *) = ^(QTClient *next) { [controller deactivateServer:current]; controller.client = next; [controller activateServer:next]; current = next; };
    use(notes);
    // 切走 Ztype 再切回：一律中文；只在 Ztype 里换 App 时沿用各 App 记住的中英文。
    [controller performSelector:@selector(toggleEnglish:) withObject:notes];
    use(wechat); use(notes);
    NSCAssert([[controller valueForKey:@"english"] boolValue], @"same input method keeps per-app English");
    [controller deactivateServer:notes];
    QTInputSourceDidChange(@"com.apple.keylayout.ABC");
    QTInputSourceDidChange(@"org.quiettype.inputmethod.QuietType.pinyin");
    [controller activateServer:notes];
    NSCAssert(![[controller valueForKey:@"english"] boolValue], @"switching back to Ztype starts in Chinese");
    NSArray *texts = shown(notes, @"weixiao");
    NSCAssert(texts.count > 2 && [texts[0] isEqualToString:@"微笑"] && [texts[1] isEqualToString:@"😊"], @"Notes weixiao: %@", texts);
    QTTestCancel(controller, notes);
    texts = shown(notes, @"shi");
    for (NSString *text in texts) NSCAssert(![text isEqualToString:@"😊"] && text.length <= 2, @"shi has no emoji: %@", texts);
    QTTestCancel(controller, notes);
    use(wechat);
    texts = shown(wechat, @"weixiao");
    NSCAssert([texts[0] isEqualToString:@"微笑"] && [texts[1] isEqualToString:@"[微笑]"], @"WeChat weixiao: %@", texts);
    // 11-05：候选框里画预览 😊 + 小号「微信」标记，旁白读「微笑，微信表情」；上屏仍是 [微笑]。
    NSArray<NSAttributedString *> *wechatShown = [controller candidates:wechat];
    NSCAssert([wechatShown[1].string isEqualToString:@"😊  微信"], @"WeChat preview display: %@", wechatShown[1].string);
    NSCAssert([[wechatShown[1] attribute:QTCandidateAnnotationAttribute atIndex:wechatShown[1].length - 1 effectiveRange:NULL] isEqual:@"wechat"] &&
        ![wechatShown[1] attribute:QTCandidateAnnotationAttribute atIndex:0 effectiveRange:NULL], @"「微信」是注释段，😊 是候选正文");
    NSCAssert([[wechatShown[1] attribute:QTCandidateSpokenAttribute atIndex:0 effectiveRange:NULL] isEqualToString:@"微笑，微信表情"], @"WeChat preview spoken label");
    NSCAssert([wechatShown[0].string isEqualToString:@"微笑"] || [wechatShown[0].string hasPrefix:@"微笑  "], @"first candidate unchanged: %@", wechatShown[0].string);
    wechat.committed = [@"" mutableCopy];
    NSCAssert(sendKey(controller, wechat, @"2", kVK_ANSI_2, 0) && [wechat.committed isEqualToString:@"[微笑]"], @"WeChat preview commits [微笑]: %@", wechat.committed);
    texts = shown(wechat, @"weixiao");
    NSCAssert([texts[0] isEqualToString:@"微笑"] && [texts[1] isEqualToString:@"[微笑]"], @"WeChat emoji is not learned: %@", texts);
    QTTestCancel(controller, wechat);
    // 没有合适系统 Emoji 的代码（[裂开]）照旧显示文字，没有「微信」标记。
    texts = shown(wechat, @"liekai");
    wechatShown = [controller candidates:wechat];
    NSCAssert([texts[1] isEqualToString:@"[裂开]"] && [wechatShown[1].string isEqualToString:@"[裂开]"] &&
        ![wechatShown[1] attribute:QTCandidateSpokenAttribute atIndex:0 effectiveRange:NULL], @"No preview shows text: %@", wechatShown[1].string);
    QTTestCancel(controller, wechat);
    // 网格（#36）里也是预览 + 标记，上屏照旧。
    QTTestTypeText(controller, wechat, @"weixiao");
    NSCAssert(sendKey(controller, wechat, @"", kVK_DownArrow, 0), @"Down opens the grid");
    wechatShown = [controller candidates:wechat];
    NSCAssert([wechatShown[1].string isEqualToString:@"😊  微信"], @"Grid preview display: %@", wechatShown[1].string);
    QTTestCancel(controller, wechat);
    texts = shown(wechat, @"pingguo");
    NSCAssert([texts[0] isEqualToString:@"苹果"] && [texts[1] isEqualToString:@"🍎"], @"WeChat pingguo falls back: %@", texts);
    QTTestCancel(controller, wechat);
    use(xwechat);
    texts = shown(xwechat, @"weixiao");
    NSCAssert([texts[1] isEqualToString:@"[微笑]"], @"Weixin beta bundle id: %@", texts);
    QTTestCancel(controller, xwechat);
    use(wework);
    texts = shown(wework, @"weixiao");
    NSCAssert([texts[1] isEqualToString:@"😊"], @"WeCom counts as an ordinary app: %@", texts);
    QTTestCancel(controller, wework);
    // 繁体输出：[发呆] 候选和上屏都不变；普通字照常转繁体。
    use(wechat);
    NSCAssert(([preferences applyValues:@{QTPreferenceTraditionalChinese:@YES} error:&error]), @"%@", error);
    QTTestTypeText(controller, wechat, @"fadai");
    NSArray<NSAttributedString *> *display = [controller candidates:wechat];
    NSCAssert([display[0].string isEqualToString:@"發呆"] && [display[1].string isEqualToString:@"😐  微信"] &&
        [QTOriginalCandidate(display[1]) isEqualToString:@"[发呆]"], @"Traditional display: %@ %@", display[0].string, display[1].string);
    wechat.committed = [@"" mutableCopy];
    NSCAssert(sendKey(controller, wechat, @"2", kVK_ANSI_2, 0) && [wechat.committed isEqualToString:@"[发呆]"], @"Traditional keeps [发呆]: %@", wechat.committed);
    NSCAssert(([preferences applyValues:@{QTPreferenceTraditionalChinese:@NO} error:&error]), @"%@", error);
    // 选表情不学习：选 3 次 😊 后 weixiao 第 1 位仍是「微笑」，最近选择里没有表情。
    use(notes);
    for (int i = 0; i < 3; ++i) {
        QTTestTypeText(controller, notes, @"weixiao");
        notes.committed = [@"" mutableCopy];
        NSCAssert(sendKey(controller, notes, @"2", kVK_ANSI_2, 0) && [notes.committed isEqualToString:@"😊"], @"Emoji committed: %@", notes.committed);
    }
    texts = shown(notes, @"weixiao");
    NSCAssert([texts[0] isEqualToString:@"微笑"] && [texts[1] isEqualToString:@"😊"], @"Emoji is not learned: %@", texts);
    QTTestCancel(controller, notes);
    // 关掉开关：两边都没有表情。
    NSCAssert(([preferences applyValues:@{QTPreferenceEmojiCandidates:@NO} error:&error]), @"%@", error);
    texts = shown(notes, @"weixiao");
    NSCAssert(![texts containsObject:@"😊"], @"Off in Notes: %@", texts);
    QTTestCancel(controller, notes);
    use(wechat);
    texts = shown(wechat, @"weixiao");
    NSCAssert(![texts containsObject:@"[微笑]"] && ![texts containsObject:@"😊"], @"Off in WeChat: %@", texts);
    QTTestCancel(controller, wechat);
    NSCAssert(([preferences applyValues:@{QTPreferenceEmojiCandidates:@YES} error:&error]), @"%@", error);
    use(client);
    // #31: first input-menu row is the read-only version name, then the mode.
    NSMenuItem *about = [controller menu].itemArray.firstObject;
    NSString *menuName = QTVersionMenuName(NSBundle.mainBundle, QTVersionManifest(NSBundle.mainBundle));
    NSCAssert([about.title hasPrefix:[menuName stringByAppendingString:@" · "]] && !about.enabled, @"Menu version row: %@", about.title);
    [controller deactivateServer:client]; [engine stop];
    puts("PASS: real controller mode flags reach editing bridge; full-width number spacing, Chinese single/double quotes, ASCII quotes, taxon-name switch, #42 emoji by bundle id (WeChat [微笑] shown as 😊 微信 preview / no-preview text / grid / others 😊 / off / traditional / no learning) (mock IMK only)");
    return 0;
} }
