#import <Foundation/Foundation.h>
#import "../installer/QTInstallTransaction.h"
#import "../installer/QTInstallerSystem.h"

static int failures = 0;
#define CHECK(condition, message) do { if (!(condition)) { failures++; fprintf(stderr, "FAIL: %s\n", message); } \
    else printf("ok: %s\n", message); } while (0)

static NSFileManager *fm;

static NSURL *MakeBundle(NSURL *url, NSString *bundleID, NSString *version, NSString *build) {
    NSURL *macOS = [url URLByAppendingPathComponent:@"Contents/MacOS" isDirectory:YES];
    [fm createDirectoryAtURL:macOS withIntermediateDirectories:YES attributes:nil error:NULL];
    [@{@"CFBundleIdentifier": bundleID, @"CFBundleExecutable": @"QuietType",
       @"CFBundleShortVersionString": version, @"CFBundleVersion": build}
        writeToURL:[url URLByAppendingPathComponent:@"Contents/Info.plist"] atomically:YES];
    NSURL *executable = [macOS URLByAppendingPathComponent:@"QuietType"];
    [@"#!/bin/sh\n" writeToURL:executable atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    [fm setAttributes:@{NSFilePosixPermissions: @0755} ofItemAtPath:executable.path error:NULL];
    return url;
}

static NSURL *FreshRoot(void) {
    // The transaction rejects /private/var style temp paths (non-canonical), so
    // fixtures live under the canonical work directory passed by the runner.
    NSString *base = NSProcessInfo.processInfo.environment[@"QT_INSTALLER_TEST_DIR"];
    NSURL *root = [NSURL fileURLWithPath:[base stringByAppendingPathComponent:NSUUID.UUID.UUIDString] isDirectory:YES];
    [fm createDirectoryAtURL:[root URLByAppendingPathComponent:@"Library/Input Methods"] withIntermediateDirectories:YES
                  attributes:nil error:NULL];
    return root;
}

static NSArray<NSString *> *AppsUnder(NSURL *directory) {
    NSMutableArray *apps = [NSMutableArray array];
    for (NSURL *item in [fm enumeratorAtURL:directory includingPropertiesForKeys:nil options:0 errorHandler:nil])
        if ([item.pathExtension isEqual:@"app"]) [apps addObject:item.lastPathComponent];
    return apps;
}

static NSDictionary *InstallWith(NSURL *root, BOOL (^registration)(NSURL *app), NSError **error) {
    NSURL *library = [root URLByAppendingPathComponent:@"Library" isDirectory:YES];
    NSURL *payload = MakeBundle([root URLByAppendingPathComponent:@"payload/Ztype.app"], @"org.quiettype.inputmethod.QuietType", @"0.8.2", @"11");
    QTInstallTransaction *transaction = [[QTInstallTransaction alloc] initWithLibraryURL:library payloadURL:payload
        validator:^BOOL(NSURL *app, NSError **failure) { return YES; }];
    return [transaction installBeforeReplacing:^BOOL(NSError **failure) { return YES; }
                               verifyInstalled:^BOOL(NSURL *app, NSError **failure) {
        BOOL ok = registration(app);
        if (!ok && failure) *failure = [NSError errorWithDomain:@"test" code:1 userInfo:nil];
        return ok;
    } error:error];
}

static NSDictionary *Install(NSURL *root, BOOL registrationSucceeds, NSError **error) {
    return InstallWith(root, ^BOOL(NSURL *app) { return registrationSucceeds; }, error);
}

int main(void) {
    @autoreleasepool {
        fm = NSFileManager.defaultManager;
        NSString *ourID = @"org.quiettype.inputmethod.QuietType";

        // Upgrade from the legacy name: the backup must not stay a launchable bundle.
        NSURL *root = FreshRoot();
        NSURL *inputMethods = [root URLByAppendingPathComponent:@"Library/Input Methods" isDirectory:YES];
        NSURL *backups = [root URLByAppendingPathComponent:@"Library/Application Support/QuietType/App Backups" isDirectory:YES];
        MakeBundle([inputMethods URLByAppendingPathComponent:@"QuietType.app"], ourID, @"0.8.1", @"9");
        NSError *error = nil;
        NSDictionary *result = Install(root, YES, &error);
        if (!result) fprintf(stderr, "upgrade error: %s\n", error.description.UTF8String);
        CHECK(result != nil, "upgrade from QuietType.app succeeds");
        CHECK([fm fileExistsAtPath:[inputMethods URLByAppendingPathComponent:@"Ztype.app"].path], "Ztype.app installed");
        CHECK(![fm fileExistsAtPath:[inputMethods URLByAppendingPathComponent:@"QuietType.app"].path], "QuietType.app moved out");
        CHECK(![fm fileExistsAtPath:backups.path] || [[fm subpathsOfDirectoryAtPath:backups.path error:NULL] count] == 0,
              "no old version is kept after a successful install");
        CHECK([result[@"backupURLs"] count] == 0, "no backup is reported");
        CHECK([result[@"version"] isEqual:@"0.8.2"] && [result[@"build"] isEqual:@"11"], "version is read from the installed app");

        // Failed registration rolls the backup back to its launchable name.
        root = FreshRoot();
        inputMethods = [root URLByAppendingPathComponent:@"Library/Input Methods" isDirectory:YES];
        backups = [root URLByAppendingPathComponent:@"Library/Application Support/QuietType/App Backups" isDirectory:YES];
        MakeBundle([inputMethods URLByAppendingPathComponent:@"QuietType.app"], ourID, @"0.8.1", @"9");
        error = nil;
        CHECK(Install(root, NO, &error) == nil, "failed registration reports failure");
        CHECK([fm fileExistsAtPath:[inputMethods URLByAppendingPathComponent:@"QuietType.app/Contents/Info.plist"].path],
              "rollback restores QuietType.app");
        CHECK(![fm fileExistsAtPath:[inputMethods URLByAppendingPathComponent:@"Ztype.app"].path], "rollback removes Ztype.app");
        CHECK(AppsUnder(backups).count == 0 && [[fm contentsOfDirectoryAtPath:backups.path error:NULL] count] == 0,
              "rollback leaves no backup behind");

        // Retiring stale copies left by earlier installers and unzipped test packages.
        root = FreshRoot();
        NSURL *library = [root URLByAppendingPathComponent:@"Library" isDirectory:YES];
        inputMethods = [library URLByAppendingPathComponent:@"Input Methods" isDirectory:YES];
        backups = [library URLByAppendingPathComponent:@"Application Support/QuietType/App Backups" isDirectory:YES];
        NSURL *installed = MakeBundle([inputMethods URLByAppendingPathComponent:@"Ztype.app"], ourID, @"0.8.2", @"11");
        NSURL *flat = MakeBundle([backups URLByAppendingPathComponent:@"QuietType-0.8.0-20261014.app"], ourID, @"0.8.0", @"8");
        NSURL *renamed = MakeBundle([backups URLByAppendingPathComponent:@"Ztype-reinstall-Y/Ztype.app.backup"], ourID, @"0.8.2", @"11");
        [@"{}" writeToURL:[library URLByAppendingPathComponent:@"Application Support/QuietType/preferences.json"] atomically:YES
                 encoding:NSUTF8StringEncoding error:NULL];
        NSURL *nested = MakeBundle([backups URLByAppendingPathComponent:@"Ztype-reinstall-X/QuietType.app"], ourID, @"0.8.1", @"9");
        NSURL *foreign = MakeBundle([backups URLByAppendingPathComponent:@"Other.app"], @"com.example.other", @"1.0", @"1");
        NSURL *downloads = MakeBundle([root URLByAppendingPathComponent:@"Downloads/Ztype-test/Ztype.app"], ourID, @"0.8.2", @"11");
        NSMutableArray<NSString *> *unregistered = [NSMutableArray array];
        BOOL timedOut = YES;
        NSArray *retired = QTRetireStaleCopies(library, installed, @[installed, downloads], 10, &timedOut, ^(NSURL *bundle) {
            @synchronized (unregistered) { [unregistered addObject:bundle.path]; }
        });
        CHECK(!timedOut, "a few copies finish well inside the time limit");
        CHECK(![unregistered containsObject:installed.path], "installed copy stays registered");
        CHECK([unregistered containsObject:downloads.path], "unzipped package copy unregistered");
        CHECK([unregistered containsObject:[inputMethods URLByAppendingPathComponent:@"QuietType.app"].path],
              "legacy QuietType.app path unregistered");
        CHECK([unregistered containsObject:flat.path] && [unregistered containsObject:nested.path], "legacy backups unregistered");
        CHECK(![unregistered containsObject:foreign.path], "unrelated app untouched");
        CHECK([unregistered containsObject:renamed.path], "renamed backups unregistered");
        CHECK([fm fileExistsAtPath:flat.path] && [fm fileExistsAtPath:nested.path] && [fm fileExistsAtPath:renamed.path],
              "retiring never deletes files (it runs inside the install transaction)");

        // After a committed install: old versions and failed staging folders go.
        NSURL *stage = MakeBundle([inputMethods URLByAppendingPathComponent:@".Ztype-stage-OLD/Ztype.app"], ourID, @"0.9.0", @"12");
        NSArray *deleted = QTDeleteOldVersions(library);
        CHECK(![fm fileExistsAtPath:flat.path] && ![fm fileExistsAtPath:nested.path] && ![fm fileExistsAtPath:renamed.path],
              "old-version backups (.app and .app.backup) deleted");
        CHECK(![fm fileExistsAtPath:[backups URLByAppendingPathComponent:@"Ztype-reinstall-X"].path], "emptied backup folders removed");
        CHECK(![fm fileExistsAtPath:stage.URLByDeletingLastPathComponent.path] && [deleted containsObject:stage.URLByDeletingLastPathComponent.path],
              "leftover staging folder from a failed install deleted");
        CHECK([fm fileExistsAtPath:installed.path], "the installed app is kept");
        CHECK([fm fileExistsAtPath:foreign.path], "unrelated app in App Backups kept");
        CHECK([fm fileExistsAtPath:[library URLByAppendingPathComponent:@"Application Support/QuietType/preferences.json"].path],
              "personal settings are never touched");
        CHECK([fm fileExistsAtPath:foreign.path], "unrelated app keeps its name");
        CHECK([fm fileExistsAtPath:downloads.path], "files outside Library are never moved");

        // #23 regression: production retirement runs inside the transaction's
        // registration step, next to this install's own rollback backup.
        root = FreshRoot();
        library = [root URLByAppendingPathComponent:@"Library" isDirectory:YES];
        inputMethods = [library URLByAppendingPathComponent:@"Input Methods" isDirectory:YES];
        backups = [library URLByAppendingPathComponent:@"Application Support/QuietType/App Backups" isDirectory:YES];
        MakeBundle([inputMethods URLByAppendingPathComponent:@"Ztype.app"], ourID, @"0.8.2", @"11");
        MakeBundle([backups URLByAppendingPathComponent:@"Ztype-reinstall-OLD/Ztype.app.backup"], ourID, @"0.8.1", @"9");
        error = nil;
        NSURL *retireLibrary = library;
        result = InstallWith(root, ^BOOL(NSURL *app) {
            QTRetireStaleCopies(retireLibrary, app, @[], 10, NULL, ^(NSURL *bundle) {});
            return YES;
        }, &error);
        if (!result) fprintf(stderr, "upgrade error: %s\n", error.description.UTF8String);
        CHECK(result != nil, "upgrade succeeds with retirement inside registration");
        QTDeleteOldVersions(library);
        CHECK(![fm fileExistsAtPath:backups.path] || [[fm subpathsOfDirectoryAtPath:backups.path error:NULL] count] == 0,
              "after the upgrade no old version remains");
        CHECK([retired containsObject:downloads.path], "retired paths are reported");

        // #34: ~200 registered test copies are retired concurrently, every one
        // exactly once, the installed copy never, and no file is touched.
        root = FreshRoot();
        library = [root URLByAppendingPathComponent:@"Library" isDirectory:YES];
        inputMethods = [library URLByAppendingPathComponent:@"Input Methods" isDirectory:YES];
        installed = MakeBundle([inputMethods URLByAppendingPathComponent:@"Ztype.app"], ourID, @"0.9.4", @"16");
        NSMutableArray<NSURL *> *copies = [NSMutableArray arrayWithObject:installed];
        for (NSUInteger i = 0; i < 200; i++)
            [copies addObject:[root URLByAppendingPathComponent:[NSString stringWithFormat:@"Documents/Codex/run-%03lu/Ztype.app", (unsigned long)i]]];
        NSCountedSet *calls = [NSCountedSet set];
        __block NSUInteger concurrent = 0, peak = 0;
        BOOL manyTimedOut = YES;
        NSDate *started = [NSDate date];
        NSArray *many = QTRetireStaleCopies(library, installed, copies, 10, &manyTimedOut, ^(NSURL *bundle) {
            @synchronized (calls) { [calls addObject:bundle.path]; concurrent++; peak = MAX(peak, concurrent); }
            usleep(5000);
            @synchronized (calls) { concurrent--; }
        });
        NSTimeInterval elapsed = -started.timeIntervalSinceNow;
        CHECK(many.count == 201 && !manyTimedOut, "200 stale copies (plus the legacy QuietType.app path) are all retired inside the limit");
        BOOL once = YES;
        for (NSString *path in calls) if ([calls countForObject:path] != 1) once = NO;
        CHECK(calls.count == 201 && once && ![calls containsObject:installed.path], "each stale copy unregistered once, installed copy never");
        CHECK(peak > 1 && peak <= 8, "unregistering runs concurrently with at most 8 workers");
        CHECK(elapsed < 200 * 0.005, "concurrent retirement is faster than one-by-one");
        CHECK([fm fileExistsAtPath:installed.path], "installed copy kept during bulk retirement");

        // Time limit: slow lsregister calls never hold the caller past it.
        BOOL slowTimedOut = NO;
        __block NSUInteger slowCalls = 0;
        started = [NSDate date];
        NSArray *slow = QTRetireStaleCopies(library, installed, copies, 0.2, &slowTimedOut, ^(NSURL *bundle) {
            @synchronized (calls) { slowCalls++; }
            usleep(150000);
        });
        elapsed = -started.timeIntervalSinceNow;
        CHECK(slow.count == 201 && slowTimedOut, "slow retirement reports the time-limit overrun but still lists every path");
        CHECK(elapsed < 1.0, "caller waits about the time limit, not for every copy");
        usleep(400000);
        NSUInteger settled = 0;
        @synchronized (calls) { settled = slowCalls; }
        CHECK(settled < 40, "after the limit workers stop taking new copies");

        // #9 reopen note: at most three names, then "等 N 个应用".
        CHECK(QTReopenAppsText(@[]) == nil, "no running app, no reopen note");
        CHECK([QTReopenAppsText(@[@"微信", @"QQ"]) isEqual:@"微信、QQ 正在运行：退出后重新打开即可使用 Ztype。"],
              "two running apps are both named");
        CHECK([QTReopenAppsText(@[@"微信"]) isEqual:@"微信正在运行：退出后重新打开即可使用 Ztype。"], "one running app");
        CHECK([QTReopenAppsText(@[@"微信", @"QQ", @"备忘录"]) hasPrefix:@"微信、QQ、备忘录正在运行"], "three names are listed in full");
        NSString *manyNames = QTReopenAppsText(@[@"微信", @"QQ", @"备忘录", @"钉钉", @"企业微信"]);
        CHECK([manyNames hasPrefix:@"微信、QQ、备忘录等 5 个应用正在运行："] && ![manyNames containsString:@"钉钉"],
              "more than three: first three plus the total count");

        // #34 #9 (user 11-02): the installer never asks for a password. No
        // privileged path is left in the installer sources at all.
        NSString *sources = [[NSString stringWithUTF8String:__FILE__] stringByDeletingLastPathComponent];
        sources = [[sources stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"installer"];
        NSMutableString *installerText = [NSMutableString string];
        for (NSString *name in @[@"main.m", @"QTInstallerSystem.m", @"QTInstallerSystem.h", @"QTInstallTransaction.m"]) {
            NSString *text = [NSString stringWithContentsOfFile:[sources stringByAppendingPathComponent:name] encoding:NSUTF8StringEncoding error:NULL];
            CHECK(text.length > 0, "installer source readable");
            [installerText appendString:text ?: @""];
        }
        NSArray *forbidden = @[@"osascript", @"Authorization", @"administrator privileges", @"register-system",
                               @"with prompt", @"密码", @"注销", @"重试登记"];
        NSMutableArray *found = [NSMutableArray array];
        for (NSString *word in forbidden) if ([installerText containsString:word]) [found addObject:word];
        if (found.count) fprintf(stderr, "forbidden in installer sources: %s\n", found.description.UTF8String);
        CHECK(found.count == 0, "installer sources contain no osascript / Authorization / password / logout / retry-registration");
        // #46: the installer does not stay open to watch apps quit; the
        // input method cleans their caches (src/QTSandboxCacheWatcher.m).
        CHECK(![installerText containsString:@"NSWorkspaceDidTerminateApplicationNotification"],
              "installer does not listen for apps quitting");
        CHECK([installerText containsString:@"QTScanSandboxCaches"], "installer uses the shared cache cleaner");


        [fm removeItemAtURL:root error:NULL];
    }
    printf(failures ? "installer tests FAILED (%d)\n" : "installer tests passed\n", failures);
    return failures ? 1 : 0;
}
