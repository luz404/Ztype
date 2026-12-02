#import <Foundation/Foundation.h>
#import <sys/stat.h>
#import "../QTInstallTransaction.h"

@interface QTInstallTransaction (TestSeams)
- (NSURL *)systemInputMethodsURL;
- (BOOL)copyPayload:(id)state error:(NSError **)error;
@end
@interface QTFixtureTransaction : QTInstallTransaction
@property NSURL *fixtureSystemURL;
@property BOOL failCopy;
@end
@implementation QTFixtureTransaction
- (NSURL *)systemInputMethodsURL { return self.fixtureSystemURL; }
- (BOOL)copyPayload:(id)state error:(NSError **)error {
    if (!self.failCopy) return [super copyPayload:state error:error];
    NSURL *stage = [state valueForKey:@"stageURL"];
    [NSFileManager.defaultManager createDirectoryAtURL:[stage URLByAppendingPathComponent:@"Ztype.app"] withIntermediateDirectories:NO attributes:nil error:NULL];
    if (error) *error = [NSError errorWithDomain:@"Fixture" code:1 userInfo:@{NSLocalizedDescriptionKey:@"Injected partial-copy failure"}];
    return NO;
}
@end

static NSUInteger passed;
static void Check(BOOL condition, NSString *message) {
    if (!condition) { fprintf(stderr, "FAIL: %s\n", message.UTF8String); exit(1); }
}
static void Mkdir(NSURL *url) {
    NSError *error = nil;
    Check([NSFileManager.defaultManager createDirectoryAtURL:url withIntermediateDirectories:YES attributes:nil error:&error], error.localizedDescription ?: @"mkdir");
}
static void Write(NSURL *url, NSString *text) {
    Check([text writeToURL:url atomically:YES encoding:NSUTF8StringEncoding error:NULL], @"write fixture");
}
static NSURL *Child(NSURL *url, NSString *name) { return [url URLByAppendingPathComponent:name]; }
static BOOL Exists(NSURL *url) { struct stat s; return lstat(url.path.fileSystemRepresentation, &s) == 0; }
static NSString *FixtureMarker(NSURL *app) { return [NSString stringWithContentsOfURL:Child(app, @"marker.txt") encoding:NSUTF8StringEncoding error:NULL]; }
static NSString *Identity(NSURL *url) {
    struct stat s;
    if (lstat(url.path.fileSystemRepresentation, &s) != 0) return nil;
    return [NSString stringWithFormat:@"%llu:%llu", (unsigned long long)s.st_dev, (unsigned long long)s.st_ino];
}
static void App(NSURL *url, NSString *version, NSString *build, NSString *marker) {
    Mkdir(Child(url, @"Contents/MacOS")); Mkdir(Child(url, @"Contents/Frameworks"));
    NSDictionary *info = @{@"CFBundleIdentifier":@"org.quiettype.inputmethod.QuietType", @"CFBundleExecutable":@"QuietType",
                           @"CFBundleShortVersionString":version, @"CFBundleVersion":build};
    Check([info writeToURL:Child(url, @"Contents/Info.plist") atomically:YES], @"plist");
    Write(Child(url, @"Contents/MacOS/QuietType"), @"fixture only; never executed\n");
    Check(chmod(Child(url, @"Contents/MacOS/QuietType").path.fileSystemRepresentation, 0755) == 0, @"chmod fixture");
    Write(Child(url, @"Contents/Frameworks/real.dylib"), @"fixture library\n");
    Check(symlink("real.dylib", Child(url, @"Contents/Frameworks/alias.dylib").path.fileSystemRepresentation) == 0, @"library symlink fixture");
    Write(Child(url, @"marker.txt"), marker);
}

