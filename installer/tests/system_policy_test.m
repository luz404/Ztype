// This executable never invokes TIS, terminates applications, or installs files.
// It substitutes process/source observations inside its own process only.
#import <Cocoa/Cocoa.h>
#import <Carbon/Carbon.h>
#import <Security/Security.h>
#import <libproc.h>
#import <sys/proc_info.h>
#import <unistd.h>

@interface QTTestApplication : NSObject
@property(nonatomic, getter=isTerminated) BOOL terminated;
@property(nonatomic, getter=isFinishedLaunching) BOOL finishedLaunching;
@property(nonatomic, copy) NSString *bundleIdentifier;
@property(nonatomic, strong) NSURL *bundleURL;
@property(nonatomic, strong) NSURL *executableURL;
@property(nonatomic) pid_t processIdentifier;
+ (NSArray *)runningApplicationsWithBundleIdentifier:(NSString *)identifier;
+ (instancetype)runningApplicationWithProcessIdentifier:(pid_t)pid;
- (BOOL)terminate;
@end

@interface QTForbiddenWorkspace : NSObject
+ (instancetype)sharedWorkspace;
- (BOOL)openURL:(NSURL *)url;
- (void)openApplicationAtURL:(NSURL *)url configuration:(NSWorkspaceOpenConfiguration *)configuration
          completionHandler:(void (^)(QTTestApplication *, NSError *))handler;
@end
@implementation QTForbiddenWorkspace
+ (instancetype)sharedWorkspace { abort(); }
- (BOOL)openURL:(NSURL *)url { (void)url; abort(); }
- (void)openApplicationAtURL:(NSURL *)url configuration:(NSWorkspaceOpenConfiguration *)configuration
          completionHandler:(void (^)(QTTestApplication *, NSError *))handler {
    (void)url; (void)configuration; (void)handler; abort();
}
@end
static QTTestApplication *testCurrentApplication;
@implementation QTTestApplication
+ (NSArray *)runningApplicationsWithBundleIdentifier:(NSString *)identifier {
    return testCurrentApplication && [testCurrentApplication.bundleIdentifier isEqual:identifier] ? @[testCurrentApplication] : @[];
}
+ (instancetype)runningApplicationWithProcessIdentifier:(pid_t)pid {
    return testCurrentApplication.processIdentifier == pid ? testCurrentApplication : nil;
}
- (BOOL)terminate { abort(); } // A policy test must never terminate anything.
@end

static struct proc_bsdinfo testProcessInfo;
static NSString *testProcessPath;
static BOOL testProcessReadable = YES;
static BOOL testTISActive;
static NSArray<NSDictionary *> *testSourceSnapshots;
static NSUInteger testSourceReads;
static id testSelectedSource;
static BOOL testHonorsSelection;
static OSStatus testSelectionStatus;
static NSUInteger testSelectionRequests;
static CFAbsoluteTime testClock = 1000;
static NSUInteger testPumps;
static int QTTestProcInfo(int pid, int flavor, uint64_t arg, void *buffer, int size) {
    (void)pid; (void)flavor; (void)arg;
    if (!testProcessReadable) { errno = EACCES; return 0; }
    NSCAssert(size == sizeof(testProcessInfo), @"unexpected buffer");
    memcpy(buffer, &testProcessInfo, sizeof(testProcessInfo));
    return sizeof(testProcessInfo);
}
static int QTTestProcPath(int pid, void *buffer, uint32_t size) {
    (void)pid;
    return (int)strlcpy(buffer, testProcessPath.UTF8String, size);
}
static void *QTTestSourceProperty(TISInputSourceRef source, CFStringRef key) {
    return (__bridge void *)((__bridge NSDictionary *)source)[(__bridge NSString *)key];
}
static CFArrayRef QTTestSourceList(CFDictionaryRef properties, Boolean all) {
    (void)properties; (void)all;
    if (!testTISActive || !testSourceSnapshots.count) abort();
    NSDictionary *snapshot = testSourceSnapshots[MIN(testSourceReads, testSourceSnapshots.count - 1)];
    testSourceReads++;
    testSelectedSource = snapshot[@"current"] == NSNull.null ? nil : snapshot[@"current"];
    if (snapshot[@"sources"] == NSNull.null) return NULL;
    return CFBridgingRetain(snapshot[@"sources"]);
}
static OSStatus QTTestRegisterSource(CFURLRef location) { (void)location; abort(); }
static OSStatus QTTestMutateSource(TISInputSourceRef source) { (void)source; abort(); }
static OSStatus QTTestSelectSource(TISInputSourceRef source) {
    if (!testTISActive) abort();
    testSelectionRequests++;
    if (testHonorsSelection && testSelectionStatus == noErr) testSelectedSource = (__bridge id)source;
    return testSelectionStatus;
}
static TISInputSourceRef QTTestSelectedSource(void) {
    if (!testTISActive) abort();
    return (TISInputSourceRef)CFBridgingRetain(testSelectedSource);
}
static CFAbsoluteTime QTTestClock(void) { return testClock; }
static SInt32 QTTestRunLoop(CFRunLoopMode mode, CFTimeInterval seconds, Boolean once) {
    (void)mode; (void)once;
    testClock += seconds;
    testPumps++;
    return kCFRunLoopRunTimedOut;
}

