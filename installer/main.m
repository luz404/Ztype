#import <Cocoa/Cocoa.h>
#import <CommonCrypto/CommonDigest.h>
#import "QTInstallTransaction.h"
#import "QTInstallerSystem.h"

static NSError *InstallError(NSString *message) {
    return [NSError errorWithDomain:@"Ztype.Installer" code:1
                           userInfo:@{NSLocalizedDescriptionKey: message}];
}

static NSString *SHA256(NSURL *file, NSError **error) {
    NSInputStream *stream = [NSInputStream inputStreamWithURL:file];
    [stream open];
    CC_SHA256_CTX context; CC_SHA256_Init(&context);
    uint8_t buffer[65536]; NSInteger count;
    while ((count = [stream read:buffer maxLength:sizeof(buffer)]) > 0)
        CC_SHA256_Update(&context, buffer, (CC_LONG)count);
    NSError *failure = stream.streamError; [stream close];
    if (count < 0 || failure) { if (error) *error = failure ?: InstallError(@"无法读取安装包。"); return nil; }
    unsigned char digest[CC_SHA256_DIGEST_LENGTH]; CC_SHA256_Final(digest, &context);
    NSMutableString *hex = [NSMutableString string];
    for (NSUInteger i=0; i<sizeof(digest); i++) [hex appendFormat:@"%02x", digest[i]];
    return hex;
}

// #34: the steps users follow in Keyboard settings on macOS 27, where no
// program may enable a third-party input method by itself.
static NSString *const QTAddStepsText =
    @"请在打开的「键盘」设置里添加 Ztype：\n"
     "1. 点「输入法」右边的「编辑…」\n"
     "2. 点左下角「+」\n"
     "3. 选「简体中文」里的 Ztype，再点「添加」\n"
     "加好后这里会自动完成。";

typedef NS_ENUM(NSInteger, QTScreen) {
    QTScreenInstall, QTScreenReady, QTScreenSuccess, QTScreenAdding, QTScreenNotListed,
    QTScreenUnconfirmed, QTScreenLaunchPending
};

@interface InstallerDelegate : NSObject <NSApplicationDelegate, NSWindowDelegate>
@property NSWindow *window;
@property NSTextField *heading;
@property NSTextField *status;
@property NSProgressIndicator *progress;
@property NSButton *installButton;
@property NSButton *settingsButton;
@property NSButton *useButton;
@property NSButton *checkButton;
@property NSButton *diagnosticsButton;
@property QTInstallerSession *session;
@property BOOL busy;
@property BOOL preview;
@property BOOL installed;
@property BOOL usingInstalled;
// #9: preview only, stands in for session.appsToReopen.
@property NSArray<NSString *> *previewAppsToReopen;
@property QTScreen screen;
// #34: polls every 3 s while the add steps are shown.
@property NSTimer *addedTimer;
@property NSUInteger addedNotReadyChecks;
@property BOOL addedFallbackSpent;
// #46: after "已装好" the installer quits by itself after autoQuitDelay
// seconds (default 2). quitHandler stands in for [NSApp terminate:] in tests.
@property NSTimer *autoQuitTimer;
@property NSTimeInterval autoQuitDelay;
@property(copy) void (^quitHandler)(void);
// #46: the add steps window is brought in front of System Settings once.
@property BOOL broughtFrontForSettings;
@property id settingsActivationObserver;
@end

