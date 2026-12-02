#import <Foundation/Foundation.h>
#import "../src/QTPreferences.h"

int main(int argc, const char **argv) {
    @autoreleasepool {
        NSCAssert(argc == 2, @"disposable-directory");
        NSString *directory = @(argv[1]); NSError *error;
        QTPreferences *p = [[QTPreferences alloc] initWithDirectory:directory error:&error];
        NSCAssert(!error && p.shiftToggleEnabled && p.showEnglishGlosses && p.candidateFontSize == 15, @"Fresh defaults");
        // #54：三组新模糊音默认关，老三组默认开；只接受布尔。
        NSCAssert(![p.snapshot[QTPreferenceFuzzyFH] boolValue] && ![p.snapshot[QTPreferenceFuzzyRL] boolValue] &&
                  ![p.snapshot[QTPreferenceFuzzyHuangWang] boolValue] && [p.snapshot[QTPreferenceFuzzyNasals] boolValue], @"New fuzzy groups default off");
        NSCAssert(![p applyValues:@{QTPreferenceFuzzyFH: @1} error:&error], @"Fuzzy f/h must be boolean");
        NSCAssert(![p applyValues:@{QTPreferenceFuzzyHuangWang: @"yes"} error:&error], @"Fuzzy huang/wang must be boolean");
        NSDictionary *phrase = @{@"code": @"dz", @"text": @"本地自定义短语", @"priority": @100};
        NSCAssert(([p applyValues:@{QTPreferenceCandidateFontSize: @22, QTPreferenceShowEnglishGlosses: @NO,
            QTPreferenceCustomPhrases: @[phrase], QTPreferenceEnglishApplicationBundleIDs: @[@"com.apple.Terminal"],
            QTPreferenceAIBaseURL: @"https://example.com/v1", QTPreferenceAIModel: @"test-model"} error:&error]), @"Valid save %@", error);
        NSDictionary *saved = p.snapshot;
        NSData *bytes = [NSData dataWithContentsOfFile:p.filePath];
        NSCAssert(![p applyValues:@{QTPreferenceCandidateFontSize: @100} error:&error] && [p.snapshot isEqual:saved] &&
                  [[NSData dataWithContentsOfFile:p.filePath] isEqual:bytes], @"Invalid update is atomic");
        NSCAssert(![p applyValues:@{QTPreferenceShowEnglishGlosses: @1} error:&error], @"Wrong scalar types rejected");
        NSCAssert(![p applyValues:@{@"apiKey": @"synthetic-not-a-real-secret"} error:&error], @"Credentials cannot enter preference JSON");
        NSCAssert(![p applyValues:@{QTPreferenceAIBaseURL: @"http://remote.example/v1"} error:&error], @"Remote service uses HTTPS");
        NSCAssert((![p applyValues:@{QTPreferenceCustomPhrases: @[@{@"code": @"bad\tcode", @"text": @"测试", @"priority": @1}]} error:&error]), @"No phrase delimiter injection");
        QTPreferences *reloaded = [[QTPreferences alloc] initWithDirectory:directory error:NULL];
        NSCAssert([reloaded.snapshot isEqual:saved], @"Settings persist between instances");
        NSDictionary *attributes = [NSFileManager.defaultManager attributesOfItemAtPath:p.filePath error:NULL];
        NSCAssert(([attributes filePosixPermissions] & 0777) == 0600, @"Private settings file mode");
        [@"broken" writeToFile:p.filePath atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        QTPreferences *broken = [[QTPreferences alloc] initWithDirectory:directory error:NULL];
        NSCAssert(broken.loadError && broken.shiftToggleEnabled && broken.candidateFontSize == 15, @"Corrupt settings fail open to usable defaults");
        QTPreferences *unwritable = [[QTPreferences alloc] initWithDirectory:p.filePath error:NULL];
        NSCAssert(![unwritable applyValues:@{QTPreferenceShiftToggleEnabled: @NO} error:&error] && unwritable.shiftToggleEnabled,
                  @"Save failure retains active settings");
        puts("PASS: preferences defaults, validated atomic persistence, private file mode, failure recovery; no Keychain or network access");
    }
    return 0;
}
