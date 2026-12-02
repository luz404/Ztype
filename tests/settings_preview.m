// Disposable UI preview. No IMK server, installed profile, microphone or AI call.
#import <Cocoa/Cocoa.h>
#import "../src/QTPreferencesWindow.h"
#import "../src/QTOptionalServices.h"
#import "../src/QTClipboardHistory.h"
@interface QTPreviewDelegate : NSObject <NSApplicationDelegate>
@property QTPreferencesWindow *settings;
@property QTOptionalServices *services;
@property QTClipboardHistoryWindow *history;
@end
@implementation QTPreviewDelegate
- (void)applicationDidFinishLaunching:(NSNotification *)note { [self.settings showPreferences]; }
- (void)showSettings:(id)sender { [self.settings showPreferences]; }
- (void)showAI:(id)sender { [self.services showAIWithText:@"这是一段用于检查窗口排版的演示文字。"] ; }
- (void)showSpeech:(id)sender { [self.services showSpeech]; }
- (void)showHistory:(id)sender { [self.history showHistory]; }
@end
int main(void) {
    @autoreleasepool {
        [NSApplication sharedApplication]; [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
        QTPreviewDelegate *delegate = [QTPreviewDelegate new]; NSApp.delegate = delegate;
        NSString *directory = [NSTemporaryDirectory() stringByAppendingPathComponent:[@"quiettype-ui-preview-" stringByAppendingString:NSUUID.UUID.UUIDString]];
        QTPreferences *preferences = [[QTPreferences alloc] initWithDirectory:directory error:NULL];
        [QTPreferences setSharedPreferences:preferences];
        NSMutableSet *features = [NSMutableSet setWithArray:preferences.snapshot.allKeys];
        [features addObject:QTPreferencesFeatureAIConfiguration];
        delegate.settings = [[QTPreferencesWindow alloc] initWithPreferences:preferences enabledFeatures:features];
        delegate.services = [[QTOptionalServices alloc] initWithPreferences:preferences transport:nil];
        __weak QTPreviewDelegate *weakDelegate = delegate;
        delegate.services.settingsHandler = ^{ [weakDelegate.settings showPreferences]; };
        QTClipboardHistory *history = [[QTClipboardHistory alloc] initWithDirectory:[directory stringByAppendingPathComponent:@"history"] error:NULL];
        delegate.history = [[QTClipboardHistoryWindow alloc] initWithHistory:history];
        NSMenu *menu = [NSMenu new]; NSMenuItem *app = [NSMenuItem new]; [menu addItem:app];
        NSMenu *actions = [[NSMenu alloc] initWithTitle:@"Preview"]; app.submenu = actions;
        NSArray *entries = @[@[@"设置预览", @"showSettings:"], @[@"AI 窗口预览", @"showAI:"],
            @[@"语音窗口预览", @"showSpeech:"], @[@"剪贴板窗口预览", @"showHistory:"]];
        for (NSArray *entry in entries) {
            NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:entry[0] action:NSSelectorFromString(entry[1]) keyEquivalent:@""];
            item.target = delegate; [actions addItem:item];
        }
        [actions addItem:NSMenuItem.separatorItem];
        NSMenuItem *quit = [[NSMenuItem alloc] initWithTitle:@"退出预览" action:@selector(terminate:) keyEquivalent:@"q"];
        quit.target = NSApp; [actions addItem:quit]; NSApp.mainMenu = menu;
        [NSApp run];
    }
    return 0;
}
