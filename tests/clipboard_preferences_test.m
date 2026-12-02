// Real application coordinator and settings save methods; fake controls/window,
// injected pasteboard and isolated preferences. Never opens a window or Rime.
#define main QTUnusedClipboardHistoryTestMain
#import "clipboard_history_test.m"
#undef main
#define main QTUnusedApplicationMain
#import "../src/main.m"
#undef main

@interface QTClipboardHistoryWindow (TestActions)
- (void)toggleEnabled:(id)sender;
@end
@interface QTPreferencesWindow (TestActions)
- (void)reloadFromPreferences;
- (void)saveSettings:(id)sender;
@end
@interface QTFakeToggle : NSObject
@property NSControlStateValue state;
@end
@implementation QTFakeToggle
- (BOOL)isKindOfClass:(Class)aClass { return aClass == NSButton.class || [super isKindOfClass:aClass]; }
@end
@interface QTFakePopup : NSObject
@property(copy) NSString *titleOfSelectedItem;
- (void)selectItemWithTitle:(NSString *)title;
@end
@implementation QTFakePopup
- (BOOL)isKindOfClass:(Class)aClass { return aClass == NSPopUpButton.class || [super isKindOfClass:aClass]; }
- (void)selectItemWithTitle:(NSString *)title { _titleOfSelectedItem = [title copy]; }
@end
@interface QTFakeSettingsHost : NSObject
- (BOOL)makeFirstResponder:(id)responder;
@end
@implementation QTFakeSettingsHost
- (BOOL)makeFirstResponder:(id)responder { return YES; }
@end
@interface QTHeadlessPreferencesWindow : QTPreferencesWindow
@property(strong) QTFakeSettingsHost *fakeHost;
@end
@implementation QTHeadlessPreferencesWindow
- (NSWindow *)window { return (NSWindow *)(id)_fakeHost; }
@end