// #30: a small window sized by its content. Normal flow shows only the icon,
// "Ztype <version>", one main button and the progress bar. A short status line
// and the diagnostics / keyboard settings / recheck buttons appear only when
// something needs the user's attention.
@implementation InstallerDelegate
- (NSString *)payloadVersion {
    NSString *version = QTPayloadManifest()[@"Version"];
    return version ?: (self.preview ? @"0.9.4" : nil);
}
- (void)setHeadingSuffix:(NSString *)suffix {
    NSString *version = [self payloadVersion];
    NSString *name = version ? [@"Ztype " stringByAppendingString:version] : @"Ztype";
    self.heading.stringValue = suffix.length ? [name stringByAppendingFormat:@" %@", suffix] : name;
}
- (NSButton *)button:(NSString *)title action:(SEL)action primary:(BOOL)primary {
    NSButton *button = [NSButton buttonWithTitle:title target:self action:action];
    button.bezelStyle = NSBezelStyleRounded;
    if (primary) {
        [button.widthAnchor constraintGreaterThanOrEqualToConstant:96].active = YES;
        button.keyEquivalent = @"\r";
    }
    return button;
}
- (NSArray<NSButton *> *)allButtons {
    return @[self.diagnosticsButton, self.settingsButton, self.checkButton, self.useButton, self.installButton];
}
// #9: "微信、QQ 正在运行：退出后重新打开即可使用 Ztype。" or nil.
- (NSString *)reopenNote {
    return QTReopenAppsText(self.preview ? (self.previewAppsToReopen ?: @[]) : self.session.appsToReopen);
}
- (void)buildLayout {
    NSView *content = self.window.contentView;
    NSImageView *icon = [NSImageView imageViewWithImage:NSApp.applicationIconImage];
    [icon.widthAnchor constraintEqualToConstant:56].active = YES;
    [icon.heightAnchor constraintEqualToConstant:56].active = YES;
    self.heading = [NSTextField labelWithString:@"Ztype"];
    self.heading.font = [NSFont systemFontOfSize:17 weight:NSFontWeightSemibold];
    NSStackView *header = [NSStackView stackViewWithViews:@[icon, self.heading]];
    header.spacing = 14; header.alignment = NSLayoutAttributeCenterY;

    self.status = [NSTextField wrappingLabelWithString:@""];
    self.status.font = [NSFont systemFontOfSize:12];
    self.status.textColor = NSColor.secondaryLabelColor;
    self.status.preferredMaxLayoutWidth = 320;
    self.status.hidden = YES;

    // The bar sits in a row of fixed height that never hides, so starting and
    // finishing work does not resize the window.
    self.progress = [NSProgressIndicator new];
    self.progress.style = NSProgressIndicatorStyleBar; self.progress.indeterminate = YES;
    self.progress.controlSize = NSControlSizeSmall;
    self.progress.translatesAutoresizingMaskIntoConstraints = NO;
    NSView *progressRow = [NSView new];
    [progressRow addSubview:self.progress];
    [NSLayoutConstraint activateConstraints:@[
        [progressRow.heightAnchor constraintEqualToConstant:12],
        [self.progress.leadingAnchor constraintEqualToAnchor:progressRow.leadingAnchor],
        [self.progress.trailingAnchor constraintEqualToAnchor:progressRow.trailingAnchor],
        [self.progress.centerYAnchor constraintEqualToAnchor:progressRow.centerYAnchor],
    ]];
    self.progress.hidden = YES;

    self.diagnosticsButton = [self button:@"复制安装诊断" action:@selector(copyDiagnostics:) primary:NO];
    self.settingsButton = [self button:@"打开键盘设置" action:@selector(settings:) primary:NO];
    self.checkButton = [self button:@"重新检查" action:@selector(check:) primary:YES];
    self.useButton = [self button:@"开始使用" action:@selector(use:) primary:YES];
    self.installButton = [self button:@"安装" action:@selector(install:) primary:YES];
    NSStackView *buttons = [NSStackView new];
    buttons.spacing = 8; buttons.alignment = NSLayoutAttributeCenterY;
    [buttons addView:self.diagnosticsButton inGravity:NSStackViewGravityLeading];
    for (NSButton *button in @[self.settingsButton, self.checkButton, self.useButton, self.installButton])
        [buttons addView:button inGravity:NSStackViewGravityTrailing];

    NSStackView *column = [NSStackView stackViewWithViews:@[header, self.status, progressRow, buttons]];
    column.orientation = NSUserInterfaceLayoutOrientationVertical;
    column.alignment = NSLayoutAttributeLeading; column.spacing = 12;
    column.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:column];
    [NSLayoutConstraint activateConstraints:@[
        [column.topAnchor constraintEqualToAnchor:content.topAnchor constant:20],
        [column.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20],
        [column.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20],
        [column.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-20],
        [column.widthAnchor constraintEqualToConstant:320],
        [self.status.widthAnchor constraintEqualToAnchor:column.widthAnchor],
        [progressRow.widthAnchor constraintEqualToAnchor:column.widthAnchor],
        [buttons.widthAnchor constraintEqualToAnchor:column.widthAnchor],
    ]];
    [self showButtons:@[self.installButton] status:nil];
}
// Height follows the content; the top edge stays where it is.
- (void)fitWindow {
    NSView *content = self.window.contentView;
    [content layoutSubtreeIfNeeded];
    NSSize size = content.fittingSize;
    NSRect frame = [self.window frameRectForContentRect:NSMakeRect(0, 0, size.width, size.height)];
    NSRect old = self.window.frame;
    frame.origin = NSMakePoint(NSMinX(old), NSMaxY(old) - NSHeight(frame));
    [self.window setFrame:frame display:YES];
}
// Exactly these buttons are shown; a nil status hides the status line.
- (void)showButtons:(NSArray<NSButton *> *)visible status:(NSString *)status {
    for (NSButton *button in [self allButtons])
        button.hidden = ![visible containsObject:button];
    self.status.stringValue = status ?: @"";
    self.status.hidden = !status.length;
    [self fitWindow];
}
- (void)setWorking:(BOOL)working {
    self.progress.hidden = !working;
    if (working) [self.progress startAnimation:nil]; else [self.progress stopAnimation:nil];
    for (NSButton *button in [self allButtons])
        button.enabled = !working;
}
- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    self.preview = [NSProcessInfo.processInfo.arguments containsObject:@"--preview"];
    if (self.autoQuitDelay <= 0) self.autoQuitDelay = 2;
    self.session = [QTInstallerSession new];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
    NSMenu *menu = [NSMenu new]; NSMenuItem *appItem = [NSMenuItem new];
    [menu addItem:appItem]; NSMenu *appMenu = [NSMenu new];
    NSMenuItem *reinstall = [appMenu addItemWithTitle:@"重新安装 Ztype…" action:@selector(prepareReinstall:) keyEquivalent:@""];
    reinstall.target = self;
    [appMenu addItem:NSMenuItem.separatorItem];
    [appMenu addItemWithTitle:@"退出 Ztype 安装器" action:@selector(terminate:) keyEquivalent:@"q"];
    appItem.submenu = appMenu; NSApp.mainMenu = menu;
    self.window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0,0,360,150)
        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable
        backing:NSBackingStoreBuffered defer:NO];
    self.window.title = @"安装 Ztype"; self.window.delegate = self;
    self.window.releasedWhenClosed = NO;
    [self buildLayout];
    [self setHeadingSuffix:nil];
    if (!self.preview) {
        NSString *installedPath = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Input Methods/Ztype.app"];
        if ([NSFileManager.defaultManager fileExistsAtPath:installedPath] && ![self installedMatchesPayload:installedPath]) {
            // A different build is installed: offer the update directly (#14).
            self.installButton.title = [NSString stringWithFormat:@"更新到 %@", QTPayloadManifest()[@"Version"]];
            [self fitWindow];
        } else if ([NSFileManager.defaultManager fileExistsAtPath:installedPath]) {
            NSError *error = nil;
            if ([self.session refreshInstalledInputMethod:&error]) {
                self.installed = YES;
                [self continueAfterRegistrationReopened:YES];
            } else {
                [self showButtons:@[self.diagnosticsButton, self.installButton] status:@"无法确认已安装的 Ztype，可以重新安装。"];
            }
        }
    }
    for (NSString *argument in NSProcessInfo.processInfo.arguments)
        if (self.preview && [argument hasPrefix:@"--preview-"]) [self showPreviewState:[argument substringFromIndex:10]];
    [self.window center]; [self.window makeKeyAndOrderFront:nil]; [NSApp activateIgnoringOtherApps:YES];
}
- (BOOL)installedMatchesPayload:(NSString *)path {
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:[path stringByAppendingPathComponent:@"Contents/Info.plist"]];
    NSDictionary *manifest = QTPayloadManifest();
    if (!manifest[@"ExecutableSHA256"]) return NO;
    NSString *digest = SHA256([NSURL fileURLWithPath:[path stringByAppendingPathComponent:@"Contents/MacOS/QuietType"]], NULL);
    return [info[@"CFBundleShortVersionString"] isEqual:manifest[@"Version"]] &&
        [info[@"CFBundleVersion"] isEqual:manifest[@"Build"]] && [digest isEqual:manifest[@"ExecutableSHA256"]];
}
// After registration (fresh install) or a successful refresh (reopened):
// Ready begins use; otherwise the "+" list is refreshed so Ztype shows up
// without logging out, Keyboard settings opens, Ztype is warmed up in the
// background and the add steps are shown while the installer watches.
- (void)continueAfterRegistrationReopened:(BOOL)reopened {
    // #9: sandboxed apps (App Store WeChat, QQ) keep their own stale input
    // source cache; delete it so they list Ztype after reopening. Apps that
    // are running are named on screen; the input method cleans their cache
    // when they quit (#46), so the installer does not stay open for them.
    [self.session clearSandboxedAppCaches];
    if (self.session.activationState == QTInstallerActivationStateReady) {
        [self presentActivationState:QTInstallerActivationStateReady];
        // Switch to the new input method without another click (#21).
        // Not [self use:nil] here: this may run in a GCD main-queue block,
        // which is not re-entered while begin-use waits (#29).
        if (!reopened) [self performSelector:@selector(use:) withObject:nil afterDelay:0];
        return;
    }
    if (reopened) [self.session registerInstalledAgainIfUnlisted];
    if (!self.session.sourcesListed) { [self presentNotListedState]; return; }
    self.busy = YES; [self setWorking:YES];
    [self.session refreshAddInputSourceList];
    self.busy = NO; [self setWorking:NO];
    [self.session warmUpInstalledApplication];
    [self presentAddStepsState];
    [self bringFrontAfterSettingsOpens];
}
// #46: Keyboard settings opens on top of the installer, which then looks like
// it runs in the background. Once System Settings is in front, put the window
// with the three steps in front of it once (without taking focus from it).
- (void)bringFrontAfterSettingsOpens {
    if (self.preview || self.broughtFrontForSettings || self.settingsActivationObserver) return;
    __weak typeof(self) weakSelf = self;
    self.settingsActivationObserver = [NSWorkspace.sharedWorkspace.notificationCenter
        addObserverForName:NSWorkspaceDidActivateApplicationNotification object:nil queue:NSOperationQueue.mainQueue
                usingBlock:^(NSNotification *notification) {
        NSRunningApplication *application = notification.userInfo[NSWorkspaceApplicationKey];
        if ([application.bundleIdentifier isEqual:@"com.apple.systempreferences"]) [weakSelf settingsDidComeToFront];
    }];
    // If Settings never reports activation: a one-shot fallback.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 4 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        [weakSelf settingsDidComeToFront];
    });
}
- (void)settingsDidComeToFront {
    if (self.settingsActivationObserver) {
        [NSWorkspace.sharedWorkspace.notificationCenter removeObserver:self.settingsActivationObserver];
        self.settingsActivationObserver = nil;
    }
    if (self.broughtFrontForSettings) return;
    // Settings orders its own window front a moment after it activates.
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [weakSelf bringWindowFrontForSettings];
    });
}
- (void)bringWindowFrontForSettings {
    if (self.broughtFrontForSettings || self.screen != QTScreenAdding) return;
    self.broughtFrontForSettings = YES;
    [self.window orderFrontRegardless];
}
- (void)presentActivationState:(QTInstallerActivationState)state {
    if (!(state == QTInstallerActivationStateReady && self.usingInstalled)) [self cancelAutoQuit];
    if (state == QTInstallerActivationStateReady) {
        if (self.usingInstalled) { [self presentSuccessState]; return; }
        self.screen = QTScreenReady;
        [self setHeadingSuffix:nil];
        self.useButton.title = @"开始使用"; self.useButton.action = @selector(use:);
        [self showButtons:@[self.useButton] status:[self reopenNote]];
    } else if (self.session.sourcesListed || self.preview) {
        [self presentAddStepsState];
    } else {
        [self presentNotListedState];
    }
}
// #34: the user adds Ztype in Keyboard settings; the installer notices by
// itself (3-second poll, window focus changes) and finishes.
- (void)presentAddStepsState {
    [self cancelAutoQuit];
    self.screen = QTScreenAdding;
    [self setHeadingSuffix:@"还差一步"];
    NSString *note = [self reopenNote];
    NSString *text = note ? [NSString stringWithFormat:@"%@\n\n%@", QTAddStepsText, note] : QTAddStepsText;
    [self showButtons:@[self.diagnosticsButton, self.settingsButton] status:text];
    [self startWaitingForAdd];
}
// Rare: the system does not list Ztype at all. Reopening the installer
// registers it again; logging out is never suggested (11-02).
- (void)presentNotListedState {
    [self stopWaitingForAdd];
    [self cancelAutoQuit];
    self.screen = QTScreenNotListed;
    [self setHeadingSuffix:nil];
    self.useButton.title = @"关闭"; self.useButton.action = @selector(finish:);
    [self showButtons:@[self.diagnosticsButton, self.useButton]
               status:@"系统暂时没有列出 Ztype。请关闭安装器，重新打开再试。"];
}
- (void)presentSuccessState {
    [self stopWaitingForAdd];
    self.screen = QTScreenSuccess;
    [self setHeadingSuffix:@"已装好"];
    self.useButton.title = @"完成"; self.useButton.action = @selector(finish:);
    [self showButtons:@[self.useButton] status:[self reopenNote]];
    [self scheduleAutoQuit];
}
// #46: "已装好" stays about two seconds, then the installer quits by itself;
// "完成" quits at once. Errors, diagnostics and "not listed" never get here.
- (void)scheduleAutoQuit {
    if (self.autoQuitTimer) return;
    self.autoQuitTimer = [NSTimer scheduledTimerWithTimeInterval:self.autoQuitDelay > 0 ? self.autoQuitDelay : 2
                                                          target:self selector:@selector(autoQuitTimerFired:)
                                                        userInfo:nil repeats:NO];
}
- (void)cancelAutoQuit {
    [self.autoQuitTimer invalidate];
    self.autoQuitTimer = nil;
}
- (void)autoQuitTimerFired:(NSTimer *)timer {
    self.autoQuitTimer = nil;
    if (self.screen != QTScreenSuccess || self.busy || self.window.attachedSheet) return;
    [self quit];
}
- (void)quit {
    [self cancelAutoQuit];
    if (self.quitHandler) self.quitHandler(); else [NSApp terminate:nil];
}
// Registered but the first launch was not confirmed in time (#29).
- (void)presentLaunchPendingState {
    [self stopWaitingForAdd];
    [self cancelAutoQuit];
    self.screen = QTScreenLaunchPending;
    [self setHeadingSuffix:nil];
    self.useButton.title = @"再试一次"; self.useButton.action = @selector(use:);
    [self showButtons:@[self.diagnosticsButton, self.useButton] status:@"Ztype 还在启动，稍等片刻再点“再试一次”。"];
}
- (void)presentUnconfirmedState {
    [self stopWaitingForAdd];
    [self cancelAutoQuit];
    self.screen = QTScreenUnconfirmed;
    [self setHeadingSuffix:nil];
    [self showButtons:@[self.diagnosticsButton, self.settingsButton, self.checkButton] status:@"暂时无法确认 Ztype 的状态。"];
}
- (void)presentCurrentScreen {
    switch (self.screen) {
        case QTScreenSuccess: [self presentSuccessState]; break;
        case QTScreenAdding: [self presentAddStepsState]; break;
        case QTScreenNotListed: [self presentNotListedState]; break;
        case QTScreenUnconfirmed: [self presentUnconfirmedState]; break;
        case QTScreenLaunchPending: [self presentLaunchPendingState]; break;
        case QTScreenReady: [self presentActivationState:QTInstallerActivationStateReady]; break;
        case QTScreenInstall: break;
    }
}
// Preview only (--preview, 界面预览): shows each window state without installing,
// launching or touching input sources. Also used by tests/installer_snapshot.m.
- (void)showPreviewState:(NSString *)state {
    if (!self.preview) return;
    [self setWorking:NO];
    // "-reopen": WeChat/QQ (and more) are running and must be reopened (#9).
    self.previewAppsToReopen = [state isEqual:@"adding-reopen"] ? @[@"微信", @"QQ", @"备忘录", @"企业微信", @"钉钉"] :
                               [state hasSuffix:@"-reopen"] ? @[@"微信", @"QQ"] : nil;
    if ([state isEqual:@"update"]) {
        self.installButton.title = @"更新到 0.9.4"; [self fitWindow];
    } else if ([state isEqual:@"installing"]) {
        [self setWorking:YES];
    } else if ([state isEqual:@"install-failed"]) {
        [self showButtons:@[self.diagnosticsButton, self.installButton] status:@"安装未完成，原有数据未改动。"];
    } else if ([state isEqual:@"adding"] || [state isEqual:@"adding-reopen"]) {
        [self presentAddStepsState];
    } else if ([state isEqual:@"not-listed"]) {
        [self presentNotListedState];
    } else if ([state isEqual:@"ready"]) {
        [self presentActivationState:QTInstallerActivationStateReady];
    } else if ([state isEqual:@"starting"] || [state isEqual:@"slow"]) {
        [self presentActivationState:QTInstallerActivationStateReady];
        [self setWorking:YES];
        [self showLaunchWait:[state isEqual:@"slow"] ? 6 : 0];
    } else if ([state isEqual:@"success"] || [state isEqual:@"success-reopen"]) {
        [self presentSuccessState];
    } else if ([state isEqual:@"launch-pending"]) {
        [self presentLaunchPendingState];
    } else if ([state isEqual:@"unconfirmed"]) {
        [self presentUnconfirmedState];
    }
}
- (NSString *)diagnosticHeader {
    return [NSString stringWithFormat:@"Ztype Installer %@ (build %@)\n%@",
        [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"],
        [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleVersion"],
        NSProcessInfo.processInfo.operatingSystemVersionString];
}
- (void)copyDiagnostics:(id)sender {
    if (self.busy || self.preview) return;
    NSPasteboard *board = NSPasteboard.generalPasteboard; [board clearContents];
    [board setString:[NSString stringWithFormat:@"%@\n%@\n%@", [self diagnosticHeader],
        self.session.registrationSummary ?: @"尚未确认安装状态。", self.session.registrationDiagnostics ?: @"尚无输入源诊断。"]
        forType:NSPasteboardTypeString];
    self.diagnosticsButton.title = @"已复制";
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        self.diagnosticsButton.title = @"复制安装诊断";
    });
}
- (BOOL)isLaunchPendingError:(NSError *)error {
    return [error.domain isEqual:@"org.quiettype.installer.system"] && (error.code == 28 || error.code == 31);
}
- (void)showFailure:(NSError *)error {
    [self cancelAutoQuit];
    self.busy = NO; [self setWorking:NO];
    BOOL launchPending = [self isLaunchPendingError:error];
    if (!self.installed) {
        self.installButton.enabled = !self.preview;
        [self showButtons:@[self.diagnosticsButton, self.installButton] status:@"安装未完成，原有数据未改动。"];
    }
    // Plain words only; the diagnostics JSON goes to the copy buttons.
    NSAlert *alert = [NSAlert new]; alert.alertStyle = NSAlertStyleWarning;
    alert.messageText = launchPending ? @"Ztype 已装好，但还没启动完" :
        self.installed ? @"暂时无法确认输入法状态" : @"暂时无法完成安装";
    alert.informativeText = launchPending ?
        @"第一次打开时系统要做安全检查，可能比较慢。稍等片刻后点“再试一次”；如果仍不行，点“复制错误信息”发给我们。" :
        (error.localizedDescription ?: @"请稍后重试。");
    [alert addButtonWithTitle:@"知道了"];
    [alert addButtonWithTitle:@"复制错误信息"];
    NSString *diagnostics = error.userInfo[QTDiagnosticsTextKey];
    [alert beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse response) {
        if (response == NSAlertSecondButtonReturn) {
            NSPasteboard *board = NSPasteboard.generalPasteboard;
            [board clearContents];
            [board setString:[NSString stringWithFormat:@"%@\n%@ (%ld)\n%@%@%@", [self diagnosticHeader], error.domain, (long)error.code,
                error.localizedDescription, diagnostics ? @"\n" : @"", diagnostics ?: @""] forType:NSPasteboardTypeString];
        }
    }];
}
- (void)install:(id)sender {
    if (self.busy || self.preview) return;
#if !defined(__arm64__)
    [self showFailure:InstallError(@"这个安装包适用于 M 系列 Mac。请使用适合这台电脑的版本。")]; return;
#endif
    [self stopWaitingForAdd];
    [self cancelAutoQuit];
    self.busy = YES;
    [self showButtons:@[self.installButton] status:nil];
    [self setWorking:YES];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0), ^{
        NSError *error = nil; NSFileManager *fm = NSFileManager.defaultManager;
        NSURL *payload = [NSBundle.mainBundle URLForResource:@"ZtypePayload" withExtension:@"zip"];
        NSURL *manifestURL = [NSBundle.mainBundle URLForResource:@"PayloadManifest" withExtension:@"plist"];
        NSDictionary *manifest = [NSDictionary dictionaryWithContentsOfURL:manifestURL];
        NSURL *temporary = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:
            [@"Ztype-install-" stringByAppendingString:NSUUID.UUID.UUIDString]] isDirectory:YES];
        NSDictionary *result = nil; __block BOOL paused = NO;
        @try {
            if (!payload || ![SHA256(payload,&error) isEqual:manifest[@"SHA256"]]) {
                error = error ?: InstallError(@"安装包校验失败，请重新下载完整的 Ztype DMG。");
            } else if (![fm createDirectoryAtURL:temporary withIntermediateDirectories:NO attributes:@{NSFilePosixPermissions:@0700} error:&error]) {
                // Preserve the actual filesystem error.
            } else {
                NSTask *extract = [NSTask new]; extract.executableURL = [NSURL fileURLWithPath:@"/usr/bin/ditto"];
                extract.arguments = @[@"-x",@"-k",payload.path,temporary.path];
                NSPipe *messages = [NSPipe pipe]; extract.standardError = messages;
                if ([extract launchAndReturnError:&error]) {
                    NSData *output = [messages.fileHandleForReading readDataToEndOfFile]; [extract waitUntilExit];
                    if (extract.terminationStatus != 0)
                        error = InstallError([NSString stringWithFormat:@"无法解开安装包，请重新下载。\n%@",
                            [[NSString alloc] initWithData:output encoding:NSUTF8StringEncoding] ?: @""]);
                }
                if (!error) {
                    NSURL *library = [fm URLForDirectory:NSLibraryDirectory inDomain:NSUserDomainMask
                                     appropriateForURL:nil create:YES error:&error];
                    QTInstallTransaction *transaction = library ? [[QTInstallTransaction alloc]
                        initWithLibraryURL:library payloadURL:[temporary URLByAppendingPathComponent:@"Ztype.app"]
                        validator:^BOOL(NSURL *app, NSError **failure) { return QTValidateSignedPayload(app,failure); }] : nil;
                    if (library) result = [transaction installBeforeReplacing:^BOOL(NSError **failure) {
                        __block BOOL ok; __block NSError *problem = nil;
                        dispatch_sync(dispatch_get_main_queue(), ^{
                            ok = [self.session pauseExistingInputMethod:&problem]; paused = ok;
                        });
                        if (failure) *failure = problem; return ok;
                    } verifyInstalled:^BOOL(NSURL *installed, NSError **failure) {
                        // #34: lsregister -u for stale copies runs here, on
                        // this background thread, concurrently and time-boxed.
                        [self.session retireStaleCopiesForApplication:installed];
                        __block BOOL ok; __block NSError *problem = nil;
                        dispatch_sync(dispatch_get_main_queue(), ^{
                            ok = [self.session registerAndEnableApplication:installed error:&problem];
                        });
                        if (failure) *failure = problem; return ok;
                    } error:&error];
                }
            }
        } @catch (NSException *exception) {
            error = InstallError([NSString stringWithFormat:@"安装未完成：%@",exception.reason ?: @"未知错误"]);
        } @finally {
            if ([fm fileExistsAtPath:temporary.path]) [fm removeItemAtURL:temporary error:NULL];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!result) {
                if (paused) [self.session restorePreviousState];
                NSError *displayError = error;
                if ([self.session.registrationSummary containsString:@"需要手动恢复"]) {
                    NSMutableDictionary *details = [error.userInfo mutableCopy] ?: [NSMutableDictionary new];
                    details[NSLocalizedDescriptionKey] = [NSString stringWithFormat:@"%@\n\n%@",
                        error.localizedDescription ?: @"安装未完成。", self.session.registrationSummary];
                    displayError = [NSError errorWithDomain:error.domain ?: @"Ztype.Installer" code:error ? error.code : 1 userInfo:details];
                }
                [self showFailure:displayError ?: InstallError(@"安装未完成，请重新打开安装器后重试。")]; return;
            }
            self.installed = YES;
            // The new version is committed; old versions are not kept (#15).
            QTDeleteOldVersions([NSURL fileURLWithPath:[NSHomeDirectory() stringByAppendingPathComponent:@"Library"] isDirectory:YES]);
            // No administrator prompt (#34, user 11-02): sandboxed apps are
            // handled by clearing their own caches in the step below.
            self.busy = NO; [self setWorking:NO];
            [self continueAfterRegistrationReopened:NO];
        });
    });
}
- (void)check:(id)sender {
    if (self.busy || self.preview || !self.installed) return;
    self.busy = YES;
    [self setWorking:YES];
    NSError *error = nil;
    BOOL confirmed = [self.session refreshInstalledInputMethod:&error];
    self.busy = NO; [self setWorking:NO];
    if (confirmed) {
        [self presentActivationState:self.session.activationState];
    } else {
        [self presentUnconfirmedState];
        [self showFailure:error ?: InstallError(@"无法确认已安装应用的身份。请重新打开安装器检查。")];
    }
}
// ---- #34: noticing that the user added Ztype -------------------------------
- (void)startWaitingForAdd {
    if (self.preview) return;
    [self.addedTimer invalidate];
    self.addedNotReadyChecks = 0;
    self.addedTimer = [NSTimer scheduledTimerWithTimeInterval:3 target:self selector:@selector(addedTimerFired:)
                                                     userInfo:nil repeats:YES];
}
- (void)stopWaitingForAdd {
    [self.addedTimer invalidate];
    self.addedTimer = nil;
}
- (void)addedTimerFired:(NSTimer *)timer { [self checkAddedQuickly]; }
// Read-only and light: no signature check, no waiting on the main thread.
// The full check (signature, launch, switch) runs once, in begin-use.
- (void)checkAddedQuickly {
    if (!self.addedTimer || self.screen != QTScreenAdding || self.busy || self.preview || self.window.attachedSheet) return;
    QTAddedCheck result = [self.session checkAddedQuickly];
    if (result == QTAddedCheckAddedNotReady) self.addedNotReadyChecks++;
    // Preferences may record the addition a moment before TIS reports both
    // rows; give TIS three checks, then let begin-use decide once. After
    // that only a Ready TIS read triggers the (heavier) full check again.
    BOOL fallback = result == QTAddedCheckAddedNotReady && self.addedNotReadyChecks >= 3 && !self.addedFallbackSpent;
    if (fallback) self.addedFallbackSpent = YES;
    if (result == QTAddedCheckReady || fallback) {
        [self stopWaitingForAdd];
        [self beginUseAfterAdd:YES];
    }
}
- (void)windowDidBecomeKey:(NSNotification *)notification { [self checkAddedQuickly]; }
- (void)windowDidResignKey:(NSNotification *)notification { [self checkAddedQuickly]; }
- (void)applicationDidBecomeActive:(NSNotification *)notification {
    if (self.screen == QTScreenAdding) { [self checkAddedQuickly]; return; }
    if (self.installed && !self.busy && !self.preview && !self.window.attachedSheet && self.screen != QTScreenNotListed &&
        self.screen != QTScreenSuccess)
        [self check:nil];
}
- (void)prepareReinstall:(id)sender {
    if (self.busy || self.preview) return;
    [self stopWaitingForAdd];
    [self cancelAutoQuit];
    self.session = [QTInstallerSession new]; self.installed = NO; self.usingInstalled = NO;
    self.screen = QTScreenInstall; self.addedFallbackSpent = NO;
    [self setHeadingSuffix:nil];
    self.installButton.title = @"重新安装"; self.installButton.enabled = YES;
    [self showButtons:@[self.installButton] status:nil];
}
- (void)settings:(id)sender { if (!self.busy && !self.preview) [self.session openKeyboardSettings]; }
- (void)showLaunchWait:(NSTimeInterval)elapsed {
    // Silent unless the first launch is slow (#29).
    NSString *text = elapsed >= 5 ? @"第一次启动较慢，请稍候…" : @"";
    if ([self.status.stringValue isEqual:text] && self.status.hidden == !text.length) return;
    self.status.stringValue = text;
    self.status.hidden = !text.length;
    [self fitWindow];
}
- (void)use:(id)sender { [self beginUseAfterAdd:NO]; }
- (void)beginUseAfterAdd:(BOOL)afterAdd {
    if (self.busy || self.preview || !self.installed) return;
    [self stopWaitingForAdd];
    NSError *error = nil;
    self.busy = YES;
    [self setWorking:YES];
    __weak typeof(self) weakSelf = self;
    self.session.launchWaitHandler = ^(NSTimeInterval elapsed) { [weakSelf showLaunchWait:elapsed]; };
    BOOL selected = NO;
    @try {
        selected = [self.session selectInstalledInputMethod:&error];
    } @finally {
        self.session.launchWaitHandler = nil;
        self.busy = NO; [self setWorking:NO];
    }
    if (!selected) {
        self.usingInstalled = NO;
        // The poll saw the addition before TIS completed it: keep showing
        // the steps and keep watching, without an alert.
        if (afterAdd && [error.domain isEqual:@"org.quiettype.installer.system"] && error.code == 17 &&
            self.session.activationState == QTInstallerActivationStatePending) {
            [self presentActivationState:QTInstallerActivationStatePending];
            return;
        }
        if ([self isLaunchPendingError:error]) [self presentLaunchPendingState];
        else [self presentUnconfirmedState];
        [self showFailure:error ?: InstallError(@"系统没有确认切换到 Ztype。")];
    } else {
        self.usingInstalled = YES;
        [self presentSuccessState];
    }
}
- (void)finish:(id)sender { [self quit]; }
- (BOOL)windowShouldClose:(NSWindow *)sender { return !self.busy; }
- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)sender {
    return self.busy ? NSTerminateCancel : NSTerminateNow;
}
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender { return YES; }
@end

int main(int argc,const char *argv[]) {
    @autoreleasepool {
        NSApplication *application = NSApplication.sharedApplication;
        InstallerDelegate *delegate = [InstallerDelegate new]; application.delegate = delegate;
        [application run];
    }
    return 0;
}