#define NSRunningApplication QTTestApplication
#define NSWorkspace QTForbiddenWorkspace
#define proc_pidinfo QTTestProcInfo
#define proc_pidpath QTTestProcPath
#define TISGetInputSourceProperty QTTestSourceProperty
#define TISCreateInputSourceList QTTestSourceList
#define TISRegisterInputSource QTTestRegisterSource
#define TISEnableInputSource QTTestMutateSource
#define TISDisableInputSource QTTestMutateSource
#define TISSelectInputSource QTTestSelectSource
#define TISCopyCurrentKeyboardInputSource QTTestSelectedSource
#define CFAbsoluteTimeGetCurrent QTTestClock
#define CFRunLoopRunInMode QTTestRunLoop
#include "../QTInstallerSystem.m"
#undef NSRunningApplication
#undef NSWorkspace
#undef proc_pidinfo
#undef proc_pidpath
#undef TISGetInputSourceProperty
#undef TISCreateInputSourceList
#undef TISRegisterInputSource
#undef TISEnableInputSource
#undef TISDisableInputSource
#undef TISSelectInputSource
#undef TISCopyCurrentKeyboardInputSource
#undef CFAbsoluteTimeGetCurrent
#undef CFRunLoopRunInMode

static NSUInteger assertions;
static void expect(BOOL condition, NSString *message) {
    if (!condition) { fprintf(stderr, "FAIL: %s\n", message.UTF8String); exit(1); }
    assertions++;
}

static NSArray *testSources(id parentEnabled, id modeEnabled) {
    NSMutableArray *sources = [NSMutableArray array];
    for (NSString *identifier in @[QTBundleID, QTModeID]) {
        id enabled = [identifier isEqual:QTBundleID] ? parentEnabled : modeEnabled;
        if ([enabled isEqual:@"absent"]) continue;
        NSMutableDictionary *source = [@{(__bridge NSString *)kTISPropertyBundleID: QTBundleID,
                                        (__bridge NSString *)kTISPropertyInputSourceID: identifier} mutableCopy];
        if ([enabled isKindOfClass:NSNumber.class]) source[(__bridge NSString *)kTISPropertyInputSourceIsEnabled] = enabled;
        [sources addObject:source];
    }
    return sources;
}

