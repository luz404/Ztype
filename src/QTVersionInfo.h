// Version lines shown in settings and the input menu (#31).
// Header-only so every test target that compiles QTInputController.m gets it
// without new link inputs. No version number is written here: the app version
// comes from Info.plist, librime from its runtime API, and the dictionary and
// sentence model from Resources/versions.json (scripts/generate_versions.py).
#import <Foundation/Foundation.h>
#import "rime_api.h"

NS_ASSUME_NONNULL_BEGIN

static NSString *const QTVersionUnknown = @"未知";

NS_INLINE NSDictionary *QTVersionManifest(NSBundle *bundle) {
    NSString *path = [bundle pathForResource:@"versions" ofType:@"json"];
    NSData *data = path ? [NSData dataWithContentsOfFile:path] : nil;
    id manifest = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
    return [manifest isKindOfClass:NSDictionary.class] ? manifest : @{};
}

NS_INLINE NSString *_Nullable QTVersionString(NSDictionary *manifest, NSString *section, NSString *key) {
    id group = manifest[section];
    id value = [group isKindOfClass:NSDictionary.class] ? group[key] : nil;
    return [value isKindOfClass:NSString.class] && [value length] ? value : nil;
}

NS_INLINE NSString *QTVersionShort(NSString *_Nullable value) {
    return value.length ? [value substringToIndex:MIN((NSUInteger)8, value.length)] : QTVersionUnknown;
}

NS_INLINE BOOL QTVersionIsTestBuild(NSDictionary *manifest) {
    return [manifest[@"channel"] isEqual:@"test"];
}

NS_INLINE NSString *_Nullable QTVersionRuntimeEngine(void) {
    RimeApi *api = rime_get_api();
    if (!api || !RIME_API_AVAILABLE(api, get_version)) return nil;
    const char *version = api->get_version();
    return version && *version ? @(version) : nil;
}