@interface QTFixture : NSObject
@property NSString *name;
@property NSURL *root;
@property NSURL *library;
@property NSURL *inputs;
@property NSURL *payload;
@property NSURL *system;
@property QTFixtureTransaction *transaction;
@end
@implementation QTFixture
@end
static QTFixture *Fixture(NSURL *root, NSString *name, QTInstallValidation validator) {
    QTFixture *f = [QTFixture new]; f.name = name; f.root = Child(root, name); f.library = Child(f.root, @"Library");
    f.inputs = Child(f.library, @"Input Methods"); f.payload = Child(f.root, @"Payload/Ztype.app"); f.system = Child(f.root, @"SystemInputMethods");
    Mkdir(f.inputs); Mkdir(f.system); App(f.payload, @"0.8.2", @"11", @"payload");
    Mkdir(Child(f.library, @"Application Support/QuietType/rime"));
    Write(Child(f.library, @"Application Support/QuietType/rime/learning-sentinel"), @"existing learned words and frequency\n");
    Write(Child(f.library, @"Application Support/QuietType/preferences.json"), @"{\"unchanged\":true}\n");
    f.transaction = [[QTFixtureTransaction alloc] initWithLibraryURL:f.library payloadURL:f.payload validator:validator ?: ^BOOL(NSURL *app, NSError **error) { return YES; }];
    f.transaction.fixtureSystemURL = f.system;
    return f;
}
static void Finished(QTFixture *f) {
    NSString *sentinel = [NSString stringWithContentsOfURL:Child(f.library, @"Application Support/QuietType/rime/learning-sentinel") encoding:NSUTF8StringEncoding error:NULL];
    Check([sentinel isEqual:@"existing learned words and frequency\n"], [f.name stringByAppendingString:@": learning unchanged"]);
    NSString *prefs = [NSString stringWithContentsOfURL:Child(f.library, @"Application Support/QuietType/preferences.json") encoding:NSUTF8StringEncoding error:NULL];
    Check([prefs isEqual:@"{\"unchanged\":true}\n"], [f.name stringByAppendingString:@": preferences unchanged"]);
    passed++; printf("PASS %s\n", f.name.UTF8String);
}
static BOOL OkayAction(NSError **error) { return YES; }
static BOOL OkayValidation(NSURL *app, NSError **error) { return YES; }
static NSDictionary *Install(QTFixture *f, QTInstallAction before, QTInstallValidation after, NSError **error) {
    return [f.transaction installBeforeReplacing:before ?: ^BOOL(NSError **e) { return OkayAction(e); }
                                verifyInstalled:after ?: ^BOOL(NSURL *app, NSError **e) { return OkayValidation(app, e); } error:error];
}
static void Old(QTFixture *f, NSString *name, NSString *marker) { App(Child(f.inputs, name), @"0.8.1", @"9", marker); }

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        Check(argc == 2, @"usage: transaction-test /absolute/new/workspace/fixture-directory");
        NSURL *root = [NSURL fileURLWithPath:[NSString stringWithUTF8String:argv[1]] isDirectory:YES];
        Check(root.path.isAbsolutePath && !Exists(root), @"fixture root must be new, absolute, and outside real user Library");
        Check([root.path rangeOfString:@"/Library/"].location == NSNotFound && ![root.lastPathComponent isEqual:@"Library"], @"refuse a Library fixture root");
        Mkdir(root);
        NSError *error = nil;
        QTFixture *f = Fixture(root, @"fresh-install", nil);
        __block NSUInteger beforeCount = 0, afterCount = 0;
        NSDictionary *result = Install(f, ^BOOL(NSError **e) { beforeCount++; return YES; }, ^BOOL(NSURL *app, NSError **e) { afterCount++; return [FixtureMarker(app) isEqual:@"payload"]; }, &error);
        Check(result && !error && beforeCount == 1 && afterCount == 1, @"fresh callbacks and success");
        Check([result[@"backupURLs"] count] == 0 && [FixtureMarker(Child(f.inputs, @"Ztype.app")) isEqual:@"payload"], @"fresh installed payload");
        Check([[NSFileManager.defaultManager destinationOfSymbolicLinkAtPath:Child(f.inputs, @"Ztype.app/Contents/Frameworks/alias.dylib").path error:NULL] isEqual:@"real.dylib"], @"ditto preserves library symlink");
        Check(!Exists(Child(f.inputs, @".QuietType-upgrade.lock")), @"owned lock released"); Finished(f);

        for (NSString *oldName in @[@"QuietType.app", @"Ztype.app"]) {
            f = Fixture(root, [@"upgrade-" stringByAppendingString:oldName], nil); Old(f, oldName, @"old");
            NSString *oldIdentity = Identity(Child(f.inputs, oldName));
            result = Install(f, ^BOOL(NSError **e) { Check([Identity(Child(f.inputs, oldName)) isEqual:oldIdentity], @"old remains until pause callback"); return YES; }, nil, &error);
            Check(result && [result[@"backupURLs"] count] == 1, @"upgrade succeeds and backs up one app");
            NSURL *backup = [result[@"backupURLs"] firstObject];
            Check([Identity(backup) isEqual:oldIdentity] && [FixtureMarker(backup) isEqual:@"old"], @"backup preserves old inode and content");
            Check([FixtureMarker(Child(f.inputs, @"Ztype.app")) isEqual:@"payload"] && !Exists(Child(f.inputs, @"QuietType.app")), @"one new installation remains"); Finished(f);
        }
        f = Fixture(root, @"both-old-names-migrate", nil); Old(f, @"QuietType.app", @"legacy"); Old(f, @"Ztype.app", @"modern");
        result = Install(f, nil, nil, &error);
        Check(result && [result[@"backupURLs"] count] == 2 && !Exists(Child(f.inputs, @"QuietType.app")), @"both old apps backed up outside inputs");
        Check([FixtureMarker(result[@"backupURLs"][0]) isEqual:@"legacy"] && [FixtureMarker(result[@"backupURLs"][1]) isEqual:@"modern"], @"both backup contents"); Finished(f);

        f = Fixture(root, @"installed-awaiting-manual-activation", nil);
        Old(f, @"QuietType.app", @"old-quiettype"); Old(f, @"Ztype.app", @"old-ztype");
        __block BOOL registrationRequested = NO;
        __block BOOL activationReady = NO;
        result = Install(f, nil, ^BOOL(NSURL *app, NSError **e) {
            Check([FixtureMarker(app) isEqual:@"payload"], @"pending activation checks the newly installed app");
            registrationRequested = YES; activationReady = NO;
            return YES; // Registration request accepted; system addition is a separate step.
        }, &error);
        Check(result && !error && registrationRequested && !activationReady, @"manual activation does not fail the file transaction");
        Check([FixtureMarker(Child(f.inputs, @"Ztype.app")) isEqual:@"payload"] &&
              !Exists(Child(f.inputs, @"QuietType.app")), @"pending activation keeps only the new app in Input Methods");
        Check([result[@"backupURLs"] count] == 2, @"both previous apps kept for recovery");
        for (NSURL *backup in result[@"backupURLs"])
            Check(![backup.path hasPrefix:[f.inputs.path stringByAppendingString:@"/"]], @"old app backups are outside Input Methods");
        Check([FixtureMarker(result[@"backupURLs"][0]) isEqual:@"old-quiettype"] &&
              [FixtureMarker(result[@"backupURLs"][1]) isEqual:@"old-ztype"], @"pending activation preserves both original app contents");
        Finished(f);

        for (NSString *phase in @[@"source", @"stage", @"installed"]) {
            __block NSUInteger callbacks = 0;
            f = Fixture(root, [@"signature-fails-" stringByAppendingString:phase], ^BOOL(NSURL *app, NSError **e) {
                BOOL isStage = [app.path containsString:@".Ztype-stage-"];
                BOOL isInstalled = [app.URLByDeletingLastPathComponent.lastPathComponent isEqual:@"Input Methods"];
                return !(([phase isEqual:@"source"] && !isStage && !isInstalled) || ([phase isEqual:@"stage"] && isStage) || ([phase isEqual:@"installed"] && isInstalled));
            });
            Old(f, @"QuietType.app", @"old"); NSString *identity = Identity(Child(f.inputs, @"QuietType.app"));
            result = Install(f, ^BOOL(NSError **e) { callbacks++; return YES; }, nil, &error);
            Check(!result && error && [Identity(Child(f.inputs, @"QuietType.app")) isEqual:identity] && !Exists(Child(f.inputs, @"Ztype.app")), @"signature failure preserves/restores old path");
            Check(callbacks == ([phase isEqual:@"installed"] ? 1 : 0), @"signature failure callback order"); Finished(f);
        }
        f = Fixture(root, @"registration-failure-restores-both", nil); Old(f, @"QuietType.app", @"legacy"); Old(f, @"Ztype.app", @"modern");
        NSString *legacyIdentity = Identity(Child(f.inputs, @"QuietType.app")), *modernIdentity = Identity(Child(f.inputs, @"Ztype.app"));
        result = Install(f, nil, ^BOOL(NSURL *app, NSError **e) { return NO; }, &error);
        Check(!result && error && [Identity(Child(f.inputs, @"QuietType.app")) isEqual:legacyIdentity] && [Identity(Child(f.inputs, @"Ztype.app")) isEqual:modernIdentity], @"registration rollback restores both old inodes"); Finished(f);
        f = Fixture(root, @"registration-exception-rolls-back", nil); Old(f, @"Ztype.app", @"old");
        result = Install(f, nil, ^BOOL(NSURL *app, NSError **e) { [NSException raise:@"Injected" format:@"registration exception"]; return YES; }, &error);
        Check(!result && error && [FixtureMarker(Child(f.inputs, @"Ztype.app")) isEqual:@"old"], @"Foundation callback exception rolls back"); Finished(f);
        f = Fixture(root, @"partial-copy-failure", nil); Old(f, @"QuietType.app", @"old"); f.transaction.failCopy = YES;
        __block BOOL paused = NO;
        result = Install(f, ^BOOL(NSError **e) { paused = YES; return YES; }, nil, &error);
        Check(!result && !paused && [FixtureMarker(Child(f.inputs, @"QuietType.app")) isEqual:@"old"], @"copy failure before pause/move"); Finished(f);
        f = Fixture(root, @"pause-cancelled", nil); Old(f, @"Ztype.app", @"old");
        result = Install(f, ^BOOL(NSError **e) { return NO; }, nil, &error);
        Check(!result && [FixtureMarker(Child(f.inputs, @"Ztype.app")) isEqual:@"old"], @"cancel leaves old app"); Finished(f);

        f = Fixture(root, @"shared-lock-refusal", nil); Mkdir(Child(f.inputs, @".QuietType-upgrade.lock"));
        Write(Child(f.inputs, @".QuietType-upgrade.lock/owner"), @"other installer");
        result = Install(f, nil, nil, &error);
        Check(!result && Exists(Child(f.inputs, @".QuietType-upgrade.lock/owner")) && !Exists(Child(f.inputs, @"Ztype.app")), @"foreign lock left untouched"); Finished(f);
        f = Fixture(root, @"system-app-refusal", nil); App(Child(f.system, @"QuietType.app"), @"0.8.1", @"9", @"system");
        result = Install(f, nil, nil, &error);
        Check(!result && !Exists(Child(f.inputs, @"Ztype.app")) && [FixtureMarker(Child(f.system, @"QuietType.app")) isEqual:@"system"], @"system app read-only refusal"); Finished(f);
        f = Fixture(root, @"old-app-symlink-refusal", nil); NSURL *protected = Child(f.root, @"Protected"); Mkdir(protected); Write(Child(protected, @"sentinel"), @"protected");
        Check(symlink(protected.path.fileSystemRepresentation, Child(f.inputs, @"QuietType.app").path.fileSystemRepresentation) == 0, @"app link");
        result = Install(f, nil, nil, &error);
        Check(!result && Exists(Child(protected, @"sentinel")) && Exists(Child(f.inputs, @"QuietType.app")), @"old symlink untouched"); Finished(f);
        f = Fixture(root, @"input-directory-symlink-refusal", nil); protected = Child(f.root, @"Protected"); Mkdir(protected);
        Check([NSFileManager.defaultManager removeItemAtURL:f.inputs error:NULL], @"remove empty inputs");
        Check(symlink(protected.path.fileSystemRepresentation, f.inputs.path.fileSystemRepresentation) == 0, @"inputs link");
        result = Install(f, nil, nil, &error);
        Check(!result && !Exists(Child(protected, @"Ztype.app")), @"input symlink not followed"); Finished(f);
        f = Fixture(root, @"backup-directory-symlink-refusal", nil); Old(f, @"QuietType.app", @"old"); protected = Child(f.root, @"Protected"); Mkdir(protected);
        Check(symlink(protected.path.fileSystemRepresentation, Child(f.library, @"Application Support/QuietType/App Backups").path.fileSystemRepresentation) == 0, @"backup link");
        result = Install(f, nil, nil, &error);
        Check(!result && [FixtureMarker(Child(f.inputs, @"QuietType.app")) isEqual:@"old"] && [NSFileManager.defaultManager contentsOfDirectoryAtPath:protected.path error:NULL].count == 0, @"backup symlink not followed"); Finished(f);

        f = Fixture(root, @"old-target-changed-during-pause", nil); Old(f, @"Ztype.app", @"old");
        QTFixture *race = f;
        result = Install(f, ^BOOL(NSError **e) {
            Check([NSFileManager.defaultManager moveItemAtURL:Child(race.inputs, @"Ztype.app") toURL:Child(race.root, @"competitor-kept-original.app") error:NULL], @"competitor moves original");
            Old(race, @"Ztype.app", @"competitor"); return YES;
        }, nil, &error);
        Check(!result && [FixtureMarker(Child(f.inputs, @"Ztype.app")) isEqual:@"competitor"] && [FixtureMarker(Child(f.root, @"competitor-kept-original.app")) isEqual:@"old"], @"changed target not overwritten"); Finished(f);
        f = Fixture(root, @"new-target-competes-with-fresh-install", nil); race = f;
        result = Install(f, ^BOOL(NSError **e) { Old(race, @"Ztype.app", @"competitor"); return YES; }, nil, &error);
        Check(!result && [FixtureMarker(Child(f.inputs, @"Ztype.app")) isEqual:@"competitor"], @"fresh target competitor preserved"); Finished(f);
        f = Fixture(root, @"shared-lock-changed-during-pause", nil); Old(f, @"Ztype.app", @"old"); race = f;
        result = Install(f, ^BOOL(NSError **e) {
            Check([NSFileManager.defaultManager moveItemAtURL:Child(race.inputs, @".QuietType-upgrade.lock") toURL:Child(race.root, @"kept-original-lock") error:NULL], @"competitor moves installer lock");
            Mkdir(Child(race.inputs, @".QuietType-upgrade.lock")); Write(Child(race.inputs, @".QuietType-upgrade.lock/owner"), @"competitor"); return YES;
        }, nil, &error);
        Check(!result && [FixtureMarker(Child(f.inputs, @"Ztype.app")) isEqual:@"old"] && Exists(Child(f.inputs, @".QuietType-upgrade.lock/owner")), @"changed lock aborts without removing competitor lock"); Finished(f);
        f = Fixture(root, @"registration-race-preserves-recovery-backup", nil); Old(f, @"Ztype.app", @"old"); race = f;
        result = Install(f, nil, ^BOOL(NSURL *app, NSError **e) {
            Check([NSFileManager.defaultManager moveItemAtURL:app toURL:Child(race.root, @"competitor-kept-new.app") error:NULL], @"competitor moves new");
            Old(race, @"Ztype.app", @"competitor"); return NO;
        }, &error);
        Check(!result && [FixtureMarker(Child(f.inputs, @"Ztype.app")) isEqual:@"competitor"] && [error.userInfo[@"recoveryPaths"] count] > 0, @"rollback does not overwrite competitor, reports recovery");
        NSURL *recovery = [NSURL fileURLWithPath:[error.userInfo[@"recoveryPaths"] firstObject]];
        Check([FixtureMarker(Child(recovery, @"Ztype.app")) isEqual:@"old"], @"old app remains in recovery backup"); Finished(f);
        f = Fixture(root, @"legacy-target-competes-during-registration", nil); Old(f, @"QuietType.app", @"old-legacy"); race = f;
        NSString *originalLegacyIdentity = Identity(Child(f.inputs, @"QuietType.app"));
        result = Install(f, nil, ^BOOL(NSURL *app, NSError **e) {
            Old(race, @"QuietType.app", @"competitor-legacy"); return YES;
        }, &error);
        Check(!result && error && !Exists(Child(f.inputs, @"Ztype.app")) &&
              [FixtureMarker(Child(f.inputs, @"QuietType.app")) isEqual:@"competitor-legacy"], @"legacy race refuses commit and leaves competitor unchanged");
        Check([error.userInfo[@"recoveryPaths"] count] > 0, @"legacy race reports recovery paths");
        recovery = [NSURL fileURLWithPath:[error.userInfo[@"recoveryPaths"] firstObject]];
        Check([FixtureMarker(Child(recovery, @"QuietType.app")) isEqual:@"old-legacy"] &&
              [Identity(Child(recovery, @"QuietType.app")) isEqual:originalLegacyIdentity], @"original legacy inode retained in recovery backup"); Finished(f);
        f = Fixture(root, @"wrong-payload-build-refusal", nil);
        NSMutableDictionary *info = [[NSDictionary dictionaryWithContentsOfURL:Child(f.payload, @"Contents/Info.plist")] mutableCopy];
        info[@"CFBundleVersion"] = @"10"; [info writeToURL:Child(f.payload, @"Contents/Info.plist") atomically:YES];
        result = Install(f, nil, nil, &error);
        Check(!result && !Exists(Child(f.inputs, @"Ztype.app")), @"wrong build not installed"); Finished(f);
        printf("PASS all %lu isolated installation transaction cases; no real Library, TIS, process control, signing, or network used.\n", (unsigned long)passed);
    }
    return 0;
}