static void beginSourceSimulation(NSArray *snapshots) {
    testTISActive = YES;
    testSourceSnapshots = snapshots;
    testSourceReads = 0;
    testPumps = 0;
    testClock = 1000;
    testSelectionRequests = 0;
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        NSURL *root = QTInputMethodsDirectory();
        NSURL *app = [root URLByAppendingPathComponent:@"Ztype.app"];
        NSURL *old = [root URLByAppendingPathComponent:@"QuietType.app"];
        expect(QTAllowedInstallation(app), @"current user Ztype path is eligible");
        expect(QTAllowedInstallation(old), @"legacy current user path is eligible");
        expect(!QTAllowedInstallation([NSURL fileURLWithPath:@"/Library/Input Methods/Ztype.app"]), @"system installation is not eligible");
        expect(!QTAllowedInstallation([NSURL fileURLWithPath:@"/Applications/Ztype.app"]), @"unrelated applications are not eligible");
        expect(!QTAllowedInstallation([root URLByAppendingPathComponent:@"Other.app"]), @"matching parent directory alone is insufficient");
        expect(!QTAllowedInstallation([NSURL URLWithString:@"https://example.com/Ztype.app"]), @"nonfile URL rejected");

        NSDictionary *mode = @{(__bridge NSString *)kTISPropertyBundleID: QTBundleID,
                               (__bridge NSString *)kTISPropertyInputSourceID: QTModeID};
        expect(QTIsOurSource((__bridge TISInputSourceRef)mode), @"exact owned mode accepted");
        NSMutableDictionary *otherMode = [mode mutableCopy];
        otherMode[(__bridge NSString *)kTISPropertyInputSourceID] = [QTBundleID stringByAppendingString:@".other"];
        expect(!QTIsOurSource((__bridge TISInputSourceRef)otherMode), @"other modes are outside scope");
        otherMode[(__bridge NSString *)kTISPropertyInputSourceID] = QTModeID;
        otherMode[(__bridge NSString *)kTISPropertyBundleID] = @"com.example.other";
        expect(!QTIsOurSource((__bridge TISInputSourceRef)otherMode), @"source ID alone is insufficient");

        NSDictionary *abc = @{(__bridge NSString *)kTISPropertyInputSourceID: @"com.apple.keylayout.ABC",
                              (__bridge NSString *)kTISPropertyBundleID: @"com.apple.HIToolbox"};
        NSDictionary *pausedWithRememberedMode = QTPauseSnapshot(testSources(@NO, @YES), (__bridge TISInputSourceRef)abc);
        expect(QTPauseSnapshotIsSafe(pausedWithRememberedMode), @"disabled parent gates a mode whose enabled preference remains true");
        expect(!QTPauseSnapshotIsSafe(QTPauseSnapshot(testSources(@YES, @NO), (__bridge TISInputSourceRef)abc)), @"enabled parent still blocks safe replacement even with mode disabled");
        expect(!QTPauseSnapshotIsSafe(QTPauseSnapshot(testSources(@"unknown", @NO), (__bridge TISInputSourceRef)abc)), @"unknown parent flag cannot be interpreted as disabled");
        expect(!QTPauseSnapshotIsSafe(QTPauseSnapshot(testSources(@"absent", @YES), (__bridge TISInputSourceRef)abc)), @"orphan mode is ambiguous and blocks replacement");
        expect(QTPauseSnapshotIsSafe(QTPauseSnapshot(testSources(@"absent", @"absent"), (__bridge TISInputSourceRef)abc)), @"fresh install with no old sources is safe when current is known");
        expect(!QTPauseSnapshotIsSafe(QTPauseSnapshot(testSources(@NO, @YES), (__bridge TISInputSourceRef)mode)), @"selected old mode blocks replacement even if parent is disabled");
        expect(!QTPauseSnapshotIsSafe(QTPauseSnapshot(testSources(@NO, @YES), NULL)), @"unknown current input source blocks replacement");
        NSDictionary *modeWithoutBundle = @{(__bridge NSString *)kTISPropertyInputSourceID: QTModeID};
        expect(!QTPauseSnapshotIsSafe(QTPauseSnapshot(testSources(@NO, @YES), (__bridge TISInputSourceRef)modeWithoutBundle)), @"owned current ID blocks replacement even when bundle property is unavailable");
        expect(!QTPauseSnapshotIsSafe(QTPauseSnapshot(nil, (__bridge TISInputSourceRef)abc)), @"failed enumeration is unknown rather than a fresh empty installation");
        NSArray *duplicateParents = [testSources(@NO, @YES) arrayByAddingObjectsFromArray:testSources(@YES, @"absent")];
        expect(!QTPauseSnapshotIsSafe(QTPauseSnapshot(duplicateParents, (__bridge TISInputSourceRef)abc)), @"any enabled duplicate parent blocks replacement");
        duplicateParents = [testSources(@NO, @YES) arrayByAddingObjectsFromArray:testSources(@"unknown", @"absent")];
        expect(!QTPauseSnapshotIsSafe(QTPauseSnapshot(duplicateParents, (__bridge TISInputSourceRef)abc)), @"any unknown duplicate parent blocks replacement");
        duplicateParents = [testSources(@NO, @YES) arrayByAddingObjectsFromArray:testSources(@NO, @"absent")];
        NSDictionary *duplicateSnapshot = QTPauseSnapshot(duplicateParents, (__bridge TISInputSourceRef)abc);
        expect(QTPauseSnapshotIsSafe(duplicateSnapshot) && [duplicateSnapshot[@"parentCount"] unsignedIntegerValue] == 2,
               @"all duplicate parent records must confirm disabled and are counted in diagnostic");

        beginSourceSimulation(@[@{@"sources": testSources(@YES, @YES), @"current": abc},
                                @{@"sources": testSources(@YES, @YES), @"current": abc},
                                @{@"sources": testSources(@NO, @YES), @"current": abc}]);
        NSDictionary *observed = nil;
        expect(QTWaitForPausedSource(0.3, &observed), @"bounded notification wait accepts delayed parent disable");
        expect(testSourceReads == 3 && testPumps == 2, @"pause confirmation re-enumerates after run-loop notifications");
        expect([observed[@"modeEnabled"] boolValue], @"remembered raw mode flag is preserved in diagnostics");
        beginSourceSimulation(@[@{@"sources": NSNull.null, @"current": abc},
                                @{@"sources": testSources(@YES, @YES), @"current": abc},
                                @{@"sources": testSources(@NO, @YES), @"current": abc}]);
        expect(QTWaitForPausedSource(0.3, &observed) && testSourceReads == 3 && testPumps == 2,
               @"transient failed enumeration waits for actual confirmed parent disable");
        beginSourceSimulation(@[@{@"sources": NSNull.null, @"current": abc}]);
        expect(!QTWaitForPausedSource(0.3, &observed) && ![observed[@"enumerationKnown"] boolValue],
               @"persistent failed enumeration cannot pass initial pause confirmation");
        expect(testClock < 1000.4 && testSourceReads < 10, @"failed enumeration has a finite notification deadline");

        beginSourceSimulation(@[@{@"sources": testSources(@YES, @NO), @"current": abc}]);
        expect(!QTWaitForPausedSource(0.3, &observed), @"parent that remains enabled is rejected");
        expect(testClock < 1000.4 && testSourceReads < 10, @"pause failure has a finite notification deadline");
        NSError *pauseError = nil;
        QTFail(&pauseError, 7, @"pause rejected", nil);
        QTAttachInputSourceState(&pauseError, observed);
        expect(pauseError.code == 7 && [pauseError.localizedDescription containsString:@"currentID"] &&
               [pauseError.localizedDescription containsString:@"parentEnabled"] &&
               [pauseError.localizedDescription containsString:@"modeEnabled"], @"copyable pause diagnostic retains code and contains only source state");

        beginSourceSimulation(@[@{@"sources": testSources(@NO, @YES), @"current": mode}]);
        expect(!QTWaitForPausedSource(0.3, &observed), @"current still on old mode is rejected through deadline");
        beginSourceSimulation(@[@{@"sources": testSources(@NO, @YES), @"current": abc},
                                @{@"sources": testSources(@YES, @YES), @"current": abc}]);
        expect(QTWaitForPausedSource(0, &observed), @"initial pause can be confirmed");
        expect(!QTWaitForPausedSource(0.3, &observed), @"final post-termination recheck rejects a re-enabled parent");
        beginSourceSimulation(@[@{@"sources": testSources(@NO, @YES), @"current": abc},
                                @{@"sources": NSNull.null, @"current": abc}]);
        expect(QTWaitForPausedSource(0, &observed), @"initial pause can confirm before a later enumeration failure");
        expect(!QTWaitForPausedSource(0.3, &observed) && ![observed[@"enumerationKnown"] boolValue],
               @"final post-termination recheck rejects failed enumeration");

        beginSourceSimulation(@[]);
        testSelectedSource = mode;
        testHonorsSelection = NO;
        testSelectionStatus = noErr;
        QTInstallerSession *selectionSession = [QTInstallerSession new];
        NSError *selectionError = nil;
        expect(![selectionSession selectSource:(__bridge TISInputSourceRef)abc error:&selectionError] && selectionError.code == 4,
               @"successful TIS return without confirmed ASCII selection fails closed");
        expect(testSelectionRequests == 1 && testClock < 1001.6, @"selection confirmation is bounded and does not keep reselecting");
        testSelectedSource = mode;
        testHonorsSelection = YES;
        selectionError = nil;
        expect([selectionSession selectSource:(__bridge TISInputSourceRef)abc error:&selectionError], @"confirmed ASCII selection is accepted");
        testTISActive = NO;

        testCurrentApplication = [QTTestApplication new];
        testCurrentApplication.bundleIdentifier = QTBundleID;
        testCurrentApplication.bundleURL = old;
        testCurrentApplication.executableURL = [old URLByAppendingPathComponent:@"Contents/MacOS/QuietType"];
        testCurrentApplication.processIdentifier = 12345;
        testProcessInfo.pbi_pid = 12345;
        testProcessInfo.pbi_uid = testProcessInfo.pbi_ruid = testProcessInfo.pbi_svuid = getuid();
        testProcessInfo.pbi_start_tvsec = 123;
        testProcessInfo.pbi_start_tvusec = 456;
        testProcessPath = testCurrentApplication.executableURL.URLByResolvingSymlinksInPath.path;
        struct proc_bsdinfo info;
        NSString *path = nil;
        expect(QTReadOwnedProcess(testCurrentApplication, &info, &path), @"owned process must pass all checks");
        QTProcessIdentity *identity = [QTProcessIdentity new];
        identity.application = testCurrentApplication;
        identity.pid = 12345;
        identity.startSeconds = 123;
        identity.startMicroseconds = 456;
        identity.executable = path;
        expect(QTIdentityState(identity) == QTProcessSameInstance, @"current original instance retained");

        testProcessInfo.pbi_uid++;
        expect(!QTReadOwnedProcess(testCurrentApplication, &info, &path), @"another effective UID rejected");
        testProcessInfo.pbi_uid = getuid();
        testProcessInfo.pbi_ruid++;
        expect(!QTReadOwnedProcess(testCurrentApplication, &info, &path), @"another real UID rejected");
        testProcessInfo.pbi_ruid = getuid();
        testProcessPath = @"/Applications/Other.app/Contents/MacOS/QuietType";
        expect(!QTReadOwnedProcess(testCurrentApplication, &info, &path), @"same executable name at wrong path rejected");
        testProcessPath = testCurrentApplication.executableURL.URLByResolvingSymlinksInPath.path;
        testCurrentApplication.bundleIdentifier = @"com.example.other";
        expect(!QTReadOwnedProcess(testCurrentApplication, &info, &path), @"wrong application bundle rejected");
        testCurrentApplication.bundleIdentifier = QTBundleID;

        testProcessInfo.pbi_start_tvusec++;
        expect(QTIdentityState(identity) == QTProcessExited, @"kernel start identity detects reused pid");
        testProcessInfo.pbi_start_tvusec = 456;
        QTTestApplication *original = testCurrentApplication;
        QTTestApplication *replacement = [QTTestApplication new];
        replacement.processIdentifier = 12345;
        testCurrentApplication = replacement;
        expect(QTIdentityState(identity) == QTProcessExited, @"instance inequality detects reused pid even if kernel observation matches");
        testCurrentApplication = original;
        testProcessReadable = NO;
        expect(QTIdentityState(identity) == QTProcessUnverifiable, @"permission denial cannot be interpreted as exited");
        testProcessReadable = YES;
        original.terminated = YES;
        expect(QTIdentityState(identity) == QTProcessExited, @"terminated original does not target reused pid");

        // These are disposable fixture directories, not ~/Library/Input Methods.
        NSURL *fixture = [NSURL fileURLWithPath:[@"/private/tmp" stringByAppendingPathComponent:
                           [@"ztype-system-identity-" stringByAppendingString:NSUUID.UUID.UUIDString]] isDirectory:YES];
        NSFileManager *files = NSFileManager.defaultManager;
        NSURL *fixtureApp = [fixture URLByAppendingPathComponent:@"Ztype.app"];
        NSURL *fixtureContents = [fixtureApp URLByAppendingPathComponent:@"Contents"];
        NSURL *fixtureInfo = [fixtureContents URLByAppendingPathComponent:@"Info.plist"];
        expect([files createDirectoryAtURL:fixtureContents withIntermediateDirectories:YES attributes:nil error:NULL], @"identity fixture created");
        expect([@{@"CFBundleIdentifier": QTBundleID} writeToURL:fixtureInfo atomically:YES], @"fixture identity written");
        struct stat originalFileIdentity = {0};
        expect(QTReadApplicationIdentity(fixtureApp, &originalFileIdentity), @"ordinary directory identity captured");
        expect(QTApplicationHasIdentity(fixtureApp, originalFileIdentity.st_dev, originalFileIdentity.st_ino), @"unmodified original directory can restore");
        NSURL *preserved = [fixture URLByAppendingPathComponent:@"Preserved.app"];
        expect([files moveItemAtURL:fixtureApp toURL:preserved error:NULL], @"fixture original preserved");
        expect([files createDirectoryAtURL:fixtureContents withIntermediateDirectories:YES attributes:nil error:NULL], @"same-path competitor created");
        expect([@{@"CFBundleIdentifier": QTBundleID} writeToURL:fixtureInfo atomically:YES], @"competitor uses same bundle ID");
        expect(!QTApplicationHasIdentity(fixtureApp, originalFileIdentity.st_dev, originalFileIdentity.st_ino), @"same-path same-ID replacement inode cannot restore");
        QTInstallerSession *rollbackSession = [QTInstallerSession new];
        rollbackSession.captured = YES;
        rollbackSession.previousApplication = fixtureApp;
        rollbackSession.previousDevice = originalFileIdentity.st_dev;
        rollbackSession.previousInode = originalFileIdentity.st_ino;
        rollbackSession.previousEnabled = @{QTBundleID: @YES, QTModeID: @YES};
        rollbackSession.previousSelectedID = QTModeID;
        rollbackSession.previousSelectedBundleID = QTBundleID;
        [rollbackSession restorePreviousState];
        expect([rollbackSession.registrationSummary containsString:@"身份已改变"], @"same-path competitor causes manual recovery message");
        expect(!rollbackSession.captured, @"unsafe restore finishes without registering, enabling, or selecting any source");
        expect([files removeItemAtURL:fixtureApp error:NULL], @"fixture competitor removed");
        expect([files createSymbolicLinkAtURL:fixtureApp withDestinationURL:preserved error:NULL], @"app alias fixture created");
        expect(!QTApplicationHasIdentity(fixtureApp, originalFileIdentity.st_dev, originalFileIdentity.st_ino), @"app symlink cannot restore even when it targets original inode");
        NSURL *parentAlias = [fixture URLByAppendingPathComponent:@"ParentAlias"];
        expect([files createSymbolicLinkAtURL:parentAlias withDestinationURL:fixture error:NULL], @"parent alias fixture created");
        expect(!QTApplicationHasIdentity([parentAlias URLByAppendingPathComponent:@"Preserved.app"], originalFileIdentity.st_dev, originalFileIdentity.st_ino), @"parent-component symlink cannot restore");
        NSURL *preservedInfo = [preserved URLByAppendingPathComponent:@"Contents/Info.plist"];
        expect([@{@"CFBundleIdentifier": @"com.example.competitor"} writeToURL:preservedInfo atomically:YES], @"original directory metadata replaced");
        expect(!QTApplicationHasIdentity(preserved, originalFileIdentity.st_dev, originalFileIdentity.st_ino), @"same inode with wrong bundle ID cannot restore");
        expect([files removeItemAtURL:fixture error:NULL], @"isolated identity fixtures removed");

        NSError *error = nil;
        expect(!QTValidateSignedPayload([NSURL URLWithString:@"https://example.com/Ztype.app"], &error) && error != nil,
               @"payload validation rejects remote URL");
        error = nil;
        expect(!QTValidateSignedPayload([NSURL fileURLWithPath:@"/does-not-exist/Ztype.app"], &error) && error != nil,
               @"payload validation fails closed for nonexistent bundle");
        if (argc > 1) {
            error = nil;
            expect(!QTValidateSignedPayload([NSURL fileURLWithPath:[NSString stringWithUTF8String:argv[1]]], &error) && error != nil,
                   @"ad-hoc development payload must not satisfy Developer ID requirement");
        }
        printf("PASS: %lu isolated installer system policy assertions; no source changes or process termination.\n", (unsigned long)assertions);
    }
    return 0;
}