int main(int argc, const char **argv) { @autoreleasepool {
    Check(argc == 2, @"isolated root required"); NSString *root = @(argv[1]);
    NSError *error = nil;
    QTPreferences *preferences = [[QTPreferences alloc] initWithDirectory:[root stringByAppendingPathComponent:@"preferences"] error:&error];
    Check(preferences && !error, @"isolated preferences created"); [QTPreferences setSharedPreferences:preferences];
    QTFakePasteboard *board = [QTFakePasteboard new];
    QTClipboardHistory *history = Create([root stringByAppendingPathComponent:@"history"], board, ^{ return NSDate.date; });
    QTAppDelegate *delegate = [QTAppDelegate new]; delegate.clipboardHistory = history;
    [delegate applicationDidFinishLaunching:[NSNotification notificationWithName:NSApplicationDidFinishLaunchingNotification object:nil]];
    QTClipboardHistoryWindow *manager = [[QTClipboardHistoryWindow alloc] initWithHistory:history];
    [delegate configureClipboardHistoryWindow:manager];
    QTFakeToggle *managerToggle = [QTFakeToggle new]; [manager setValue:managerToggle forKey:@"enabled"];
    Check(!manager.isWindowLoaded && !history.enabled && board.countReads == 0, @"binding/window construction is inert");

    QTHeadlessPreferencesWindow *settings = [[QTHeadlessPreferencesWindow alloc] initWithWindowNibName:@"HeadlessTest"];
    settings.fakeHost = [QTFakeSettingsHost new];
    [settings setValue:preferences forKey:@"preferences"];
    QTFakeToggle *settingToggle = [QTFakeToggle new], *pairToggle = [QTFakeToggle new];
    QTFakePopup *font = [QTFakePopup new];
    [settings setValue:[@{QTPreferenceClipboardHistoryEnabled:settingToggle, QTPreferencePairSymbols:pairToggle,
        QTPreferenceCandidateFontSize:font} mutableCopy] forKey:@"controls"];
    [settings reloadFromPreferences];
    settingToggle.state = NSControlStateValueOn; pairToggle.state = NSControlStateValueOn; font.titleOfSelectedItem = @"18";
    [settings saveSettings:nil];
    Check(history.enabled && [preferences.snapshot[QTPreferenceClipboardHistoryEnabled] boolValue], @"settings save enables through persistent state");
    Check([preferences.snapshot[QTPreferencePairSymbols] boolValue] && [preferences.snapshot[QTPreferenceCandidateFontSize] integerValue] == 18, @"checkbox and font save through real method");
    Check(CFGetTypeID((__bridge CFTypeRef)preferences.snapshot[QTPreferencePairSymbols]) == CFBooleanGetTypeID() &&
        CFGetTypeID((__bridge CFTypeRef)preferences.snapshot[QTPreferenceClipboardHistoryEnabled]) == CFBooleanGetTypeID(), @"saved toggles are actual CFBoolean");
    Check(board.countReads == 0 && board.typeReads == 0 && board.textReads == 0, @"enabling does not read clipboard");

    managerToggle.state = NSControlStateValueOff; [manager toggleEnabled:nil];
    Check(!history.enabled && ![preferences.snapshot[QTPreferenceClipboardHistoryEnabled] boolValue], @"manager disable persists through app delegate");
    Check(settingToggle.state == NSControlStateValueOn, @"fixture has old settings checkbox still on");
    font.titleOfSelectedItem = @"19"; [settings saveSettings:nil];
    Check(!history.enabled && ![preferences.snapshot[QTPreferenceClipboardHistoryEnabled] boolValue] && settingToggle.state == NSControlStateValueOff,
        @"unrelated save does not restore stale enabled value and refreshes checkbox");
    Check([preferences.snapshot[QTPreferenceCandidateFontSize] integerValue] == 19, @"unrelated font save still works");
    [history pollPasteboard]; Check(board.countReads == 0, @"disabled timer path still performs no read");

    managerToggle.state = NSControlStateValueOn; [manager toggleEnabled:nil];
    Check(history.enabled && [preferences.snapshot[QTPreferenceClipboardHistoryEnabled] boolValue], @"manager enable persists");
    pairToggle.state = NSControlStateValueOff; [settings saveSettings:nil];
    Check(history.enabled && settingToggle.state == NSControlStateValueOn, @"old settings false does not undo manager explicit enable");
    Check(![preferences.snapshot[QTPreferencePairSymbols] boolValue] &&
        CFGetTypeID((__bridge CFTypeRef)preferences.snapshot[QTPreferencePairSymbols]) == CFBooleanGetTypeID(), @"false checkbox remains CFBoolean");
    settingToggle.state = NSControlStateValueOff; [settings saveSettings:nil];
    Check(!history.enabled && ![preferences.snapshot[QTPreferenceClipboardHistoryEnabled] boolValue], @"intentional settings disable still applies");

    NSString *moved = [root stringByAppendingPathComponent:@"preferences-moved"];
    Check([NSFileManager.defaultManager moveItemAtPath:preferences.directory toPath:moved error:NULL], @"prepare failure fixture");
    [@"blocked" writeToFile:preferences.directory atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    managerToggle.state = NSControlStateValueOn; [manager toggleEnabled:nil];
    Check(!history.enabled && ![preferences.snapshot[QTPreferenceClipboardHistoryEnabled] boolValue] && managerToggle.state == NSControlStateValueOff,
        @"failed save does not enable and checkbox rolls back");
    Check(!manager.isWindowLoaded && board.countReads == 0 && board.typeReads == 0 && board.textReads == 0 && board.writes == 0,
        @"entire regression has no GUI, clipboard read or write");
    [NSNotificationCenter.defaultCenter removeObserver:delegate]; [history stopMonitoring];
    printf("clipboard preferences: %lu checks passed; real save/coordinator methods, fake controls and pasteboard only\n", (unsigned long)checks);
    return 0;
} }
