// #31: settings "关于 Ztype" rows and input-menu name match Info.plist, the
// librime runtime and the generated versions.json. Disposable bundles only;
// never touches the installed input method or real preferences.
#import <Cocoa/Cocoa.h>
#import "../src/QTPreferencesWindow.h"
#import "../src/QTVersionInfo.h"

static int failures = 0;
static void Check(BOOL condition, NSString *message) {
    if (!condition) { failures++; fprintf(stderr, "FAIL: %s\n", message.UTF8String); }
}
static void Equal(NSString *actual, NSString *expected, NSString *message) {
    Check([actual isEqualToString:expected], [NSString stringWithFormat:@"%@: got「%@」expected「%@」", message, actual, expected]);
}
static id JSON(NSString *path) {
    return [NSJSONSerialization JSONObjectWithData:[NSData dataWithContentsOfFile:path] options:0 error:NULL];
}
// A minimal bundle: the built Info.plist plus an optional manifest.
static NSBundle *FakeBundle(NSString *root, NSString *name, NSString *infoPlist, NSDictionary *manifest) {
    NSString *contents = [[root stringByAppendingPathComponent:name] stringByAppendingPathComponent:@"Contents"];
    NSString *resources = [contents stringByAppendingPathComponent:@"Resources"];
    [NSFileManager.defaultManager createDirectoryAtPath:resources withIntermediateDirectories:YES attributes:nil error:NULL];
    [NSFileManager.defaultManager copyItemAtPath:infoPlist toPath:[contents stringByAppendingPathComponent:@"Info.plist"] error:NULL];
    if (manifest) [[NSJSONSerialization dataWithJSONObject:manifest options:0 error:NULL]
        writeToFile:[resources stringByAppendingPathComponent:@"versions.json"] atomically:YES];
    return [NSBundle bundleWithPath:[root stringByAppendingPathComponent:name]];
}
static NSArray<NSView *> *AllSubviews(NSView *view) {
    NSMutableArray *views = [NSMutableArray array];
    for (NSView *child in view.subviews) { [views addObject:child]; [views addObjectsFromArray:AllSubviews(child)]; }
    return views;
}

