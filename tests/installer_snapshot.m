// 安装器窗口离屏截图 + 重叠检查（#30）。只在 --preview 模式里切界面状态：
// 不安装、不启动、不切输入法、不读写 ~/Library；窗口不上屏。
// 用法见 tests/run_installer.sh；可选参数：截图输出目录（不给就只做检查）。
#import <objc/runtime.h>
#define main QTInstallerMain
#include "../installer/main.m"
#undef main

static int failures = 0;
static void Check(BOOL ok, NSString *message) {
    if (!ok) { fprintf(stderr, "FAIL: %s\n", message.UTF8String); failures++; }
}
static void Leaves(NSView *view, NSMutableArray<NSView *> *out) {
    if (view.isHiddenOrHasHiddenAncestor) return;
    if ([view isKindOfClass:NSControl.class] || [view isKindOfClass:NSProgressIndicator.class] ||
        [view isKindOfClass:NSImageView.class]) { [out addObject:view]; return; }
    for (NSView *child in view.subviews) Leaves(child, out);
}
static NSString *Name(NSView *view) {
    if ([view isKindOfClass:NSButton.class]) return [NSString stringWithFormat:@"按钮「%@」", ((NSButton *)view).title];
    if ([view isKindOfClass:NSTextField.class]) {
        NSString *text = ((NSTextField *)view).stringValue;
        return [NSString stringWithFormat:@"文字「%@」", text.length > 12 ? [text substringToIndex:12] : text];
    }
    return NSStringFromClass(view.class);
}
static void Inspect(InstallerDelegate *delegate, NSString *state, NSString *directory) {
    NSView *content = delegate.window.contentView;
    [content layoutSubtreeIfNeeded];
    NSMutableArray<NSView *> *views = [NSMutableArray array];
    Leaves(content, views);
    for (NSUInteger i = 0; i < views.count; i++) {
        NSRect a = [content convertRect:views[i].bounds fromView:views[i]];
        Check(NSContainsRect(NSInsetRect(content.bounds, 8, 8), a),
              [NSString stringWithFormat:@"%@：%@ 超出窗口 %@", state, Name(views[i]), NSStringFromRect(a)]);
        if ([views[i] isKindOfClass:NSTextField.class]) {
            NSTextField *field = (NSTextField *)views[i];
            NSSize needed = [field.cell cellSizeForBounds:NSMakeRect(0, 0, NSWidth(a), CGFLOAT_MAX)];
            Check(needed.height <= NSHeight(a) + 1,
                  [NSString stringWithFormat:@"%@：%@ 文字被截断（需要 %.0f，实际 %.0f）", state, Name(field), needed.height, NSHeight(a)]);
        }
        for (NSUInteger j = i + 1; j < views.count; j++) {
            NSRect b = [content convertRect:views[j].bounds fromView:views[j]];
            NSRect overlap = NSIntersectionRect(a, b);
            Check(NSWidth(overlap) < 0.5 || NSHeight(overlap) < 0.5,
                  [NSString stringWithFormat:@"%@：%@ 和 %@ 重叠 %@", state, Name(views[i]), Name(views[j]), NSStringFromRect(overlap)]);
        }
    }
    if (!directory) return;
    for (NSString *mode in @[@"浅色", @"深色"]) {
        NSAppearance *appearance = [NSAppearance appearanceNamed:[mode isEqual:@"浅色"] ? NSAppearanceNameAqua : NSAppearanceNameDarkAqua];
        delegate.window.appearance = appearance;
        [content layoutSubtreeIfNeeded];
        __block NSBitmapImageRep *rep;
        [appearance performAsCurrentDrawingAppearance:^{
            // The content view is transparent; paint the window background
            // first so dark mode is readable off screen.
            rep = [content bitmapImageRepForCachingDisplayInRect:content.bounds];
            NSGraphicsContext *context = [NSGraphicsContext graphicsContextWithBitmapImageRep:rep];
            [NSGraphicsContext saveGraphicsState];
            NSGraphicsContext.currentContext = context;
            [NSColor.windowBackgroundColor setFill];
            NSRectFill(content.bounds);
            [NSGraphicsContext restoreGraphicsState];
            [content cacheDisplayInRect:content.bounds toBitmapImageRep:rep];
        }];
        NSString *file = [directory stringByAppendingPathComponent:[NSString stringWithFormat:@"%@-%@.png", state, mode]];
        [[rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:file atomically:YES];
    }
}

int main(int argc, const char **argv) { @autoreleasepool {
    // Keep everything off screen and out of the Dock.
    [NSApplication sharedApplication];
    NSApp.activationPolicy = NSApplicationActivationPolicyProhibited;
    method_setImplementation(class_getInstanceMethod(NSApplication.class, @selector(setActivationPolicy:)),
                             imp_implementationWithBlock(^BOOL(id x, NSInteger p) { return YES; }));
    method_setImplementation(class_getInstanceMethod(NSApplication.class, @selector(activateIgnoringOtherApps:)),
                             imp_implementationWithBlock(^(id x, BOOL f) {}));
    method_setImplementation(class_getInstanceMethod(NSWindow.class, @selector(makeKeyAndOrderFront:)),
                             imp_implementationWithBlock(^(id x, id s) {}));
    if (![NSProcessInfo.processInfo.arguments containsObject:@"--preview"]) {
        fprintf(stderr, "must run with --preview\n"); return 2;
    }
    NSString *directory = nil;
    for (int i = 1; i < argc; i++) if (strcmp(argv[i], "--preview")) directory = @(argv[i]);
    if (directory) [NSFileManager.defaultManager createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:NULL];
    // #34: adding / not-listed are the macOS 27 states (three add steps, the
    // rare unlisted case). #9 (11-02): no password is ever asked; "-reopen"
    // states name running sandboxed apps (WeChat, QQ) that must be reopened.
    NSArray *states = @[@"install", @"update", @"installing", @"ready", @"starting", @"slow", @"success",
                        @"success-reopen", @"install-failed", @"launch-pending", @"adding", @"adding-reopen", @"not-listed",
                        @"unconfirmed"];
    NSDictionary *names = @{@"install": @"01-准备安装", @"update": @"02-准备更新", @"installing": @"03-安装中",
                            @"ready": @"04-已装好待开始", @"starting": @"05-启动切换中", @"slow": @"06-启动较慢",
                            @"success": @"07-成功", @"success-reopen": @"07b-成功-有应用要重开",
                            @"install-failed": @"08-失败-安装未完成", @"launch-pending": @"09-失败-还在启动",
                            @"adding": @"10-待添加-三步说明", @"adding-reopen": @"10b-待添加-有应用要重开",
                            @"unconfirmed": @"11-失败-未确认", @"not-listed": @"12-系统未列出"};
    // What each state must show (visible buttons) so a regression in
    // presentation, not only in layout, fails the snapshot run.
    NSDictionary<NSString *, NSArray *> *expectedButtons = @{
        @"adding": @[@"复制安装诊断", @"打开键盘设置"], @"adding-reopen": @[@"复制安装诊断", @"打开键盘设置"],
        @"not-listed": @[@"复制安装诊断", @"关闭"], @"success-reopen": @[@"完成"], @"success": @[@"完成"]};
    for (NSString *state in states) {
        InstallerDelegate *delegate = [InstallerDelegate new];
        [delegate applicationDidFinishLaunching:[NSNotification notificationWithName:NSApplicationDidFinishLaunchingNotification object:NSApp]];
        Check(delegate.preview, @"snapshot runs in preview mode only");
        if (![state isEqual:@"install"]) [delegate showPreviewState:state];
        Inspect(delegate, names[state], directory);
        NSMutableArray *visible = [NSMutableArray array];
        for (NSButton *button in [delegate allButtons]) if (!button.hidden) [visible addObject:button.title];
        if (expectedButtons[state])
            Check([visible isEqual:expectedButtons[state]],
                  [NSString stringWithFormat:@"%@：按钮应为 %@，实际 %@", names[state], expectedButtons[state], visible]);
        NSString *text = delegate.status.hidden ? @"" : delegate.status.stringValue;
        // Everything a person can read: heading, status, every button (shown
        // or not) and every menu item.
        NSMutableString *all = [NSMutableString stringWithFormat:@"%@\n%@\n%@", delegate.window.title, delegate.heading.stringValue, text];
        for (NSButton *button in [delegate allButtons]) [all appendFormat:@"\n%@", button.title];
        for (NSMenuItem *top in NSApp.mainMenu.itemArray)
            for (NSMenuItem *item in top.submenu.itemArray) [all appendFormat:@"\n%@", item.title];
        Check(![all containsString:@"密码"] && ![all containsString:@"注销"] && ![all containsString:@"重新登录"] &&
              ![all containsString:@"登记"] && ![all containsString:@"管理员"],
              [NSString stringWithFormat:@"%@：全文不应出现密码、注销、重新登录、登记、管理员", names[state]]);
        if ([state hasPrefix:@"adding"])
            Check([text containsString:@"编辑…"] && [text containsString:@"+"] && [text containsString:@"简体中文"] &&
                  [text containsString:@"添加"] && [text containsString:@"自动完成"] && !delegate.addedTimer,
                  [NSString stringWithFormat:@"%@：三步说明齐全，预览不启动定时检查", names[state]]);
        if ([state isEqual:@"success-reopen"])
            Check([text isEqual:@"微信、QQ 正在运行：退出后重新打开即可使用 Ztype。"],
                  [NSString stringWithFormat:@"%@：提示微信、QQ 退出后重新打开（实际：%@）", names[state], text]);
        if ([state isEqual:@"adding-reopen"])
            Check([text containsString:@"微信、QQ、备忘录等 5 个应用正在运行：退出后重新打开即可使用 Ztype。"] && ![text containsString:@"钉钉"],
                  [NSString stringWithFormat:@"%@：超过 3 个应用写「等 N 个应用」", names[state]]);
        if ([state isEqual:@"success"] || [state isEqual:@"adding"] || [state isEqual:@"ready"])
            Check(![text containsString:@"正在运行"], [NSString stringWithFormat:@"%@：没有要重开的应用时不提示", names[state]]);
        if ([state isEqual:@"not-listed"])
            Check([text containsString:@"重新打开"], @"12-系统未列出：提示重新打开安装器");
        // #46: only "已装好" quits by itself; errors, diagnostics, the add
        // steps and "not listed" stay on screen.
        Check(([state hasPrefix:@"success"]) == (delegate.autoQuitTimer != nil),
              [NSString stringWithFormat:@"%@：%@", names[state], [state hasPrefix:@"success"] ? @"已装好应安排自动退出" : @"不应自动退出"]);
        [delegate cancelAutoQuit];
        [delegate.window close];
    }

    // #46: the auto-quit runs through a stand-in, never [NSApp terminate:].
    {
        __block NSUInteger quits = 0;
        InstallerDelegate *delegate = [InstallerDelegate new];
        [delegate applicationDidFinishLaunching:[NSNotification notificationWithName:NSApplicationDidFinishLaunchingNotification object:NSApp]];
        Check(delegate.autoQuitDelay == 2, @"#46 已装好默认停留 2 秒");
        delegate.quitHandler = ^{ quits++; };
        delegate.autoQuitDelay = 0.2;
        [delegate showPreviewState:@"success-reopen"];
        Check(delegate.autoQuitTimer != nil && quits == 0, @"#46 已装好（含微信、QQ 重开提示）安排自动退出，不立即退出");
        [delegate presentSuccessState];  // refreshing the screen does not postpone or double the quit
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
        Check(quits == 0, @"#46 时间未到不退出");
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.4]];
        Check(quits == 1 && delegate.autoQuitTimer == nil, [NSString stringWithFormat:@"#46 约 2 秒后自动退出一次（实际 %lu 次）", (unsigned long)quits]);

        // "完成" quits at once and cancels the pending auto-quit.
        quits = 0;
        [delegate showPreviewState:@"success"];
        [delegate finish:nil];
        Check(quits == 1 && delegate.autoQuitTimer == nil, @"#46 点「完成」立即退出");
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.4]];
        Check(quits == 1, @"#46 点「完成」后不再自动退出第二次");

        // Leaving "已装好" (an error, reinstall) cancels the auto-quit.
        quits = 0;
        [delegate showPreviewState:@"success"];
        [delegate showPreviewState:@"unconfirmed"];
        Check(delegate.autoQuitTimer == nil, @"#46 出错后取消自动退出");
        [delegate showPreviewState:@"success"];
        [delegate showPreviewState:@"not-listed"];
        Check(delegate.autoQuitTimer == nil, @"#46 系统未列出时取消自动退出");
        [delegate showPreviewState:@"success"];
        [delegate showPreviewState:@"adding"];
        Check(delegate.autoQuitTimer == nil, @"#46 还差一步时不自动退出");
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.4]];
        Check(quits == 0, @"#46 非成功界面不会自动退出");

        // "还差一步": the window is put in front of System Settings once,
        // without activating the installer.
        __block NSUInteger fronts = 0;
        Method orderFront = class_getInstanceMethod(NSWindow.class, @selector(orderFrontRegardless));
        IMP original = method_setImplementation(orderFront, imp_implementationWithBlock(^(id window) { fronts++; }));
        [delegate settingsDidComeToFront];
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.7]];
        [delegate settingsDidComeToFront];
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.7]];
        Check(fronts == 1 && delegate.broughtFrontForSettings, [NSString stringWithFormat:@"#46 还差一步：窗口带到系统设置前面一次（实际 %lu 次）", (unsigned long)fronts]);
        InstallerDelegate *other = [InstallerDelegate new];
        [other applicationDidFinishLaunching:[NSNotification notificationWithName:NSApplicationDidFinishLaunchingNotification object:NSApp]];
        [other showPreviewState:@"unconfirmed"];
        [other settingsDidComeToFront];
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.7]];
        Check(fronts == 1, @"#46 不在「还差一步」时不抢到前面");
        method_setImplementation(orderFront, original);
        [other.window close];
        [delegate.window close];
    }
    if (failures) { fprintf(stderr, "%d installer layout failures\n", failures); return 1; }
    printf("PASS: installer layout, %lu states, no overlapping or clipped controls%s\n", (unsigned long)states.count,
           directory ? ", screenshots written" : "");
    return 0;
}}
