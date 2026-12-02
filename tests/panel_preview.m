// Standalone AppKit preview. It does not load IMK or register an input source.
// Its real candidate content view is embedded in the main window so UI tools
// can inspect and click it. This does not test the separate panel's focus rules.
#import <Cocoa/Cocoa.h>
#import "../src/QTCandidatePanel.h"

@interface QTPreviewDelegate : NSObject <NSApplicationDelegate, NSWindowDelegate>
@property(nonatomic, strong) NSWindow *window;
@property(nonatomic, strong) NSTextView *editor;
@property(nonatomic, strong) NSTextField *status;
@property(nonatomic, strong) QTCandidatePanel *panel;
@property(nonatomic, strong) NSView *candidateHost;
@property(nonatomic) NSInteger page;
@end

@interface QTPreviewCandidateHostView : NSView
@end
@implementation QTPreviewCandidateHostView
- (BOOL)isFlipped { return YES; }
@end

static NSAttributedString *QTPreviewCandidate(NSString *word, NSString *gloss) {
    NSMutableAttributedString *result = [[NSMutableAttributedString alloc] initWithString:word];
    [result appendAttributedString:[[NSAttributedString alloc] initWithString:[@"  " stringByAppendingString:gloss]
        attributes:@{QTCandidateAnnotationAttribute: @"gloss", NSForegroundColorAttributeName: NSColor.secondaryLabelColor}]];
    return result;
}

@implementation QTPreviewDelegate
- (NSArray<NSAttributedString *> *)fixtures {
    NSArray *words = self.page == 0 ? @[@"复盘", @"付款", @"付盘", @"复判", @"富潘", @"复", @"付", @"父", @"福"]
                                  : @[@"是", @"时", @"事", @"十", @"使", @"市", @"式", @"石", @"师"];
    NSArray *glosses = self.page == 0 ? @[@"retrospective (work); game review (chess/Go)", @"make a payment", @"", @"review a judgment", @"", @"repeat; recover", @"pay", @"father", @"good fortune"]
                                     : @[@"be; yes", @"time", @"matter; event", @"ten", @"make; cause", @"city; market", @"form; style", @"stone", @"teacher; master"];
    NSMutableArray *items = [NSMutableArray array];
    for (NSUInteger i = 0; i < words.count; ++i) [items addObject:QTPreviewCandidate(words[i], glosses[i])];
    return items;
}
- (void)showPanel:(id)sender {
    NSRect editorRect = [self.editor convertRect:NSMakeRect(12, 44, 1, 20) toView:nil];
    NSRect anchor = [self.window convertRectToScreen:editorRect];
    [self.panel showCandidates:[self fixtures] highlightedIndex:0
        preedit:self.page == 0 ? @"fu pan" : @"shi" anchorRect:anchor page:self.page hasNextPage:self.page == 0];
    // Test-only embedding: reuse exactly the production views and their mouse
    // handlers without exporting test APIs from QTCandidatePanel.
    NSWindow *floatingWindow = [self.panel valueForKey:@"window"];
    NSView *surface = [self.panel valueForKey:@"content"];
    if (floatingWindow.contentView == surface) {
        [surface removeFromSuperview];
        floatingWindow.contentView = [[NSView alloc] initWithFrame:NSZeroRect];
    }
    if (surface.superview != self.candidateHost) [self.candidateHost addSubview:surface];
    [floatingWindow orderOut:nil];
}
- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    self.window = [[NSWindow alloc] initWithContentRect:NSMakeRect(120, 80, 850, 710)
        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskResizable
        backing:NSBackingStoreBuffered defer:NO];
    self.window.title = @"QuietType 候选面板预览";
    self.window.delegate = self;
    NSView *content = self.window.contentView;
    NSTextField *instructions = [NSTextField labelWithString:@"嵌入测试：点击、悬停和翻页使用真实候选组件；浮窗焦点需在安装版另测。"];
    instructions.frame = NSMakeRect(24, 666, 800, 22);
    [content addSubview:instructions];
    NSButton *show = [NSButton buttonWithTitle:@"显示候选" target:self action:@selector(showPanel:)];
    show.frame = NSMakeRect(24, 622, 110, 30);
    [content addSubview:show];
    self.status = [NSTextField labelWithString:@"等待选择"];
    self.status.frame = NSMakeRect(154, 626, 660, 22);
    [content addSubview:self.status];
    self.candidateHost = [[QTPreviewCandidateHostView alloc] initWithFrame:NSMakeRect(24, 220, 802, 388)];
    [content addSubview:self.candidateHost];
    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(24, 24, 802, 180)];
    scroll.borderType = NSBezelBorder;
    scroll.hasVerticalScroller = YES;
    self.editor = [[NSTextView alloc] initWithFrame:scroll.bounds];
    self.editor.font = [NSFont systemFontOfSize:20];
    self.editor.accessibilityLabel = @"候选上屏测试编辑区";
    self.editor.string = @"";
    scroll.documentView = self.editor;
    [content addSubview:scroll];
    self.panel = [[QTCandidatePanel alloc] init];
    __weak QTPreviewDelegate *weakSelf = self;
    self.panel.selectionHandler = ^(NSUInteger index) {
        QTPreviewDelegate *owner = weakSelf;
        NSArray *items = [owner fixtures];
        NSString *word = [[items[index] string] componentsSeparatedByString:@"  "].firstObject;
        [owner.editor insertText:word replacementRange:NSMakeRange(NSNotFound, 0)];
        owner.status.stringValue = [NSString stringWithFormat:@"已选 %lu：%@ · 编辑区焦点 %@", (unsigned long)index + 1, word,
            owner.window.firstResponder == owner.editor ? @"保留" : @"丢失"];
        [owner.panel hide];
    };
    self.panel.pageHandler = ^(NSInteger delta) {
        QTPreviewDelegate *owner = weakSelf;
        owner.page = MAX(0, MIN(1, owner.page + delta));
        [owner showPanel:nil];
    };
    [self.window makeKeyAndOrderFront:nil];
    [self.window makeFirstResponder:self.editor];
    [NSApp activateIgnoringOtherApps:YES];
    [self showPanel:nil];
}
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender { return YES; }
- (void)windowWillClose:(NSNotification *)notification { [self.panel hide]; }
@end

int main(int argc, const char **argv) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        NSApp.activationPolicy = NSApplicationActivationPolicyRegular;
        QTPreviewDelegate *delegate = [[QTPreviewDelegate alloc] init];
        NSApp.delegate = delegate;
        [NSApp run];
    }
}