int main(int argc, const char **argv) { @autoreleasepool {
    if (argc != 4) { fprintf(stderr, "usage: version-info-test BUILT_APP ENGINE_DIR TEMP_DIR\n"); return 2; }
    NSString *appPath = @(argv[1]), *engine = @(argv[2]), *root = @(argv[3]);
    NSBundle *app = [NSBundle bundleWithPath:appPath];
    NSDictionary *info = app.infoDictionary;
    NSDictionary *downloads = JSON([engine stringByAppendingPathComponent:@"downloads.lock.json"]);
    NSDictionary *sentence = JSON([engine stringByAppendingPathComponent:@"sentence-model.lock.json"]);
    NSString *lockLibrime = downloads[@"librime_version"];
    NSString *lockCommit = [downloads[@"dictionary_commit"] substringToIndex:8];
    NSString *lockSha = [sentence[@"model"][@"sha256"] substringToIndex:8];
    NSString *runtime = QTVersionRuntimeEngine();

    // 1. Built app: three rows equal Info.plist, runtime librime and the locks.
    NSArray *lines = [QTPreferencesWindow versionLinesForBundle:app engineVersion:runtime];
    Check(lines.count == 4, @"four version rows");
    NSString *appLine = [NSString stringWithFormat:@"Ztype %@（build %@）", info[@"CFBundleShortVersionString"], info[@"CFBundleVersion"]];
    Equal(lines[0], appLine, @"输入法版本 = Info.plist");
    Equal(runtime, lockLibrime, @"runtime librime = downloads.lock.json librime_version");
    Equal(lines[1], [NSString stringWithFormat:@"librime %@（致谢：RIME 中州韵输入法引擎）", lockLibrime], @"引擎版本 with thanks");
    Check([lines[2] containsString:lockCommit] && [lines[2] containsString:lockSha], [NSString stringWithFormat:@"词库版本 has %@ and %@: %@", lockCommit, lockSha, lines[2]]);
    Equal(lines[2], [NSString stringWithFormat:@"雾凇拼音 rime-ice %@ · 整句模型 万象 %@ %@", lockCommit, sentence[@"model"][@"release"], lockSha], @"词库版本 text");
    // #40: domain dictionaries row carries the CC BY-SA attribution.
    NSDictionary *domain = JSON([engine stringByAppendingPathComponent:@"domain-lexicon.lock.json"]);
    Equal(lines[3], [NSString stringWithFormat:@"维基百科 zhwiki-20261018 · 医保目录 2025 · %@（CC BY-SA 4.0；致谢：维基百科编者、fcitx5-pinyin-zhwiki、THUOCL）",
        [domain[@"outputs"][0][@"sha256"] substringToIndex:8]], @"专业词库 text with attribution");
    Check(!QTVersionIsTestBuild(QTVersionManifest(app)), @"build/Ztype.app carries no test marker");
    Equal(QTVersionMenuName(app, QTVersionManifest(app)), [@"Ztype " stringByAppendingString:info[@"CFBundleShortVersionString"]], @"menu name");
    NSString *report = QTVersionReport(app, QTVersionManifest(app), runtime);
    Check([report containsString:@"引擎版本：librime "] && [report containsString:@"（致谢：RIME 中州韵输入法引擎）"], @"copied report thanks the engine");
    Check([report containsString:downloads[@"dictionary_commit"]] && [report containsString:sentence[@"model"][@"sha256"]], @"copied report has full commit and sha");

    // 2. Engine row falls back to the manifest when the runtime gives nothing.
    Equal([QTPreferencesWindow versionLinesForBundle:app engineVersion:nil][1], [NSString stringWithFormat:@"librime %@（致谢：RIME 中州韵输入法引擎）", lockLibrime], @"engine fallback to manifest");

    // 3. Test package marker.
    NSString *plist = [appPath stringByAppendingPathComponent:@"Contents/Info.plist"];
    NSMutableDictionary *marked = [QTVersionManifest(app) mutableCopy]; marked[@"channel"] = @"test";
    NSBundle *testBundle = FakeBundle(root, @"Test.app", plist, marked);
    Equal([QTPreferencesWindow versionLinesForBundle:testBundle engineVersion:runtime][0], [appLine stringByAppendingString:@" 测试版"], @"test package row");
    Equal(QTVersionMenuName(testBundle, QTVersionManifest(testBundle)), [NSString stringWithFormat:@"Ztype %@ 测试版", info[@"CFBundleShortVersionString"]], @"test package menu");

    // 4. Missing manifest: no crash, honest "未知".
    NSBundle *bare = FakeBundle(root, @"Bare.app", plist, nil);
    NSArray *bareLines = [QTPreferencesWindow versionLinesForBundle:bare engineVersion:nil];
    Equal(bareLines[0], appLine, @"no manifest: app row still from Info.plist");
    Equal(bareLines[1], @"未知（致谢：RIME 中州韵输入法引擎）", @"no manifest, no runtime: engine unknown");
    Equal(bareLines[2], @"未知", @"no manifest: dictionary unknown");
    Equal([QTPreferencesWindow versionLinesForBundle:bare engineVersion:runtime][1], [NSString stringWithFormat:@"librime %@（致谢：RIME 中州韵输入法引擎）", runtime], @"no manifest: runtime engine");

    // 5. The real settings window has the section, three selectable read-only rows and the copy button.
    [NSApplication sharedApplication];
    NSString *prefsDir = [root stringByAppendingPathComponent:@"preferences"];
    QTPreferences *preferences = [[QTPreferences alloc] initWithDirectory:prefsDir error:NULL];
    QTPreferencesWindow *settings = [[QTPreferencesWindow alloc] initWithPreferences:preferences enabledFeatures:[NSSet setWithArray:preferences.snapshot.allKeys]];
    // #80：版本信息在「关于」页，页标题「关于 Ztype」切到这一页才显示。
    [settings selectPaneWithIdentifier:QTPreferencesPaneAbout];
    NSArray *views = AllSubviews(settings.window.contentView);
    NSArray *expected = [QTPreferencesWindow versionLinesForBundle:NSBundle.mainBundle engineVersion:runtime];
    BOOL section = NO, button = NO; NSMutableSet *titles = [NSMutableSet set];
    for (NSView *view in views) {
        if ([view isKindOfClass:NSButton.class] && [((NSButton *)view).title isEqualToString:@"拷贝版本信息"]) button = YES;
        if (![view isKindOfClass:NSTextField.class]) continue;
        NSTextField *field = (NSTextField *)view;
        if ([field.stringValue isEqualToString:@"关于 Ztype"]) section = YES;
        if ([@[@"输入法版本", @"引擎版本", @"词库版本", @"专业词库"] containsObject:field.stringValue]) [titles addObject:field.stringValue];
        if ([field.identifier hasPrefix:@"version."]) {
            NSInteger index = [[field.identifier substringFromIndex:8] integerValue];
            Equal(field.stringValue, expected[index], @"window row text");
            Check(field.selectable && !field.editable && !field.bezeled, @"version row selectable, read-only, borderless");
            [titles addObject:field.identifier];
        }
    }
    Check(section && button && titles.count == 8, [NSString stringWithFormat:@"section %d button %d rows %lu", section, button, (unsigned long)titles.count]);
    [settings close];
    if (failures) { fprintf(stderr, "version info test: %d failure(s)\n", failures); return 1; }
    printf("version info test passed\n");
} return 0; }