// "Ztype <版本>（build <build>）", plus "测试版" for test-package.sh output.
NS_INLINE NSString *QTVersionAppLine(NSBundle *bundle, NSDictionary *manifest) {
    NSString *version = [bundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
    NSString *build = [bundle objectForInfoDictionaryKey:@"CFBundleVersion"];
    if (![version isKindOfClass:NSString.class] || !version.length) return QTVersionUnknown;
    NSMutableString *line = [NSMutableString stringWithFormat:@"Ztype %@", version];
    if ([build isKindOfClass:NSString.class] && build.length) [line appendFormat:@"（build %@）", build];
    if (QTVersionIsTestBuild(manifest)) [line appendString:@" 测试版"];
    return line;
}

// User asked (10-18) to thank the open-source engine on this row. Official
// name as on rime.im ("RIME | 中州韻輸入法引擎"), shown in Simplified Chinese per the user (2026-10-18); librime-LICENSE: RIME Developers.
static NSString *const QTVersionEngineThanks = @"（致谢：RIME 中州韵输入法引擎）";

NS_INLINE NSString *QTVersionEngineLine(NSString *_Nullable runtimeVersion, NSDictionary *manifest) {
    NSString *version = runtimeVersion.length ? runtimeVersion : QTVersionString(manifest, @"engine", @"version");
    return [(version ? [@"librime " stringByAppendingString:version] : QTVersionUnknown) stringByAppendingString:QTVersionEngineThanks];
}

NS_INLINE NSString *QTVersionDictionaryName(NSString *_Nullable provider) {
    if ([provider isEqualToString:@"iDvel/rime-ice"]) return @"雾凇拼音 rime-ice";
    return provider.length ? provider.lastPathComponent : @"词库";
}

NS_INLINE NSString *QTVersionModelName(NSString *_Nullable repo) {
    if ([repo isEqualToString:@"amzxyz/RIME-LMDG"]) return @"万象";
    return repo.length ? repo.lastPathComponent : @"";
}

// "雾凇拼音 rime-ice <提交前 8 位> · 整句模型 万象 <release> <sha 前 8 位>"
NS_INLINE NSString *QTVersionLexiconLine(NSDictionary *manifest) {
    NSString *provider = QTVersionString(manifest, @"dictionary", @"provider");
    NSString *commit = QTVersionString(manifest, @"dictionary", @"commit");
    NSString *sha = QTVersionString(manifest, @"sentence_model", @"sha256");
    if (!commit && !sha) return QTVersionUnknown;
    NSMutableArray *model = [NSMutableArray arrayWithObject:@"整句模型"];
    NSString *modelName = QTVersionModelName(QTVersionString(manifest, @"sentence_model", @"repo"));
    if (modelName.length) [model addObject:modelName];
    NSString *release = QTVersionString(manifest, @"sentence_model", @"release");
    if (release) [model addObject:release];
    [model addObject:QTVersionShort(sha)];
    return [NSString stringWithFormat:@"%@ %@ · %@", QTVersionDictionaryName(provider), QTVersionShort(commit),
        [model componentsJoinedByString:@" "]];
}

// #40: zhwiki-derived domain dictionaries are CC BY-SA 4.0 and need attribution.
static NSString *const QTVersionDomainThanks = @"（CC BY-SA 4.0；致谢：维基百科编者、fcitx5-pinyin-zhwiki、THUOCL）";

// "维基百科 zhwiki-<日期> · 医保目录 2025 · <sha 前 8 位>（CC BY-SA 4.0；致谢：…）"
NS_INLINE NSString *QTVersionDomainLexiconLine(NSDictionary *manifest) {
    NSString *source = QTVersionString(manifest, @"domain_lexicon", @"source");
    if (!source) return [QTVersionUnknown stringByAppendingString:QTVersionDomainThanks];
    return [NSString stringWithFormat:@"维基百科 %@ · 医保目录 2025 · %@%@", source,
        QTVersionShort(QTVersionString(manifest, @"domain_lexicon", @"sha256")), QTVersionDomainThanks];
}

// Input menu: "Ztype <版本>" or "Ztype <版本> 测试版"; plain "Ztype" when unknown.
NS_INLINE NSString *QTVersionMenuName(NSBundle *bundle, NSDictionary *manifest) {
    NSString *version = [bundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
    if (![version isKindOfClass:NSString.class] || !version.length) return @"Ztype";
    return [NSString stringWithFormat:@"Ztype %@%@", version, QTVersionIsTestBuild(manifest) ? @" 测试版" : @""];
}

// Full text for "拷贝版本信息": complete commits and digests for bug reports.
NS_INLINE NSString *QTVersionReport(NSBundle *bundle, NSDictionary *manifest, NSString *_Nullable runtimeVersion) {
    NSMutableArray *lines = [NSMutableArray arrayWithObjects:
        [@"输入法版本：" stringByAppendingString:QTVersionAppLine(bundle, manifest)],
        [@"引擎版本：" stringByAppendingString:QTVersionEngineLine(runtimeVersion, manifest)],
        [@"词库版本：" stringByAppendingString:QTVersionLexiconLine(manifest)],
        [@"专业词库：" stringByAppendingString:QTVersionDomainLexiconLine(manifest)], nil];
    NSString *release = QTVersionString(manifest, @"engine", @"release_commit");
    if (release) [lines addObject:[@"librime 发布提交：" stringByAppendingString:release]];
    NSString *commit = QTVersionString(manifest, @"dictionary", @"commit");
    if (commit) [lines addObject:[NSString stringWithFormat:@"词库提交：%@ %@", QTVersionString(manifest, @"dictionary", @"provider") ?: @"", commit]];
    NSString *sha = QTVersionString(manifest, @"sentence_model", @"sha256");
    if (sha) [lines addObject:[NSString stringWithFormat:@"整句模型：%@ %@ sha256 %@", QTVersionString(manifest, @"sentence_model", @"repo") ?: @"",
        QTVersionString(manifest, @"sentence_model", @"name") ?: @"", sha]];
    id plugins = manifest[@"plugins"];
    if ([plugins isKindOfClass:NSDictionary.class])
        for (NSString *name in [[plugins allKeys] sortedArrayUsingSelector:@selector(compare:)])
            [lines addObject:[NSString stringWithFormat:@"插件：%@ %@", name, [plugins[name] description]]];
    return [[lines componentsJoinedByString:@"\n"] stringByAppendingString:@"\n"];
}

NS_ASSUME_NONNULL_END
