// Pure installer activation fixtures. Every TIS/LS/process API is replaced
// inside this executable; it never registers, switches, launches or terminates
// a real input method. HOME is not changed; NSHomeDirectory is substituted.
#import <Cocoa/Cocoa.h>
#import <Carbon/Carbon.h>
#import <Security/Security.h>
#import <libproc.h>
#import <sys/proc_info.h>
#import <unistd.h>
#import <fcntl.h>
#import <sys/stat.h>

@interface QTActivationTestApplication : NSObject
@property(nonatomic, getter=isTerminated) BOOL terminated;
@property(nonatomic, getter=isFinishedLaunching) BOOL finishedLaunching;
@property(nonatomic, copy) NSString *bundleIdentifier;
@property(nonatomic, copy) NSString *localizedName;
@property(nonatomic, strong) NSURL *bundleURL;
@property(nonatomic, strong) NSURL *executableURL;
@property(nonatomic) pid_t processIdentifier;
+ (NSArray *)runningApplicationsWithBundleIdentifier:(NSString *)identifier;
+ (instancetype)runningApplicationWithProcessIdentifier:(pid_t)pid;
- (BOOL)terminate;
- (BOOL)forceTerminate;
@end
@interface QTActivationTestWorkspace : NSObject
+ (instancetype)sharedWorkspace;
// A private center: tests post fake "application terminated" notifications.
@property(nonatomic, readonly) NSNotificationCenter *notificationCenter;
- (BOOL)openURL:(NSURL *)url;
@end

static NSString *testHome;
static NSURL *testApplication;
static NSMutableArray<NSMutableDictionary *> *testAllSources;
static NSArray *testEnabledOverride;
static BOOL testAllListNull;
static BOOL testEnabledListNull;
static id testSelected;
static BOOL testHonorsSelection;
static OSStatus testLSStatus;
static OSStatus testRegisterStatus;
static OSStatus testParentEnableStatus;
static OSStatus testModeEnableStatus;
static OSStatus testSelectStatus;
static NSUInteger testLSRequests;
static NSUInteger testRegisterRequests;
static NSUInteger testAllReads;
static NSUInteger testEnabledReads;
static NSUInteger testSelections;
static NSMutableDictionary<NSString *, NSNumber *> *testEnables;
static NSMutableDictionary<NSString *, NSNumber *> *testDisables;
static BOOL testSignatureValid;
static NSUInteger testSignatureChecks;
static NSURL *testLastSignatureURL;
static NSInteger testParentEnableDelay;
static NSInteger testModeEnableDelay;
static NSInteger testParentApplyAtPump;
static NSInteger testModeApplyAtPump;
static BOOL testParentObservedEnabled;
static BOOL testModeRequestedAfterConfirmedParent;
static CFAbsoluteTime testClock;
static NSUInteger testPumps;
static NSUInteger testAssertions;
static void (*testBeforeSourceList)(Boolean includeAll);
static NSUInteger testFinalSnapshotFault;
static NSArray<QTActivationTestApplication *> *testRunningApplications;
static NSMutableDictionary<NSNumber *, NSDictionary *> *testKernelProcesses;
static QTActivationTestApplication *testLaunchResult;
// #46: begin-use and warm-up run /usr/bin/open; these model that process.
static int testLaunchExitStatus;
static NSError *testLaunchSpawnError;
static NSString *testLastLaunchExecutable;
static NSArray *testLastLaunchArguments;
static BOOL testAutoCreateLaunchResult;
static NSInteger testLaunchDelayPumps;
static NSInteger testLaunchCompleteAtPump;
static void (^testLaunchCompletion)(void);
static NSUInteger testLaunchRequests;
static NSURL *testLastLaunchURL;
static BOOL testLaunchConfigurationCorrect;
static void (*testBeforeRunLoopReturn)(void);
static NSUInteger testLaunchFault;
static NSUInteger testLaunchFaultAtPump;
static BOOL testLaunchCompletionInBackground;
static NSUInteger testBackgroundCallbacks;
static NSLock *testMainQueueLock;
static dispatch_block_t testDeferredMainBlock;
static NSUInteger testDeferredMainRequests;
static NSUInteger testDeferredMainExecutions;
static BOOL testSuppressMainQueueDrain;
// Models begin-use running inside a dispatch_async(main) block (#29): GCD
// main-queue blocks are not re-entered while the run loop is pumped there,
// but CFRunLoopPerformBlock blocks still run.
static BOOL testInsideMainQueueBlock;
static BOOL testDeferredIsMainQueue;
// The launched process is not (yet) visible to NSRunningApplication.
static BOOL testLaunchNotListed;
static NSInteger testListLaunchAtPump;
// #34 / #35 fixtures: ordered log of quit / kill / unlink / open requests,
// the user's AppleEnabledThirdPartyInputSources, the per-user cache folder,
// the administrator prompt outcome and the root-side identity.
static NSMutableArray<NSString *> *testEvents;
static BOOL testSettingsIgnoresQuit;
static id testThirdPartyPreference;
static NSUInteger testPreferenceReads;
static NSString *testUserCacheDirectory;

static NSString *const TestBundleID = @"org.quiettype.inputmethod.QuietType";
static NSString *const TestModeID = @"org.quiettype.inputmethod.QuietType.pinyin";

@implementation QTActivationTestApplication
+ (NSArray *)runningApplicationsWithBundleIdentifier:(NSString *)identifier {
    NSMutableArray *result = [NSMutableArray array];
    for (QTActivationTestApplication *application in testRunningApplications)
        if ([application.bundleIdentifier isEqual:identifier]) [result addObject:application];
    return result;
}
+ (instancetype)runningApplicationWithProcessIdentifier:(pid_t)pid {
    for (QTActivationTestApplication *application in testRunningApplications)
        if (application.processIdentifier == pid) return application;
    return nil;
}
- (BOOL)terminate {
    // Only the fake System Settings may be quit (#34 add-list refresh).
    if (![self.bundleIdentifier isEqual:@"com.apple.systempreferences"]) abort();
    [testEvents addObject:@"quit:com.apple.systempreferences"];
    if (!testSettingsIgnoresQuit) self.terminated = YES;
    return YES;
}
- (BOOL)forceTerminate {
    if (![self.bundleIdentifier isEqual:@"com.apple.systempreferences"]) abort();
    [testEvents addObject:@"forceQuit:com.apple.systempreferences"];
    self.terminated = YES;
    return YES;
}
@end

static QTActivationTestApplication *TestNewApplication(NSURL *url, pid_t pid, BOOL finished) {
    QTActivationTestApplication *application = [QTActivationTestApplication new];
    application.bundleIdentifier = TestBundleID;
    application.bundleURL = url;
    application.executableURL = [url URLByAppendingPathComponent:@"Contents/MacOS/QuietType"];
    application.processIdentifier = pid;
    application.finishedLaunching = finished;
    return application;
}
static void TestRecordKernelProcess(QTActivationTestApplication *application) {
    struct proc_bsdinfo info = {0};
    info.pbi_pid = (uint32_t)application.processIdentifier;
    info.pbi_uid = info.pbi_ruid = info.pbi_svuid = getuid();
    info.pbi_start_tvsec = 123456;
    info.pbi_start_tvusec = 789;
    testKernelProcesses[@(application.processIdentifier)] = @{@"info": [NSData dataWithBytes:&info length:sizeof(info)],
                                                             @"path": application.executableURL.path};
}
__attribute__((unused)) static void TestDispatchAsync(dispatch_queue_t queue, dispatch_block_t block) {
    // Background work really runs off main; only
    // the hop back to main is deferred until the fake run loop is pumped.
    if (queue != dispatch_get_main_queue()) { dispatch_async(queue, block); return; }
    if (NSThread.isMainThread) abort();
    [testMainQueueLock lock];
    if (testDeferredMainBlock) abort();
    testDeferredMainBlock = [block copy];
    testDeferredIsMainQueue = YES;
    testDeferredMainRequests++;
    [testMainQueueLock unlock];
}
static void TestPerformBlock(CFRunLoopRef loop, CFTypeRef mode, void (^block)(void)) {
    if (loop != CFRunLoopGetMain() || !CFEqual(mode, kCFRunLoopDefaultMode)) abort();
    [testMainQueueLock lock];
    if (testDeferredMainBlock) abort();
    testDeferredMainBlock = [block copy];
    testDeferredIsMainQueue = NO;
    testDeferredMainRequests++;
    [testMainQueueLock unlock];
}
static void TestWakeUp(CFRunLoopRef loop) { if (loop != CFRunLoopGetMain()) abort(); }
static void TestDeliverLaunchCompletion(void) {
    if (!testLaunchCompletion) abort();
    if (!testLaunchCompletionInBackground) { testLaunchCompletion(); return; }
    dispatch_group_t group = dispatch_group_create();
    dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        if (NSThread.isMainThread) abort();
        testLaunchCompletion();
    });
    if (dispatch_group_wait(group, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)) != 0) abort();
    testBackgroundCallbacks++;
}
@implementation QTActivationTestWorkspace
+ (instancetype)sharedWorkspace { static id workspace; if (!workspace) workspace = [self new]; return workspace; }
- (NSNotificationCenter *)notificationCenter {
    static NSNotificationCenter *center;
    if (!center) center = [NSNotificationCenter new];
    return center;
}
- (BOOL)openURL:(NSURL *)url {
    [testEvents addObject:[@"open:" stringByAppendingString:url.absoluteString]];
    return YES;
}
@end

static NSString *TestSourceID(id source) { return source[(__bridge NSString *)kTISPropertyInputSourceID]; }
static BOOL TestSourceFlag(id source, CFStringRef property) {
    CFTypeRef value = (__bridge CFTypeRef)source[(__bridge NSString *)property];
    return value && CFGetTypeID(value) == CFBooleanGetTypeID() && CFBooleanGetValue(value);
}
static NSMutableDictionary *TestFind(NSString *identifier) {
    for (NSMutableDictionary *source in testAllSources)
        if ([TestSourceID(source) isEqual:identifier]) return source;
    return nil;
}
static void TestApplyScheduledFlags(void) {
    if (testParentApplyAtPump >= 0 && (NSInteger)testPumps >= testParentApplyAtPump) {
        TestFind(TestBundleID)[(__bridge NSString *)kTISPropertyInputSourceIsEnabled] = @YES;
        testParentApplyAtPump = -1;
    }
    if (testModeApplyAtPump >= 0 && (NSInteger)testPumps >= testModeApplyAtPump) {
        TestFind(TestModeID)[(__bridge NSString *)kTISPropertyInputSourceIsEnabled] = @YES;
        testModeApplyAtPump = -1;
    }
}
static NSString *TestHomeDirectory(void) {
    if (!testHome.length) abort();
    return testHome;
}
static void *TestSourceProperty(TISInputSourceRef source, CFStringRef key) {
    return (__bridge void *)((__bridge NSDictionary *)source)[(__bridge NSString *)key];
}
static CFArrayRef TestSourceList(CFDictionaryRef properties, Boolean includeAll) {
    if (includeAll) testAllReads++;
    else testEnabledReads++;
    if (testBeforeSourceList) testBeforeSourceList(includeAll);
    TestApplyScheduledFlags();
    if (includeAll) {
        if (testAllListNull) return NULL;
        if (TestSourceFlag(TestFind(TestBundleID), kTISPropertyInputSourceIsEnabled))
            testParentObservedEnabled = YES;
    } else {
        if (testEnabledListNull) return NULL;
    }
    NSArray *sourceList = !includeAll && testEnabledOverride ? testEnabledOverride : testAllSources;
    NSMutableArray *result = [NSMutableArray array];
    NSString *bundleFilter = ((__bridge NSDictionary *)properties)[(__bridge NSString *)kTISPropertyBundleID];
    BOOL parentEnabled = TestSourceFlag(TestFind(TestBundleID), kTISPropertyInputSourceIsEnabled);
    for (NSDictionary *source in sourceList) {
        if (bundleFilter && ![source[(__bridge NSString *)kTISPropertyBundleID] isEqual:bundleFilter]) continue;
        if (!includeAll && !testEnabledOverride) {
            if (!TestSourceFlag(source, kTISPropertyInputSourceIsEnabled)) continue;
            // A mode can remember IsEnabled while the disabled parent gates it.
            if ([TestSourceID(source) isEqual:TestModeID] && !parentEnabled) continue;
        }
        [result addObject:source];
    }
    return CFBridgingRetain(result);
}
static OSStatus TestLSRegister(CFURLRef location, Boolean update) {
    (void)update;
    if (![(__bridge NSURL *)location isEqual:testApplication]) abort();
    testLSRequests++;
    return testLSStatus;
}
static OSStatus TestRegister(CFURLRef location) {
    if (![(__bridge NSURL *)location isEqual:testApplication]) abort();
    testRegisterRequests++;
    return testRegisterStatus;
}
static OSStatus TestEnable(TISInputSourceRef reference) {
    id source = (__bridge id)reference;
    NSString *identifier = TestSourceID(source);
    if (!([identifier isEqual:TestBundleID] || [identifier isEqual:TestModeID])) abort();
    testEnables[identifier] = @([testEnables[identifier] unsignedIntegerValue] + 1);
    BOOL parent = [identifier isEqual:TestBundleID];
    if (!parent) testModeRequestedAfterConfirmedParent &= testParentObservedEnabled;
    OSStatus status = parent ? testParentEnableStatus : testModeEnableStatus;
    NSInteger delay = parent ? testParentEnableDelay : testModeEnableDelay;
    if (status == noErr && delay >= 0) {
        if (parent) testParentApplyAtPump = (NSInteger)testPumps + delay;
        else testModeApplyAtPump = (NSInteger)testPumps + delay;
    }
    return status;
}
static OSStatus TestDisable(TISInputSourceRef reference) {
    id source = (__bridge id)reference;
    NSString *identifier = TestSourceID(source);
    if (!([identifier isEqual:TestBundleID] || [identifier isEqual:TestModeID])) abort();
    testDisables[identifier] = @([testDisables[identifier] unsignedIntegerValue] + 1);
    TestFind(identifier)[(__bridge NSString *)kTISPropertyInputSourceIsEnabled] = @NO;
    return noErr;
}
static OSStatus TestSelect(TISInputSourceRef reference) {
    testSelections++;
    if (testHonorsSelection && testSelectStatus == noErr) testSelected = (__bridge id)reference;
    return testSelectStatus;
}
static TISInputSourceRef TestCurrentSource(void) { return (TISInputSourceRef)CFBridgingRetain(testSelected); }
static CFAbsoluteTime TestClock(void) { return testClock; }
static SInt32 TestRunLoop(CFRunLoopMode mode, CFTimeInterval seconds, Boolean once) {
    (void)mode; (void)once;
    testClock += seconds;
    testPumps++;
    TestApplyScheduledFlags();
    if (testListLaunchAtPump >= 0 && (NSInteger)testPumps >= testListLaunchAtPump && testLaunchResult) {
        testListLaunchAtPump = -1;
        testRunningApplications = @[testLaunchResult];
        if (!testKernelProcesses[@(testLaunchResult.processIdentifier)]) TestRecordKernelProcess(testLaunchResult);
    }
    if (testLaunchCompleteAtPump >= 0 && (NSInteger)testPumps >= testLaunchCompleteAtPump) {
        testLaunchCompleteAtPump = -1;
        TestDeliverLaunchCompletion();
    }
    [testMainQueueLock lock];
    dispatch_block_t deferred = testSuppressMainQueueDrain ||
        (testInsideMainQueueBlock && testDeferredIsMainQueue) ? nil : testDeferredMainBlock;
    if (deferred) testDeferredMainBlock = nil;
    [testMainQueueLock unlock];
    if (deferred) {
        if (!NSThread.isMainThread) abort();
        testDeferredMainExecutions++;
        deferred();
    }
    if (testBeforeRunLoopReturn) testBeforeRunLoopReturn();
    return kCFRunLoopRunTimedOut;
}
static int TestProcInfo(int pid, int flavor, uint64_t arg, void *buffer, int size) {
    (void)flavor; (void)arg;
    NSData *info = testKernelProcesses[@(pid)][@"info"];
    if (!info) { errno = ESRCH; return 0; }
    if (size != (int)info.length) abort();
    memcpy(buffer, info.bytes, info.length);
    return (int)info.length;
}
static int TestProcPath(int pid, void *buffer, uint32_t size) {
    NSString *path = testKernelProcesses[@(pid)][@"path"];
    if (!path) { errno = ESRCH; return 0; }
    return (int)strlcpy(buffer, path.fileSystemRepresentation, size);
}
static int TestProcList(uint32_t type, uint32_t typeInfo, void *buffer, int size) {
    (void)type; (void)typeInfo;
    NSUInteger count = MAX((NSUInteger)1, testKernelProcesses.count);
    int bytes = (int)(count * sizeof(pid_t));
    if (!buffer) return bytes;
    if (size < bytes) abort();
    memset(buffer, 0, (size_t)bytes);
    NSUInteger index = 0;
    for (NSNumber *pid in testKernelProcesses) ((pid_t *)buffer)[index++] = pid.intValue;
    return bytes;
}

// Real-system effects that must never escape the fixture: signals,
// LaunchServices lookups and the lsregister tool.
static NSMutableArray<NSNumber *> *testKills;
static NSMutableArray<NSArray *> *testTaskArguments;
static int TestKill(pid_t pid, int signal) {
    if (!testKernelProcesses[@(pid)]) abort();
    [testEvents addObject:[NSString stringWithFormat:@"kill:%@:%d",
                           [testKernelProcesses[@(pid)][@"path"] lastPathComponent], signal]];
    [testKills addObject:@(pid)];
    [testKernelProcesses removeObjectForKey:@(pid)];
    return 0;
}
static CFArrayRef TestLSCopyApplicationURLs(CFStringRef identifier, CFErrorRef *error) {
    (void)identifier; if (error) *error = NULL;
    return CFBridgingRetain(@[]);
}
static Boolean TestPreferencesSynchronize(CFStringRef application) { (void)application; return true; }
static CFPropertyListRef TestPreferencesCopy(CFStringRef key, CFStringRef application) {
    if (!CFEqual(application, CFSTR("com.apple.inputsources")) || !CFEqual(key, CFSTR("AppleEnabledThirdPartyInputSources"))) abort();
    testPreferenceReads++;
    return testThirdPartyPreference ? CFBridgingRetain(testThirdPartyPreference) : NULL;
}
static size_t TestConfstr(int name, char *buffer, size_t length) {
    if (name != _CS_DARWIN_USER_CACHE_DIR || !testUserCacheDirectory) abort();
    return strlcpy(buffer, testUserCacheDirectory.fileSystemRepresentation, length) + 1;
}
static int TestUnlink(const char *path) {
    NSString *file = [NSString stringWithUTF8String:path];
    if (![file hasPrefix:testUserCacheDirectory]) abort();
    [testEvents addObject:[@"unlink:" stringByAppendingString:[file substringFromIndex:testUserCacheDirectory.length]]];
    return unlink(path);
}
// #9 sandboxed-app cache scan: descriptor-relative calls. Paths listed in
// testForeignPaths are reported as owned by another user (a real chown needs
// root); deletion outside the fake cache folder aborts.
static NSMutableSet<NSString *> *testForeignPaths;
static NSString *TestDescriptorPath(int folder, const char *name) {
    char buffer[PATH_MAX] = {0};
    if (fcntl(folder, F_GETPATH, buffer) != 0) abort();
    return [[NSString stringWithUTF8String:buffer] stringByAppendingPathComponent:[NSString stringWithUTF8String:name]];
}
static int TestFstatat(int folder, const char *name, struct stat *entry, int flags) {
    if (flags != AT_SYMLINK_NOFOLLOW) abort();
    int result = fstatat(folder, name, entry, flags);
    if (result == 0 && [testForeignPaths containsObject:TestDescriptorPath(folder, name)]) entry->st_uid = getuid() + 1;
    return result;
}
static int TestUnlinkat(int folder, const char *name, int flags) {
    NSString *file = TestDescriptorPath(folder, name);
    if (flags != 0 || ![file hasPrefix:[testUserCacheDirectory stringByAppendingString:@"/"]]) abort();
    [testEvents addObject:[@"unlinkat:" stringByAppendingString:[file substringFromIndex:testUserCacheDirectory.length + 1]]];
    return unlinkat(folder, name, flags);
}
// No password, ever (#34 #9, user 11-02): every privileged route is a
// counted stand-in here, and the run fails if any of them is reached.
static NSUInteger testPrivilegedCalls;
__attribute__((unused)) static OSStatus TestAuthorizationCreate(const AuthorizationRights *rights, const AuthorizationEnvironment *environment,
                                                                AuthorizationFlags flags, AuthorizationRef *reference) {
    testPrivilegedCalls++; return errAuthorizationDenied;
}
__attribute__((unused)) static OSStatus TestAuthorizationCopyRights(AuthorizationRef reference, const AuthorizationRights *rights,
                                                                    const AuthorizationEnvironment *environment, AuthorizationFlags flags,
                                                                    AuthorizationRights **granted) {
    testPrivilegedCalls++; return errAuthorizationDenied;
}
__attribute__((unused)) static OSStatus TestAuthorizationExecute(AuthorizationRef reference, const char *tool, AuthorizationFlags flags,
                                                                 char *const *arguments, FILE **pipe) {
    testPrivilegedCalls++; return errAuthorizationDenied;
}
@interface QTActivationTestAppleScript : NSObject
- (instancetype)initWithSource:(NSString *)source;
@end
@implementation QTActivationTestAppleScript
- (instancetype)initWithSource:(NSString *)source { testPrivilegedCalls++; return [super init]; }
@end

@interface QTActivationTestTask : NSObject
@property(nonatomic) int terminationStatus;
@property(nonatomic) NSTaskTerminationReason terminationReason;
@property(nonatomic, strong) NSURL *executableURL;
@property(nonatomic, copy) NSArray *arguments;
@property(nonatomic, strong) id standardInput;
@property(nonatomic, strong) id standardOutput;
@property(nonatomic, strong) id standardError;
@property(nonatomic, copy) void (^terminationHandler)(QTActivationTestTask *);
- (BOOL)launchAndReturnError:(NSError **)error;
- (void)waitUntilExit;
@end
@implementation QTActivationTestTask
// #46: the installer starts Ztype only through /usr/bin/open. Record the
// exact executable and argument vector; nothing is spawned.
- (BOOL)launchOpenAndReturnError:(NSError **)error {
    testLaunchRequests++;
    testLastLaunchExecutable = self.executableURL.path;
    testLastLaunchArguments = [self.arguments copy];
    testLastLaunchURL = [self.arguments.lastObject isKindOfClass:NSString.class] ?
        [NSURL fileURLWithPath:self.arguments.lastObject] : nil;
    NSArray *expected = @[@"-g", testApplication.path];
    testLaunchConfigurationCorrect = [testLastLaunchExecutable isEqual:@"/usr/bin/open"] &&
        [testLastLaunchArguments isEqual:expected] && ![testLastLaunchArguments containsObject:@"-n"];
    if (![testLastLaunchURL.path isEqual:testApplication.path]) abort();
    if (testLaunchSpawnError) { if (error) *error = testLaunchSpawnError; return NO; }
    if (!testLaunchResult && !testLaunchExitStatus && testAutoCreateLaunchResult)
        testLaunchResult = TestNewApplication(testApplication, 500001, YES);
    if (testLaunchResult && testListLaunchAtPump < 0 && !testLaunchNotListed) {
        testRunningApplications = @[testLaunchResult];
        if (!testKernelProcesses[@(testLaunchResult.processIdentifier)]) TestRecordKernelProcess(testLaunchResult);
    }
    void (^handler)(QTActivationTestTask *) = self.terminationHandler;
    if (!handler) abort();
    __weak QTActivationTestTask *weakSelf = self;
    QTActivationTestTask *strongSelf = self;
    testLaunchCompletion = ^{
        QTActivationTestTask *task = weakSelf ?: strongSelf;
        task.terminationReason = NSTaskTerminationReasonExit;
        task.terminationStatus = testLaunchExitStatus;
        handler(task);
    };
    if (testLaunchDelayPumps == 0) TestDeliverLaunchCompletion();
    else if (testLaunchDelayPumps > 0) testLaunchCompleteAtPump = (NSInteger)testPumps + testLaunchDelayPumps;
    return YES;
}
- (BOOL)launchAndReturnError:(NSError **)error {
    if ([self.executableURL.path isEqual:@"/usr/bin/open"]) return [self launchOpenAndReturnError:error];
    if ([self.executableURL.lastPathComponent isEqual:@"open"] || [self.arguments containsObject:testApplication.path]) abort();
    if (!testTaskArguments) testTaskArguments = [NSMutableArray array];
    [testTaskArguments addObject:@[self.executableURL.path ?: @"", self.arguments ?: @[]]];
    return NO;
}
- (void)waitUntilExit {}
@end

#define NSRunningApplication QTActivationTestApplication
#define NSWorkspace QTActivationTestWorkspace
#define NSHomeDirectory TestHomeDirectory
#define proc_pidinfo TestProcInfo
#define proc_pidpath TestProcPath
#define proc_listpids TestProcList
#define LSRegisterURL TestLSRegister
#define TISGetInputSourceProperty TestSourceProperty
#define TISCreateInputSourceList TestSourceList
#define TISRegisterInputSource TestRegister
#define TISEnableInputSource TestEnable
#define TISDisableInputSource TestDisable
#define TISSelectInputSource TestSelect
#define TISCopyCurrentKeyboardInputSource TestCurrentSource
#define CFAbsoluteTimeGetCurrent TestClock
#define CFRunLoopRunInMode TestRunLoop
#define dispatch_async TestDispatchAsync
#define kill TestKill
#define CFRunLoopPerformBlock TestPerformBlock
#define CFRunLoopWakeUp TestWakeUp
#define LSCopyApplicationURLsForBundleIdentifier TestLSCopyApplicationURLs
#define NSTask QTActivationTestTask
#define CFPreferencesAppSynchronize TestPreferencesSynchronize
#define CFPreferencesCopyAppValue TestPreferencesCopy
#define confstr TestConfstr
#define unlink TestUnlink
#define fstatat TestFstatat
#define unlinkat TestUnlinkat
#define AuthorizationCreate TestAuthorizationCreate
#define AuthorizationCopyRights TestAuthorizationCopyRights
#define AuthorizationExecuteWithPrivileges TestAuthorizationExecute
#define NSAppleScript QTActivationTestAppleScript
#include "../../src/QTSandboxCacheCleaner.m"
#include "../QTInstallerSystem.m"
#undef NSRunningApplication
#undef NSWorkspace
#undef NSHomeDirectory
#undef proc_pidinfo
#undef proc_pidpath
#undef proc_listpids
#undef LSRegisterURL
#undef TISGetInputSourceProperty
#undef TISCreateInputSourceList
#undef TISRegisterInputSource
#undef TISEnableInputSource
#undef TISDisableInputSource
#undef TISSelectInputSource
#undef TISCopyCurrentKeyboardInputSource
#undef CFAbsoluteTimeGetCurrent
#undef CFRunLoopRunInMode
#undef dispatch_async
#undef kill
#undef CFRunLoopPerformBlock
#undef CFRunLoopWakeUp
#undef LSCopyApplicationURLsForBundleIdentifier
#undef NSTask
#undef CFPreferencesAppSynchronize
#undef CFPreferencesCopyAppValue
#undef confstr
#undef unlink
#undef fstatat
#undef unlinkat
#undef AuthorizationCreate
#undef AuthorizationCopyRights
#undef AuthorizationExecuteWithPrivileges
#undef NSAppleScript

// Only this test subclass accepts unsigned fixtures. Production validation is
// left intact and is not reached by activation tests.
@interface QTActivationFixtureSession : QTInstallerSession
@end
@implementation QTActivationFixtureSession
- (BOOL)validatePayload:(NSURL *)application error:(NSError **)error {
    testSignatureChecks++;
    testLastSignatureURL = application;
    if (testSignatureValid) return YES;
    if (error) *error = [NSError errorWithDomain:@"fixture.signature" code:901
                                      userInfo:@{NSLocalizedDescriptionKey: @"fixture signature rejected"}];
    return NO;
}
@end

static void Expect(BOOL condition, NSString *message) {
    if (!condition) { fprintf(stderr, "FAIL: %s\n", message.UTF8String); exit(1); }
    testAssertions++;
}
static NSMutableDictionary *TestOwnSource(BOOL parent, BOOL enabled) {
    return [@{(__bridge NSString *)kTISPropertyBundleID: TestBundleID,
              (__bridge NSString *)kTISPropertyInputSourceID: parent ? TestBundleID : TestModeID,
              (__bridge NSString *)kTISPropertyInputSourceType:
                  (__bridge NSString *)(parent ? kTISTypeKeyboardInputMethodModeEnabled : kTISTypeKeyboardInputMode),
              (__bridge NSString *)kTISPropertyInputSourceIsEnabled: @(enabled),
              (__bridge NSString *)kTISPropertyInputSourceIsEnableCapable: @YES,
              (__bridge NSString *)kTISPropertyInputSourceIsSelectCapable: @YES} mutableCopy];
}
static NSMutableDictionary *TestABC(void) {
    return [@{(__bridge NSString *)kTISPropertyBundleID: @"com.apple.HIToolbox",
              (__bridge NSString *)kTISPropertyInputSourceID: @"com.apple.keylayout.ABC",
              (__bridge NSString *)kTISPropertyInputSourceType: (__bridge NSString *)kTISTypeKeyboardLayout,
              (__bridge NSString *)kTISPropertyInputSourceIsEnabled: @YES,
              (__bridge NSString *)kTISPropertyInputSourceIsASCIICapable: @YES,
              (__bridge NSString *)kTISPropertyInputSourceIsSelectCapable: @YES} mutableCopy];
}
static void ResetSimulation(BOOL parentEnabled, BOOL modeEnabled) {
    testAllSources = [NSMutableArray arrayWithArray:@[TestOwnSource(YES, parentEnabled), TestOwnSource(NO, modeEnabled), TestABC()]];
    testSelected = testAllSources.lastObject;
    testEnabledOverride = nil;
    testAllListNull = testEnabledListNull = NO;
    testHonorsSelection = YES;
    testLSStatus = testRegisterStatus = testParentEnableStatus = testModeEnableStatus = testSelectStatus = noErr;
    testLSRequests = testRegisterRequests = testAllReads = testEnabledReads = testSelections = 0;
    testEnables = [NSMutableDictionary dictionary];
    testDisables = [NSMutableDictionary dictionary];
    testSignatureValid = YES;
    testSignatureChecks = 0;
    testLastSignatureURL = nil;
    testParentEnableDelay = testModeEnableDelay = 0;
    testParentApplyAtPump = testModeApplyAtPump = -1;
    testParentObservedEnabled = NO;
    testModeRequestedAfterConfirmedParent = YES;
    testClock = 1000;
    testPumps = 0;
    testBeforeSourceList = NULL;
    testFinalSnapshotFault = NSNotFound;
    testRunningApplications = @[];
    testKernelProcesses = [NSMutableDictionary dictionary];
    testLaunchResult = nil;
    testLaunchExitStatus = 0;
    testLaunchSpawnError = nil;
    testLastLaunchExecutable = nil;
    testLastLaunchArguments = nil;
    testAutoCreateLaunchResult = YES;
    testLaunchDelayPumps = 0;
    testLaunchCompleteAtPump = -1;
    testLaunchCompletion = nil;
    testLaunchRequests = 0;
    testLastLaunchURL = nil;
    testLaunchConfigurationCorrect = NO;
    testBeforeRunLoopReturn = NULL;
    testLaunchFault = NSNotFound;
    testLaunchFaultAtPump = NSNotFound;
    testLaunchCompletionInBackground = NO;
    testBackgroundCallbacks = 0;
    testMainQueueLock = [NSLock new];
    testDeferredMainBlock = nil;
    testDeferredMainRequests = testDeferredMainExecutions = 0;
    testSuppressMainQueueDrain = NO;
    testInsideMainQueueBlock = NO;
    testDeferredIsMainQueue = NO;
    testLaunchNotListed = NO;
    testListLaunchAtPump = -1;
    testKills = [NSMutableArray array];
    testEvents = [NSMutableArray array];
    testSettingsIgnoresQuit = NO;
    testThirdPartyPreference = nil;
    testPreferenceReads = 0;
    testForeignPaths = [NSMutableSet set];
}
static void TestRecordSystemProcess(pid_t pid, NSString *path) {
    struct proc_bsdinfo info = {0};
    info.pbi_pid = (uint32_t)pid;
    info.pbi_uid = info.pbi_ruid = info.pbi_svuid = getuid();
    testKernelProcesses[@(pid)] = @{@"info": [NSData dataWithBytes:&info length:sizeof(info)], @"path": path};
}
static NSUInteger TestEventIndex(NSString *prefix, BOOL last) {
    NSUInteger found = NSNotFound;
    for (NSUInteger index = 0; index < testEvents.count; index++)
        if ([testEvents[index] hasPrefix:prefix]) { found = index; if (!last) break; }
    return found;
}
static QTActivationFixtureSession *CapturedSession(void) {
    QTActivationFixtureSession *session = [QTActivationFixtureSession new];
    // Register tests begin after a successful file transaction/pause; separate
    // tests below exercise the actual parent-only pause through mocked APIs.
    session.captured = YES;
    return session;
}
static NSUInteger EnableCount(NSString *identifier) { return [testEnables[identifier] unsignedIntegerValue]; }
static void ExpectReadOnly(NSString *context) {
    Expect(testLSRequests == 0 && testRegisterRequests == 0 && testEnables.count == 0 &&
           testDisables.count == 0 && testSelections == 0,
           [context stringByAppendingString:@": no registration, enable, disable, or selection requests"]);
}
static void ExpectPendingRefresh(QTActivationFixtureSession *session, NSString *message) {
    NSError *error = nil;
    Expect([session refreshInstalledInputMethod:&error] && error == nil && session.activationState == QTInstallerActivationStatePending,
           message);
    ExpectReadOnly(message);
    Expect(testLaunchRequests == 0, @"read-only Pending refresh never launches an app");
}
static void ExpectReadyRefresh(QTActivationFixtureSession *session, NSString *message) {
    NSError *error = nil;
    Expect([session refreshInstalledInputMethod:&error] && error == nil && session.activationState == QTInstallerActivationStateReady,
           message);
    ExpectReadOnly(message);
    Expect(testLaunchRequests == 0, @"read-only Ready refresh never launches an app");
}
static void TestAddSecondInstance(void) {
    if (testRunningApplications.count == 1) {
        QTActivationTestApplication *second = TestNewApplication(testApplication, 500002, YES);
        testRunningApplications = [testRunningApplications arrayByAddingObject:second];
        TestRecordKernelProcess(second);
    }
}
static void TestMakeForeignOwner(void) {
    for (QTActivationTestApplication *application in testRunningApplications) {
        NSMutableDictionary *record = [testKernelProcesses[@(application.processIdentifier)] mutableCopy];
        if (!record) continue;
        struct proc_bsdinfo info = {0};
        [record[@"info"] getBytes:&info length:sizeof(info)];
        if (info.pbi_uid == getuid() + 1) continue;
        info.pbi_uid = info.pbi_ruid = info.pbi_svuid = getuid() + 1;
        record[@"info"] = [NSData dataWithBytes:&info length:sizeof(info)];
        testKernelProcesses[@(application.processIdentifier)] = record;
    }
}
static NSError *ExpectBeginUseFailure(QTActivationFixtureSession *session, NSInteger expectedCode, NSUInteger selections, NSString *message) {
    NSError *error = nil;
    BOOL selected = [session selectInstalledInputMethod:&error];
    Expect(!selected && error.code == expectedCode,
           [NSString stringWithFormat:@"%@ (expected %ld, actual %@)", message, (long)expectedCode, error]);
    Expect(testLaunchRequests <= 1 && testSelections == selections, @"failed begin-use has no repeated launch or selection");
    Expect(testLSRequests == 0 && testRegisterRequests == 0 && !testEnables.count && !testDisables.count,
           @"failed begin-use never registers, enables, disables or terminates");
    Expect(error.userInfo[@"QTLaunchState"] != nil && ![session.lastLaunchDiagnostics[@"clientInputVerified"] boolValue],
           @"launch failure retains diagnostics and does not claim client input verified");
    Expect(testClock <= 1061 && testPumps <= 1300, @"begin-use failure has a bounded mock-clock deadline");
    NSString *description = error.localizedDescription;
    Expect(![description containsString:@"{"] && ![description containsString:@"requestStatuses"] &&
           [error.userInfo[QTDiagnosticsTextKey] containsString:@"requestStatuses"],
           @"failure text stays plain; diagnostics JSON is only in QTDiagnosticsTextKey");
    return error;
}
static void TestInjectFinalSnapshotFault(Boolean includeAll) {
    if (includeAll && testAllReads == 2) {
        if (testFinalSnapshotFault == 0) [testAllSources addObject:TestOwnSource(NO, NO)];
        if (testFinalSnapshotFault == 1) testAllListNull = YES;
        if (testFinalSnapshotFault == 2) TestFind(TestBundleID)[(__bridge NSString *)kTISPropertyInputSourceIsEnabled] = @NO;
        if (testFinalSnapshotFault == 3) TestFind(TestModeID)[(__bridge NSString *)kTISPropertyInputSourceIsSelectCapable] = @NO;
    }
    if (!includeAll && testEnabledReads == 2) {
        if (testFinalSnapshotFault == 4) testEnabledListNull = YES;
        if (testFinalSnapshotFault == 5) testEnabledOverride = @[TestFind(TestBundleID), TestFind(TestModeID), TestOwnSource(NO, NO)];
        if (testFinalSnapshotFault == 6) testEnabledOverride = @[TestFind(TestModeID)];
    }
}
static void TestApplyLaunchFault(void) {
    if (testLaunchFault == NSNotFound || testPumps < testLaunchFaultAtPump) return;
    if ((testLaunchFault == 6 || testLaunchFault == 7 || testLaunchFault == 12) && !testSelections) return;
    NSUInteger fault = testLaunchFault;
    testLaunchFault = NSNotFound;
    if (fault == 0) testLaunchResult.finishedLaunching = YES;
    if (fault == 1 || fault == 7) testLaunchResult.terminated = YES;
    if (fault == 2 || fault == 4 || fault == 10) {
        NSNumber *pid = @(testLaunchResult.processIdentifier);
        NSMutableDictionary *record = [testKernelProcesses[pid] mutableCopy];
        struct proc_bsdinfo info = {0};
        [record[@"info"] getBytes:&info length:sizeof(info)];
        if (fault == 2) info.pbi_start_tvusec++;
        if (fault == 4) info.pbi_uid++;
        record[@"info"] = [NSData dataWithBytes:&info length:sizeof(info)];
        if (fault == 10) record[@"path"] = @"/private/tmp/unrelated-fixture-executable";
        testKernelProcesses[pid] = record;
    }
    if (fault == 3) testRunningApplications = @[TestNewApplication(testApplication, testLaunchResult.processIdentifier, YES)];
    if (fault == 5) testSignatureValid = NO;
    if (fault == 6) testSelected = TestABC();
    if (fault == 8 || fault == 9) {
        QTActivationTestApplication *extra = TestNewApplication(testApplication, 500002, YES);
        TestRecordKernelProcess(extra);
        if (fault == 8) testRunningApplications = @[testLaunchResult, extra];
    }
    if (fault == 11 || fault == 12) {
        NSURL *backup = [NSURL fileURLWithPath:[testHome stringByAppendingPathComponent:@"During-Launch-Original.app"] isDirectory:YES];
        if (![NSFileManager.defaultManager moveItemAtURL:testApplication toURL:backup error:NULL] ||
            ![NSFileManager.defaultManager copyItemAtURL:backup toURL:testApplication error:NULL]) abort();
    }
}
static void WriteFixture(NSURL *application) {
    NSURL *contents = [application URLByAppendingPathComponent:@"Contents" isDirectory:YES];
    Expect([NSFileManager.defaultManager createDirectoryAtURL:contents withIntermediateDirectories:YES attributes:nil error:NULL],
           @"isolated application fixture directory created");
    NSDictionary *info = @{@"CFBundleIdentifier": TestBundleID, @"CFBundleShortVersionString": @"0.8.2",
                           @"CFBundleVersion": @"11", @"CFBundleExecutable": @"QuietType", @"CFBundleName": @"Ztype"};
    Expect([info writeToURL:[contents URLByAppendingPathComponent:@"Info.plist"] atomically:YES], @"isolated fixture metadata written");
    NSURL *executables = [contents URLByAppendingPathComponent:@"MacOS" isDirectory:YES];
    Expect([NSFileManager.defaultManager createDirectoryAtURL:executables withIntermediateDirectories:YES attributes:nil error:NULL],
           @"isolated executable directory created");
    Expect([[NSData data] writeToURL:[executables URLByAppendingPathComponent:@"QuietType"] atomically:YES], @"non-executable fixture path materialized");
}

int main(void) {
    @autoreleasepool {
        char fixtureTemplate[] = "/private/tmp/ztype-activation-fixtures-XXXXXX";
        char *fixturePath = mkdtemp(fixtureTemplate);
        Expect(fixturePath != NULL, @"unique fixture home created");
        testHome = [NSString stringWithUTF8String:fixturePath];
        testApplication = [NSURL fileURLWithPath:[testHome stringByAppendingPathComponent:@"Library/Input Methods/Ztype.app"] isDirectory:YES];
        WriteFixture(testApplication);
        testUserCacheDirectory = [testHome stringByAppendingPathComponent:@"UserCaches"];

        ResetSimulation(YES, YES);
        QTActivationFixtureSession *session = [QTActivationFixtureSession new];
        Expect(session.activationState == QTInstallerActivationStateUnknown, @"cold session starts Unknown");
        NSError *error = nil;
        Expect([session pauseExistingInputMethod:&error] && error == nil, @"parent-only pause succeeds through isolated process/source mocks");
        // Since 0.9.0 (#21) pause no longer disables sources or refuses
        // ambiguous states: it remembers them, moves typing to ABC and ends
        // running copies.
        Expect(testDisables.count == 0 && session.captured, @"pause captures state without disabling sources");
        Expect(TestSourceFlag(TestFind(TestModeID), kTISPropertyInputSourceIsEnabled) &&
               TestSourceFlag(TestFind(TestBundleID), kTISPropertyInputSourceIsEnabled), @"pause preserves enabled preferences");
        Expect(testSelections == 1 && [TestSourceID(testSelected) isEqual:@"com.apple.keylayout.ABC"], @"pause selects only fixture ABC source");

        ResetSimulation(NO, NO);
        testParentEnableDelay = 2;
        testModeEnableDelay = 2;
        session = CapturedSession();
        error = nil;
        Expect([session registerAndEnableApplication:testApplication error:&error] && !error, @"delayed parent and mode activation is a successful registration");
        Expect(session.activationState == QTInstallerActivationStateReady, @"both delayed flags and enabled-list confirmation reach Ready");
        Expect(testLSRequests == 1 && testRegisterRequests == 1, @"registration requests each issued once");
        Expect(EnableCount(TestBundleID) == 1 && EnableCount(TestModeID) == 1, @"each source enable request is issued at most once");
        Expect(testModeRequestedAfterConfirmedParent && testPumps >= 4, @"mode is enabled only after observing delayed parent enable");
        Expect(testSelections == 0 && testDisables.count == 0, @"registration never selects or disables a source");
        Expect(testSignatureChecks >= 1 && [testLastSignatureURL isEqual:testApplication], @"registration uses override seam for exact installed bundle validation");

        ResetSimulation(NO, YES);
        testParentEnableDelay = 2;
        session = CapturedSession();
        error = nil;
        Expect([session registerAndEnableApplication:testApplication error:&error] && !error && session.activationState == QTInstallerActivationStateReady,
               @"remembered mode preference becomes Ready after parent confirmation");
        Expect(EnableCount(TestBundleID) == 1 && EnableCount(TestModeID) == 0, @"already-enabled mode is not enabled again");

        ResetSimulation(NO, NO);
        testParentEnableDelay = -1;
        session = CapturedSession();
        error = nil;
        Expect([session registerAndEnableApplication:testApplication error:&error] && !error && session.activationState == QTInstallerActivationStatePending,
               @"parent noErr without sticky enabled state is Pending success");
        Expect(EnableCount(TestBundleID) == 1 && EnableCount(TestModeID) == 0, @"unconfirmed parent never triggers mode enable or parent retries");
        Expect(testClock < 1010 && testPumps < 200, @"parent notification wait has a finite deadline");

        ResetSimulation(YES, NO);
        testModeEnableDelay = -1;
        session = CapturedSession();
        error = nil;
        Expect([session registerAndEnableApplication:testApplication error:&error] && !error && session.activationState == QTInstallerActivationStatePending,
               @"mode noErr without sticky state is Pending rather than a hard transaction error");
        Expect(EnableCount(TestBundleID) == 0 && EnableCount(TestModeID) == 1 && testClock < 1010,
               @"pending mode is requested once with bounded wait");
        Expect(session.registrationSummary.length > 0 && session.registrationDiagnostics.length > 0,
               @"Pending result retains user guidance and copyable diagnostics");

        for (NSUInteger failure = 0; failure < 4; failure++) {
            ResetSimulation(NO, NO);
            if (failure == 0) testLSStatus = -101;
            if (failure == 1) testRegisterStatus = -102;
            if (failure == 2) testParentEnableStatus = -103;
            if (failure == 3) testModeEnableStatus = -104;
            session = CapturedSession();
            error = nil;
            Expect(![session registerAndEnableApplication:testApplication error:&error] && error != nil,
                   [NSString stringWithFormat:@"hard API failure %lu returns NO plus NSError", (unsigned long)failure]);
            Expect(session.activationState == QTInstallerActivationStateUnknown, @"hard API failure cannot advertise Ready");
            Expect(testSelections == 0, @"hard registration failure never selects input source");
            Expect(EnableCount(TestBundleID) <= 1 && EnableCount(TestModeID) <= 1, @"hard failure does not retry enable requests");
            NSDictionary *diagnostic = [NSJSONSerialization JSONObjectWithData:[session.registrationDiagnostics dataUsingEncoding:NSUTF8StringEncoding]
                                                                       options:0 error:NULL];
            NSString *key = @[@"launchServices", @"register", @"enableParent", @"enableMode"][failure];
            Expect([diagnostic[@"requestStatuses"][key] integerValue] == -101 - (NSInteger)failure && error.userInfo[@"QTRegistrationState"] != nil,
                   @"hard API error preserves exact status in copyable registration diagnostic");
        }

        ResetSimulation(YES, YES);
        testSignatureValid = NO;
        session = CapturedSession();
        error = nil;
        Expect(![session registerAndEnableApplication:testApplication error:&error] && error != nil &&
               session.activationState == QTInstallerActivationStateUnknown, @"signature failure is a hard registration refusal");
        ExpectReadOnly(@"signature-rejected registration");
        for (NSUInteger unsafeFlag = 0; unsafeFlag < 7; unsafeFlag++) {
            ResetSimulation(unsafeFlag >= 2, NO);
            if (unsafeFlag == 0) TestFind(TestBundleID)[(__bridge NSString *)kTISPropertyInputSourceIsEnabled] = @"unknown";
            if (unsafeFlag == 1) TestFind(TestBundleID)[(__bridge NSString *)kTISPropertyInputSourceIsEnableCapable] = @"unknown";
            if (unsafeFlag == 2) TestFind(TestModeID)[(__bridge NSString *)kTISPropertyInputSourceIsEnabled] = @"unknown";
            if (unsafeFlag == 3) TestFind(TestModeID)[(__bridge NSString *)kTISPropertyInputSourceIsEnableCapable] = @"unknown";
            if (unsafeFlag == 4) TestFind(TestModeID)[(__bridge NSString *)kTISPropertyInputSourceType] = (__bridge NSString *)kTISTypeKeyboardLayout;
            if (unsafeFlag == 5) TestFind(TestModeID)[(__bridge NSString *)kTISPropertyInputSourceIsEnableCapable] = @NO;
            if (unsafeFlag == 6) {
                TestFind(TestBundleID)[(__bridge NSString *)kTISPropertyInputSourceIsEnabled] = @NO;
                TestFind(TestBundleID)[(__bridge NSString *)kTISPropertyInputSourceIsEnableCapable] = @NO;
            }
            session = CapturedSession();
            error = nil;
            Expect([session registerAndEnableApplication:testApplication error:&error] && !error && session.activationState == QTInstallerActivationStatePending,
                   [NSString stringWithFormat:@"unconfirmed enable capability/state %lu is Pending", (unsigned long)unsafeFlag]);
            Expect(testEnables.count == 0 && testSelections == 0, @"unknown flags or wrong type never permit enable or select requests");
        }
        for (id capability in @[@NO, @"unknown"]) {
            ResetSimulation(YES, NO);
            TestFind(TestBundleID)[(__bridge NSString *)kTISPropertyInputSourceIsEnableCapable] = capability;
            session = CapturedSession();
            error = nil;
            Expect([session registerAndEnableApplication:testApplication error:&error] && !error && session.activationState == QTInstallerActivationStateReady,
                   @"enabled parent with unneeded enable capability still permits enabling eligible mode");
            Expect(EnableCount(TestBundleID) == 0 && EnableCount(TestModeID) == 1, @"only the disabled eligible mode receives an enable request");
        }

        for (NSUInteger absent = 0; absent < 4; absent++) {
            ResetSimulation(YES, YES);
            if (absent == 0) testAllListNull = YES;
            if (absent == 1) testEnabledListNull = YES;
            if (absent == 2) [testAllSources removeObject:TestFind(TestBundleID)];
            if (absent == 3) [testAllSources removeObject:TestFind(TestModeID)];
            session = CapturedSession();
            error = nil;
            Expect([session registerAndEnableApplication:testApplication error:&error] && !error && session.activationState == QTInstallerActivationStatePending,
                   [NSString stringWithFormat:@"unconfirmed enumeration or missing source %lu remains Pending success", (unsigned long)absent]);
            Expect(testLSRequests == 1 && testRegisterRequests == 1 && testSelections == 0,
                   @"missing source does not turn successful registration requests into selection");
            Expect(testClock < 1010 && testPumps < 200, @"missing source notification wait is bounded");
        }

        ResetSimulation(YES, YES);
        session = [QTActivationFixtureSession new];
        error = nil;
        Expect([session refreshInstalledInputMethod:&error] && !error && session.activationState == QTInstallerActivationStateReady,
               @"cold refresh adopts valid fixed-path Ztype and confirms Ready");
        Expect([testLastSignatureURL isEqual:testApplication] && [session.installedApplication isEqual:testApplication],
               @"cold refresh pins only current user's fixed Ztype path");
        ExpectReadOnly(@"cold Ready refresh");

        for (NSUInteger unknown = 0; unknown < 7; unknown++) {
            ResetSimulation(YES, YES);
            if (unknown == 0) testAllListNull = YES;
            if (unknown == 1) testEnabledListNull = YES;
            if (unknown == 2) testAllSources = [NSMutableArray arrayWithObject:TestABC()];
            if (unknown == 3) [testAllSources removeObject:TestFind(TestBundleID)];
            if (unknown == 4) [testAllSources removeObject:TestFind(TestModeID)];
            if (unknown == 5) testEnabledOverride = @[];
            if (unknown == 6) testEnabledOverride = @[TestFind(TestBundleID)];
            ExpectPendingRefresh(session, [NSString stringWithFormat:@"read-only refresh uncertainty %lu is Pending", (unsigned long)unknown]);
        }

        NSArray *flagProperties = @[(__bridge NSString *)kTISPropertyInputSourceIsEnabled,
                                    (__bridge NSString *)kTISPropertyInputSourceIsEnableCapable,
                                    (__bridge NSString *)kTISPropertyInputSourceIsSelectCapable];
        for (NSUInteger parent = 0; parent < 2; parent++) {
            for (NSUInteger flag = 0; flag < flagProperties.count; flag++) {
                if (parent && flag == 2) continue; // Parent selection is not required by SDK.
                for (id bad in @[@NO, @"unknown", @1, NSNull.null]) {
                    ResetSimulation(YES, YES);
                    NSMutableDictionary *source = TestFind(parent ? TestBundleID : TestModeID);
                    if (bad == NSNull.null) [source removeObjectForKey:flagProperties[flag]];
                    else source[flagProperties[flag]] = bad;
                    NSString *message = [NSString stringWithFormat:@"%@ %@=%@", parent ? @"parent" : @"mode", flagProperties[flag], bad];
                    if (flag == 1) ExpectReadyRefresh(session, [message stringByAppendingString:@" does not block already-enabled Ready"]);
                    else ExpectPendingRefresh(session, [message stringByAppendingString:@" cannot be Ready"]);
                }
            }
            ResetSimulation(YES, YES);
            TestFind(parent ? TestBundleID : TestModeID)[(__bridge NSString *)kTISPropertyInputSourceType] = (__bridge NSString *)kTISTypeKeyboardLayout;
            ExpectPendingRefresh(session, parent ? @"wrong parent type is Pending" : @"wrong mode type is Pending");
        }
        ResetSimulation(YES, YES);
        [testAllSources addObject:TestOwnSource(NO, NO)];
        ExpectPendingRefresh(session, @"duplicate mode with disabled record cannot be Ready");
        ResetSimulation(YES, YES);
        NSMutableDictionary *duplicateParent = TestOwnSource(YES, YES);
        [duplicateParent removeObjectForKey:(__bridge NSString *)kTISPropertyInputSourceIsEnabled];
        [testAllSources addObject:duplicateParent];
        ExpectPendingRefresh(session, @"duplicate parent with unknown enabled state cannot be Ready");
        ResetSimulation(YES, YES);
        NSMutableDictionary *wrongMode = [TestFind(TestModeID) mutableCopy];
        wrongMode[(__bridge NSString *)kTISPropertyBundleID] = @"com.example.unrelated";
        [testAllSources removeObject:TestFind(TestModeID)];
        [testAllSources addObject:wrongMode];
        ExpectPendingRefresh(session, @"matching mode ID from another bundle cannot satisfy Ready");
        ResetSimulation(YES, YES);
        NSMutableDictionary *disabledEnabledRow = TestOwnSource(NO, NO);
        testEnabledOverride = @[TestFind(TestBundleID), disabledEnabledRow];
        ExpectPendingRefresh(session, @"enabled enumeration still requires mode's actual enabled flag");

        ResetSimulation(YES, YES);
        error = nil;
        Expect([session refreshInstalledInputMethod:&error] && session.activationState == QTInstallerActivationStateReady, @"valid app can return from Pending to Ready");
        testSignatureValid = NO;
        error = nil;
        Expect(![session refreshInstalledInputMethod:&error] && error != nil && session.activationState == QTInstallerActivationStateUnknown,
               @"signature failure invalidates cached Ready state");
        ExpectReadOnly(@"signature failure refresh");

        ResetSimulation(YES, YES);
        session = [QTActivationFixtureSession new];
        error = nil;
        Expect([session refreshInstalledInputMethod:&error] && session.activationState == QTInstallerActivationStateReady, @"replacement test pins original fixture directory");
        NSURL *preserved = [NSURL fileURLWithPath:[testHome stringByAppendingPathComponent:@"Original-Ztype.app"] isDirectory:YES];
        Expect([NSFileManager.defaultManager moveItemAtURL:testApplication toURL:preserved error:NULL], @"pinned directory retained outside install path");
        WriteFixture(testApplication);
        error = nil;
        Expect(![session refreshInstalledInputMethod:&error] && error != nil && session.activationState == QTInstallerActivationStateUnknown,
               @"same-path same-ID replacement inode invalidates refresh");
        ExpectReadOnly(@"identity replacement refresh");

        ResetSimulation(YES, YES);
        session = [QTActivationFixtureSession new];
        error = nil;
        Expect([session refreshInstalledInputMethod:&error] && session.activationState == QTInstallerActivationStateReady, @"selection test first sees Ready");
        ResetSimulation(YES, NO);
        error = nil;
        Expect(![session selectInstalledInputMethod:&error] && error != nil && session.activationState == QTInstallerActivationStatePending,
               @"selection performs fresh read and rejects stale Ready after source becomes disabled");
        ExpectReadOnly(@"stale Ready selection rejection");
        for (NSUInteger finalFault = 0; finalFault < 7; finalFault++) {
            ResetSimulation(YES, YES);
            testBeforeSourceList = TestInjectFinalSnapshotFault;
            testFinalSnapshotFault = finalFault;
            session = [QTActivationFixtureSession new];
            error = nil;
            BOOL selected = [session selectInstalledInputMethod:&error];
            Expect(!selected && error != nil && session.activationState == QTInstallerActivationStatePending,
                   [NSString stringWithFormat:@"post-refresh selection snapshot fault %lu is refused (state=%ld error=%@ diagnostic=%@)",
                    (unsigned long)finalFault, (long)session.activationState, error, session.registrationDiagnostics]);
            Expect(testAllReads >= 2 && testEnabledReads >= 2, @"selection rechecks both complete groups after initial Ready refresh");
            ExpectReadOnly(@"conflicting final selection snapshot");
            Expect(testLaunchRequests == 1 && [session.lastLaunchDiagnostics[@"phase"] isEqual:@"applicationLaunchConfirmed"],
                   @"selection snapshot fault is checked after verified launch and before any TIS selection");
        }
        ResetSimulation(YES, YES);
        error = nil;
        Expect([session selectInstalledInputMethod:&error] && !error && testSelections == 1 && [TestSourceID(testSelected) isEqual:TestModeID],
               @"fresh Ready confirmation permits one fixture mode selection");
        Expect(testSignatureChecks >= 1 && testAllReads >= 1 && testEnabledReads >= 1,
               @"selection validates app and refreshes both enumerations before selecting");
        Expect(testLSRequests == 0 && testRegisterRequests == 0 && !testEnables.count && !testDisables.count,
               @"selection does not register or enable anything");
        ResetSimulation(YES, YES);
        NSMutableDictionary *verifiedEnabledMode = TestOwnSource(NO, YES);
        verifiedEnabledMode[(__bridge NSString *)kTISPropertyInputSourceIsEnableCapable] = @NO;
        TestFind(TestModeID)[(__bridge NSString *)kTISPropertyInputSourceIsEnableCapable] = @NO;
        TestFind(TestBundleID)[(__bridge NSString *)kTISPropertyInputSourceIsEnableCapable] = @"unknown";
        testEnabledOverride = @[TestFind(TestBundleID), verifiedEnabledMode];
        session = [QTActivationFixtureSession new];
        error = nil;
        Expect([session selectInstalledInputMethod:&error] && !error && session.activationState == QTInstallerActivationStateReady,
               @"already-enabled sources remain selectable without enable capability");
        Expect(testSelected == verifiedEnabledMode && testSelections == 1,
               @"selection uses mode object from the same freshly verified enabled snapshot");
        Expect(testLSRequests == 0 && testRegisterRequests == 0 && !testEnables.count && !testDisables.count,
               @"selection of already-enabled sources never requests enable");
        ResetSimulation(YES, YES);
        testSignatureValid = NO;
        error = nil;
        Expect(![session selectInstalledInputMethod:&error] && error != nil && session.activationState == QTInstallerActivationStateUnknown,
               @"selection rejects app whose signature no longer validates");
        ExpectReadOnly(@"signature-rejected selection");
        Expect(testLaunchRequests == 0, @"signature rejection occurs before any launch request");

        ResetSimulation(YES, YES);
        testLaunchResult = TestNewApplication(testApplication, 500001, NO);
        testLaunchDelayPumps = 3;
        testBeforeRunLoopReturn = TestApplyLaunchFault;
        testLaunchFault = 0;
        testLaunchFaultAtPump = 6;
        session = [QTActivationFixtureSession new];
        error = nil;
        Expect([session selectInstalledInputMethod:&error] && !error, @"delayed completion and finishedLaunching are confirmed before selection");
        Expect(testLaunchRequests == 1 && [testLastLaunchURL.path isEqual:testApplication.path] && testLaunchConfigurationCorrect,
               @"#46 begin-use runs /usr/bin/open -g <installed app> once: no shell, path is one argument, no -n");
        Expect([testLastLaunchExecutable isEqual:@"/usr/bin/open"] && testLastLaunchArguments.count == 2 &&
               [testLastLaunchArguments[0] isEqual:@"-g"] &&
               [testLastLaunchArguments[1] isEqual:testApplication.path] && ![testLastLaunchArguments containsObject:@"-n"] &&
               ![testLastLaunchArguments containsObject:@"-j"],
               @"#46 open argument order is -g then the absolute path; never -j (hidden IME hides its candidate window)");
        Expect([session.lastLaunchDiagnostics[@"launchMethod"] isEqual:@"open"] &&
               [session.lastLaunchDiagnostics[@"openExitStatus"] intValue] == 0,
               @"#46 diagnostics record launchMethod=open and the open exit status");
        Expect(testSelections == 1 && testPumps >= 16 && testClock <= 1020,
               @"launch requires stable finished instance then observes one source selection");
        Expect(testSignatureChecks >= 2 && [session.lastLaunchDiagnostics[@"phase"] isEqual:@"applicationAndSelectionObserved"] &&
               ![session.lastLaunchDiagnostics[@"clientInputVerified"] boolValue],
               @"post-launch signature and observation are reported without claiming client input verification");

        ResetSimulation(YES, YES);
        QTActivationTestApplication *existing = TestNewApplication(testApplication, 500001, YES);
        testRunningApplications = @[existing];
        TestRecordKernelProcess(existing);
        session = [QTActivationFixtureSession new];
        error = nil;
        Expect([session selectInstalledInputMethod:&error] && !error && testSelections == 1, @"exact existing owned instance can be selected");
        Expect(testLaunchRequests == 0 && [session.lastLaunchDiagnostics[@"reusedRunningInstance"] boolValue],
               @"existing verified instance is reused without running open");

        ResetSimulation(YES, YES);
        testLaunchCompletionInBackground = YES;
        session = [QTActivationFixtureSession new];
        error = nil;
        Expect([session selectInstalledInputMethod:&error] && !error && testSelections == 1, @"background launch completion is accepted after main serialization");
        Expect(testBackgroundCallbacks == 1 && testDeferredMainRequests == 1 && testDeferredMainExecutions == 1 && !testDeferredMainBlock,
               @"background callback schedules exactly one main block and main pump executes it");

        // #29: after install, begin-use runs inside a dispatch_async(main)
        // block. A completion routed through the GCD main queue could never be
        // accepted there, so every fresh install timed out at 10 seconds.
        ResetSimulation(YES, YES);
        testLaunchCompletionInBackground = YES;
        testLaunchDelayPumps = 20;
        testInsideMainQueueBlock = YES;
        session = [QTActivationFixtureSession new];
        error = nil;
        Expect([session selectInstalledInputMethod:&error] && !error && testSelections == 1,
               [NSString stringWithFormat:@"#29 launch completion is accepted while begin-use runs inside a main-queue block (%@)", error]);
        Expect(testDeferredMainExecutions == 1 && testClock < 1003, @"#29 completion is accepted about one second after the request");

        ResetSimulation(YES, YES);
        testLaunchSpawnError = [NSError errorWithDomain:@"fixture.launch" code:41 userInfo:@{NSLocalizedDescriptionKey: @"fixture launch error"}];
        session = [QTActivationFixtureSession new];
        error = ExpectBeginUseFailure(session, 27, 0, @"#46 open that cannot be spawned prevents selection");
        Expect([error.userInfo[NSUnderlyingErrorKey] code] == 41 && [session.lastLaunchDiagnostics[@"errorDomain"] isEqual:@"fixture.launch"] &&
               [session.lastLaunchDiagnostics[@"phase"] isEqual:@"launchRequestFailed"] && testPumps == 0,
               @"launch failure preserves underlying error domain and code and does not wait");

        // #46: a non-zero exit from open is a failed launch, even if an
        // instance shows up; the exit status goes to diagnostics.
        for (NSNumber *listed in @[@NO, @YES]) {
            ResetSimulation(YES, YES);
            testLaunchExitStatus = 1;
            testLaunchDelayPumps = 2;
            if (listed.boolValue) testLaunchResult = TestNewApplication(testApplication, 500001, YES);
            session = [QTActivationFixtureSession new];
            error = ExpectBeginUseFailure(session, 27, 0, [NSString stringWithFormat:@"#46 open exit 1 prevents selection (listed=%@)", listed]);
            Expect([session.lastLaunchDiagnostics[@"openExitStatus"] intValue] == 1 &&
                   [session.lastLaunchDiagnostics[@"phase"] isEqual:@"launchRequestFailed"] &&
                   [session.lastLaunchDiagnostics[@"launchMethod"] isEqual:@"open"] && [error.localizedDescription containsString:@"1"] &&
                   testClock < 1001, @"#46 open failure is reported at once with its exit status");
        }

        ResetSimulation(YES, YES);
        testAutoCreateLaunchResult = NO;
        session = [QTActivationFixtureSession new];
        ExpectBeginUseFailure(session, 28, 0, @"#46 open exits 0 but no Ztype process ever appears: timeout, no selection");
        Expect([session.lastLaunchDiagnostics[@"openExitStatus"] intValue] == 0 && testClock >= 1060 && testLaunchRequests == 1,
               @"#46 a missing process waits the whole budget and open is not retried");

        // #46: open exited 0 and the exact instance is visible: no grace wait.
        ResetSimulation(YES, YES);
        session = [QTActivationFixtureSession new];
        error = nil;
        Expect([session selectInstalledInputMethod:&error] && !error && testSelections == 1 && testClock < 1002 &&
               ![session.lastLaunchDiagnostics[@"launchCompletionMissing"] boolValue],
               @"#46 open exit plus a visible exact instance continues without the grace period");

        ResetSimulation(YES, YES);
        testLaunchDelayPumps = -1;
        testLaunchNotListed = YES;
        session = [QTActivationFixtureSession new];
        __block NSUInteger waitReports = 0;
        __block NSTimeInterval lastWait = 0;
        session.launchWaitHandler = ^(NSTimeInterval elapsed) { waitReports++; lastWait = elapsed; };
        ExpectBeginUseFailure(session, 28, 0, @"missing launch completion reaches request timeout without selection");
        Expect(testClock >= 1060 && testClock < 1060.1 && testLaunchRequests == 1, @"#29 request timeout is 60 seconds and launch is not retried");
        Expect(waitReports > 100 && lastWait > 59, @"#29 the wait reports elapsed time so the window can show a slow-start hint");
        Expect([session.lastLaunchDiagnostics[@"phase"] isEqual:@"launchRequestTimedOut"], @"timeout phase recorded in diagnostics");
        NSString *timeoutDiagnostic = session.registrationDiagnostics;
        NSUInteger timeoutSignatures = testSignatureChecks;
        TestDeliverLaunchCompletion();
        Expect(testSelections == 0 && testSignatureChecks == timeoutSignatures && [session.registrationDiagnostics isEqual:timeoutDiagnostic],
               @"callback delivered after timeout has no selection, validation or diagnostic side effects");

        ResetSimulation(YES, YES);
        testLaunchCompletionInBackground = YES;
        testSuppressMainQueueDrain = YES;
        testLaunchNotListed = YES;
        session = [QTActivationFixtureSession new];
        ExpectBeginUseFailure(session, 28, 0, @"background completion queued past request deadline cannot select");
        Expect(testBackgroundCallbacks == 1 && testDeferredMainRequests == 1 && testDeferredMainExecutions == 0 && testDeferredMainBlock != nil,
               @"background completion leaves shared launch state untouched until serialized on main");
        timeoutDiagnostic = session.registrationDiagnostics;
        timeoutSignatures = testSignatureChecks;
        testSuppressMainQueueDrain = NO;
        TestRunLoop(kCFRunLoopDefaultMode, 0.05, true);
        Expect(testDeferredMainExecutions == 1 && !testDeferredMainBlock && testSelections == 0 &&
               testSignatureChecks == timeoutSignatures && [session.registrationDiagnostics isEqual:timeoutDiagnostic],
               @"late main acceptance block is ignored after timeout");

        // #29: slow first launch (security scan) completes well after the old
        // 10-second limit but inside the 60-second budget.
        for (NSNumber *seconds in @[@20, @55]) {
            ResetSimulation(YES, YES);
            testLaunchCompletionInBackground = YES;
            testLaunchDelayPumps = seconds.integerValue * 20;
            testListLaunchAtPump = testLaunchDelayPumps;
            session = [QTActivationFixtureSession new];
            error = nil;
            Expect([session selectInstalledInputMethod:&error] && !error && testSelections == 1,
                   [NSString stringWithFormat:@"#29 completion after %@ s is accepted (%@)", seconds, error]);
        }

        // #29: completion never arrives, but the exact installed instance shows
        // up; begin-use continues with it after a grace period.
        ResetSimulation(YES, YES);
        testLaunchDelayPumps = -1;
        testListLaunchAtPump = 300;
        session = [QTActivationFixtureSession new];
        error = nil;
        Expect([session selectInstalledInputMethod:&error] && !error && testSelections == 1 && [TestSourceID(testSelected) isEqual:TestModeID],
               [NSString stringWithFormat:@"#29 exact instance appearing without completion is adopted (%@)", error]);
        Expect([session.lastLaunchDiagnostics[@"launchCompletionMissing"] boolValue] && testLaunchRequests == 1 &&
               testClock >= 1020 && testClock < 1022, @"#29 adoption waits the grace period and records the missing completion");

        // A completion that arrives during the grace period is still preferred.
        ResetSimulation(YES, YES);
        testLaunchDelayPumps = 40;
        session = [QTActivationFixtureSession new];
        error = nil;
        Expect([session selectInstalledInputMethod:&error] && !error && testSelections == 1 &&
               ![session.lastLaunchDiagnostics[@"launchCompletionMissing"] boolValue], @"completion inside the grace period is used normally");

        // Adoption never relaxes identity: wrong path, two instances, or a
        // process owned by another user still fail closed without selection.
        for (NSUInteger bad = 0; bad < 4; bad++) {
            ResetSimulation(YES, YES);
            testLaunchDelayPumps = -1;
            testLaunchResult = TestNewApplication(testApplication, 500001, YES);
            testListLaunchAtPump = 20;
            NSInteger expected = 28;
            if (bad == 0) testLaunchResult.bundleURL = [NSURL fileURLWithPath:@"/private/tmp/Other-Ztype.app"];
            if (bad == 1) testLaunchResult.executableURL = [NSURL fileURLWithPath:@"/private/tmp/Other-QuietType"], expected = 29;
            if (bad == 2) testBeforeRunLoopReturn = TestAddSecondInstance;
            if (bad == 3) testBeforeRunLoopReturn = TestMakeForeignOwner, expected = 29;
            session = [QTActivationFixtureSession new];
            ExpectBeginUseFailure(session, expected, 0,
                [NSString stringWithFormat:@"#29 adopted instance case %lu keeps identity checks", (unsigned long)bad]);
        }

        for (NSUInteger badLaunch = 0; badLaunch < 6; badLaunch++) {
            ResetSimulation(YES, YES);
            testLaunchResult = TestNewApplication(testApplication, 500001, YES);
            NSInteger expectedCode = 29;
            // #46: open reports no process, so another bundle ID or path is
            // never picked up as the launched app; begin-use times out.
            if (badLaunch == 0) { testLaunchResult.bundleIdentifier = @"com.example.other"; expectedCode = 28; }
            if (badLaunch == 1) { testLaunchResult.bundleURL = [NSURL fileURLWithPath:@"/private/tmp/Other-Ztype.app"]; expectedCode = 28; }
            if (badLaunch == 2) testLaunchResult.executableURL = [NSURL fileURLWithPath:@"/private/tmp/Other-QuietType"];
            if (badLaunch == 3) {
                TestRecordKernelProcess(testLaunchResult);
                NSMutableDictionary *record = [testKernelProcesses[@500001] mutableCopy];
                struct proc_bsdinfo info = {0};
                [record[@"info"] getBytes:&info length:sizeof(info)];
                info.pbi_uid++;
                record[@"info"] = [NSData dataWithBytes:&info length:sizeof(info)];
                testKernelProcesses[@500001] = record;
            }
            // An instance that already quit is never visible as running.
            if (badLaunch == 4) { testLaunchResult.terminated = YES; expectedCode = 28; }
            if (badLaunch == 5) { testLaunchResult.finishedLaunching = NO; expectedCode = 31; }
            session = [QTActivationFixtureSession new];
            ExpectBeginUseFailure(session, expectedCode, 0,
                                  [NSString stringWithFormat:@"invalid launch result %lu prevents selection", (unsigned long)badLaunch]);
        }

        for (NSUInteger fault = 1; fault <= 12; fault++) {
            ResetSimulation(YES, YES);
            testBeforeRunLoopReturn = TestApplyLaunchFault;
            testLaunchFault = fault;
            testLaunchFaultAtPump = 2;
            session = [QTActivationFixtureSession new];
            NSInteger code = 29;
            if (fault == 1 || fault == 2 || fault == 3 || fault == 7 || fault == 12) code = 30;
            if (fault == 5) code = 901;
            if (fault == 6) code = 32;
            if (fault == 8 || fault == 9) code = 26;
            if (fault == 11) code = 25;
            ExpectBeginUseFailure(session, code, (fault == 6 || fault == 7 || fault == 12) ? 1 : 0,
                                  [NSString stringWithFormat:@"launch/selection race %lu is rejected", (unsigned long)fault]);
            if (fault == 5 || fault == 7 || fault == 11 || fault == 12)
                Expect(session.activationState == QTInstallerActivationStateUnknown, @"invalid signature, file identity or post-selection process exit clears Ready");
            if (fault == 11 || fault == 12) {
                NSURL *backup = [NSURL fileURLWithPath:[testHome stringByAppendingPathComponent:@"During-Launch-Original.app"] isDirectory:YES];
                Expect([NSFileManager.defaultManager removeItemAtURL:testApplication error:NULL] &&
                       [NSFileManager.defaultManager moveItemAtURL:backup toURL:testApplication error:NULL],
                       @"original isolated fixture restored after simulated app replacement");
            }
        }

        for (NSUInteger preflight = 0; preflight < 3; preflight++) {
            ResetSimulation(YES, YES);
            QTActivationTestApplication *other = TestNewApplication(testApplication, 500001, YES);
            if (preflight == 0) other.bundleURL = [NSURL fileURLWithPath:@"/private/tmp/Other-Ztype.app"];
            if (preflight == 0) testRunningApplications = @[other];
            if (preflight == 1) testRunningApplications = @[other, TestNewApplication(testApplication, 500002, YES)];
            if (preflight == 2) TestRecordKernelProcess(other);
            session = [QTActivationFixtureSession new];
            ExpectBeginUseFailure(session, 26, 0, @"other path, multiple instances or untracked exact PID prevents launch");
            Expect(testLaunchRequests == 0, @"unsafe preflight never launches an extra instance");
        }
        Expect(![NSFileManager.defaultManager fileExistsAtPath:[testHome stringByAppendingPathComponent:@"Library/Application Support"]],
               @"activation fixtures never create or modify a learning directory");

        // ===== #34 macOS 27: never ask to log out; add via "+"; notice it =====
        // macOS 27 as measured: the parent enable request returns noErr but
        // does nothing, and the mode reports IsEnabled=1 by Info.plist default.
        ResetSimulation(NO, YES);
        testParentEnableDelay = -1;
        testTaskArguments = [NSMutableArray array];
        session = CapturedSession();
        error = nil;
        Expect([session registerAndEnableApplication:testApplication error:&error] && !error &&
               session.activationState == QTInstallerActivationStatePending && session.sourcesListed,
               @"#34 macOS 27: listed but not added is Pending with both rows listed");
        Expect(![session.registrationSummary containsString:@"注销"] && ![session.registrationDiagnostics containsString:@"注销"],
               @"#34 no logout wording anywhere in summary or diagnostics");
        Expect(testTaskArguments.count == 0, @"#34 registration on the main thread runs no lsregister");
        NSDictionary *pendingDiagnostic = [NSJSONSerialization JSONObjectWithData:[session.registrationDiagnostics dataUsingEncoding:NSUTF8StringEncoding]
                                                                          options:0 error:NULL];
        Expect([pendingDiagnostic[@"thirdPartyEnabled"] isKindOfClass:NSArray.class] && testPreferenceReads > 0,
               @"#34 diagnostics include the user's enabled third-party list (read only)");

        ResetSimulation(NO, NO);
        [testAllSources removeObject:TestFind(TestBundleID)];
        [testAllSources removeObject:TestFind(TestModeID)];
        session = CapturedSession();
        error = nil;
        Expect([session registerAndEnableApplication:testApplication error:&error] && !error &&
               session.activationState == QTInstallerActivationStatePending && !session.sourcesListed &&
               [session.registrationSummary containsString:@"重新打开安装器"] && ![session.registrationSummary containsString:@"注销"],
               @"#34 unlisted Ztype says reopen the installer, never log out");

        // Reopened installer re-registers only when the system does not list Ztype.
        ResetSimulation(NO, NO);
        [testAllSources removeObject:TestFind(TestBundleID)];
        [testAllSources removeObject:TestFind(TestModeID)];
        session = [QTActivationFixtureSession new];
        error = nil;
        Expect([session refreshInstalledInputMethod:&error] && !session.sourcesListed, @"#34 reopened: refresh sees Ztype unlisted");
        [testAllSources addObject:TestOwnSource(YES, NO)];
        [testAllSources addObject:TestOwnSource(NO, YES)];
        [session registerInstalledAgainIfUnlisted];
        Expect(testLSRequests == 1 && testRegisterRequests == 1 && session.sourcesListed &&
               session.activationState == QTInstallerActivationStatePending,
               @"#34 reopened: unlisted Ztype is registered again as the user, then listed");
        [session registerInstalledAgainIfUnlisted];
        Expect(testLSRequests == 1 && testRegisterRequests == 1 && !testEnables.count && !testSelections,
               @"#34 reopened: a listed Ztype is not registered again, nothing enabled or selected");

        // Stale copies: retired off main before registration, counted and sampled.
        ResetSimulation(NO, YES);
        WriteFixture([testApplication.URLByDeletingLastPathComponent URLByAppendingPathComponent:@"QuietType.app"]);
        testTaskArguments = [NSMutableArray array];
        session = CapturedSession();
        __block BOOL retiredOffMain = NO;
        dispatch_group_t retireGroup = dispatch_group_create();
        dispatch_group_async(retireGroup, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            retiredOffMain = !NSThread.isMainThread;
            [session retireStaleCopiesForApplication:testApplication];
        });
        Expect(dispatch_group_wait(retireGroup, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)) == 0 && retiredOffMain,
               @"#34 stale copies are retired from a background thread");
        Expect([session.retireDiagnostics[@"retiredCount"] integerValue] == 1 && [session.retireDiagnostics[@"retiredSample"] count] == 1 &&
               ![session.retireDiagnostics[@"retireTimedOut"] boolValue],
               @"#34 retire diagnostics keep a count and at most ten sample paths");
        Expect(testTaskArguments.count == 1 && [testTaskArguments[0][1] isEqual:(@[@"-u", [testApplication.URLByDeletingLastPathComponent
                                                URLByAppendingPathComponent:@"QuietType.app"].path])],
               @"#34 only the legacy copy gets lsregister -u (fake task), never the installed Ztype.app");
        error = nil;
        Expect([session registerAndEnableApplication:testApplication error:&error] && testTaskArguments.count == 1,
               @"#34 registration on main adds no further lsregister calls");
        Expect([session.registrationDiagnostics containsString:@"retiredCount"] && ![session.registrationDiagnostics containsString:@"retiredCopies"],
               @"#34 diagnostics no longer list every retired path");
        [NSFileManager.defaultManager removeItemAtURL:[testApplication.URLByDeletingLastPathComponent URLByAppendingPathComponent:@"QuietType.app"] error:NULL];

        // Lightweight added-check: no signature validation, no waiting.
        ResetSimulation(NO, YES);
        session = [QTActivationFixtureSession new];
        error = nil;
        Expect([session refreshInstalledInputMethod:&error] && session.activationState == QTInstallerActivationStatePending,
               @"#34 quick-check fixture starts Pending (not yet added)");
        NSUInteger signaturesBefore = testSignatureChecks, pumpsBefore = testPumps;
        CFAbsoluteTime clockBefore = testClock;
        Expect([session checkAddedQuickly] == QTAddedCheckNotAdded, @"#34 mode IsEnabled=1 alone is not 'added'");
        Expect(testSignatureChecks == signaturesBefore && testPumps == pumpsBefore && testClock == clockBefore,
               @"#34 quick check validates no signature and never waits");
        ExpectReadOnly(@"#34 quick check");
        testThirdPartyPreference = @[@{@"Bundle ID": TestBundleID, @"Input Mode": TestModeID, @"InputSourceKind": @"Input Mode"}];
        Expect([session checkAddedQuickly] == QTAddedCheckNotAdded, @"#34 a mode-only preference entry does not count as added");
        testThirdPartyPreference = @[@{@"Bundle ID": @"com.example.other", @"InputSourceKind": @"Keyboard Input Method"},
                                     @{@"Bundle ID": TestBundleID, @"InputSourceKind": @"Keyboard Input Method"},
                                     @{@"Bundle ID": TestBundleID, @"Input Mode": TestModeID, @"InputSourceKind": @"Input Mode"}];
        Expect([session checkAddedQuickly] == QTAddedCheckAddedNotReady,
               @"#34 preferences show Ztype added before TIS completes: added, not ready");
        Expect([session.registrationDiagnostics containsString:@"Keyboard Input Method"] &&
               ![session.registrationDiagnostics containsString:@"com.example.other"],
               @"#34 diagnostics keep only Ztype's preference entries");
        testThirdPartyPreference = nil;
        TestFind(TestBundleID)[(__bridge NSString *)kTISPropertyInputSourceIsEnabled] = @YES;
        Expect([session checkAddedQuickly] == QTAddedCheckReady, @"#34 parent enabled after the user adds it: Ready");
        Expect(testSignatureChecks == signaturesBefore && testPumps == pumpsBefore, @"#34 Ready quick check is still light");
        ExpectReadOnly(@"#34 quick check Ready");
        error = nil;
        Expect([session selectInstalledInputMethod:&error] && !error && testSelections == 1 && [TestSourceID(testSelected) isEqual:TestModeID],
               @"#34 after the quick check, begin-use runs the full check and switches once");
        NSURL *movedAside = [NSURL fileURLWithPath:[testHome stringByAppendingPathComponent:@"QuickCheck-Original.app"] isDirectory:YES];
        Expect([NSFileManager.defaultManager moveItemAtURL:testApplication toURL:movedAside error:NULL], @"quick-check identity fixture moved");
        WriteFixture(testApplication);
        Expect([session checkAddedQuickly] == QTAddedCheckNotAdded, @"#34 replaced app is never reported as added");
        Expect([NSFileManager.defaultManager removeItemAtURL:testApplication error:NULL] &&
               [NSFileManager.defaultManager moveItemAtURL:movedAside toURL:testApplication error:NULL], @"quick-check fixture restored");

        // "+" list refresh: exact order, exact processes, exact four files.
        ResetSimulation(NO, YES);
        session = [QTActivationFixtureSession new];
        QTActivationTestApplication *settingsApp = TestNewApplication([NSURL fileURLWithPath:@"/System/Applications/System Settings.app"], 600001, YES);
        settingsApp.bundleIdentifier = @"com.apple.systempreferences";
        testRunningApplications = @[settingsApp];
        TestRecordSystemProcess(600002, @"/System/Library/ExtensionKit/Extensions/KeyboardSettings.appex/Contents/MacOS/KeyboardSettings");
        TestRecordSystemProcess(600003, @"/System/Library/ExtensionKit/Extensions/KeyboardSettingsIntents.appex/Contents/MacOS/KeyboardSettingsIntents");
        TestRecordSystemProcess(600004, @"/System/Library/CoreServices/TextInputSwitcher.app/Contents/MacOS/TextInputSwitcher");
        TestRecordSystemProcess(600005, @"/System/Library/PrivateFrameworks/TextInputUIMacHelper.framework/Versions/A/XPCServices/CursorUIViewService.xpc/Contents/MacOS/CursorUIViewService");
        TestRecordSystemProcess(600006, @"/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder");
        TestRecordSystemProcess(600007, [testHome stringByAppendingPathComponent:@"Fake/TextInputSwitcher"]);
        TestRecordSystemProcess(600008, @"/System/Library/ExtensionKit/Extensions/KeyboardSettings.appex/Contents/MacOS/KeyboardSettingsHelper");
        NSFileManager *fm = NSFileManager.defaultManager;
        NSString *extensionCache = [testUserCacheDirectory stringByAppendingPathComponent:@"com.apple.Keyboard-Settings.extension"];
        Expect([fm createDirectoryAtPath:extensionCache withIntermediateDirectories:YES attributes:nil error:NULL], @"fake user cache created");
        for (NSString *name in @[@"com.apple.IntlDataCache.le", @"com.apple.IntlDataCache.le.kbdx", @"com.apple.IntlDataCache.le.sbdx", @"keep.db"])
            [@"x" writeToFile:[extensionCache stringByAppendingPathComponent:name] atomically:NO encoding:NSUTF8StringEncoding error:NULL];
        [@"x" writeToFile:[testUserCacheDirectory stringByAppendingPathComponent:@"com.apple.IntlDataCache.le"] atomically:NO encoding:NSUTF8StringEncoding error:NULL];
        NSString *linkTarget = [testHome stringByAppendingPathComponent:@"link-target"];
        [@"x" writeToFile:linkTarget atomically:NO encoding:NSUTF8StringEncoding error:NULL];
        Expect([fm createSymbolicLinkAtPath:[testUserCacheDirectory stringByAppendingPathComponent:@"com.apple.IntlDataCache.le.kbdx"]
                        withDestinationPath:linkTarget error:NULL], @"symlinked cache fixture created");
        [session refreshAddInputSourceList];
        NSUInteger quit = TestEventIndex(@"quit:com.apple.systempreferences", YES);
        NSUInteger firstExtension = TestEventIndex(@"kill:KeyboardSettings", NO), lastExtension = TestEventIndex(@"kill:KeyboardSettings", YES);
        NSUInteger firstUnlink = TestEventIndex(@"unlink:", NO), lastUnlink = TestEventIndex(@"unlink:", YES);
        NSUInteger firstHelper = MIN(TestEventIndex(@"kill:TextInputSwitcher", NO), TestEventIndex(@"kill:CursorUIViewService", NO));
        NSUInteger open = TestEventIndex(@"open:", YES);
        Expect(quit != NSNotFound && firstExtension != NSNotFound && firstUnlink != NSNotFound && firstHelper != NSNotFound && open != NSNotFound &&
               quit < firstExtension && lastExtension < firstUnlink && lastUnlink < firstHelper && firstHelper < open && open == testEvents.count - 1,
               [NSString stringWithFormat:@"#34 refresh order: quit Settings, end extension, delete caches, end helpers, open (%@)", testEvents]);
        Expect(settingsApp.terminated && ![testEvents containsObject:@"forceQuit:com.apple.systempreferences"],
               @"#34 System Settings quits normally, no force needed");
        Expect([testEvents containsObject:@"kill:KeyboardSettings:15"] && [testEvents containsObject:@"kill:KeyboardSettingsIntents:15"] &&
               [testEvents containsObject:@"kill:TextInputSwitcher:15"] && [testEvents containsObject:@"kill:CursorUIViewService:15"] &&
               testKills.count == 4 && ![testKills containsObject:@600006] && ![testKills containsObject:@600007] && ![testKills containsObject:@600008],
               @"#34 only the four exact system helpers get SIGTERM; Finder, look-alikes outside /System and other names are left alone");
        Expect([[testEvents filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"SELF BEGINSWITH 'unlink:'"]] isEqual:(@[
                    @"unlink:/com.apple.Keyboard-Settings.extension/com.apple.IntlDataCache.le",
                    @"unlink:/com.apple.Keyboard-Settings.extension/com.apple.IntlDataCache.le.kbdx",
                    @"unlink:/com.apple.IntlDataCache.le"])],
               [NSString stringWithFormat:@"#34 exactly the listed regular cache files are deleted (%@)", testEvents]);
        Expect([fm fileExistsAtPath:[extensionCache stringByAppendingPathComponent:@"com.apple.IntlDataCache.le.sbdx"]] &&
               [fm fileExistsAtPath:[extensionCache stringByAppendingPathComponent:@"keep.db"]] && [fm fileExistsAtPath:linkTarget] &&
               [fm destinationOfSymbolicLinkAtPath:[testUserCacheDirectory stringByAppendingPathComponent:@"com.apple.IntlDataCache.le.kbdx"] error:NULL],
               @"#34 no wildcard: other cache files, the symlink and its target stay");
        Expect([testEvents.lastObject isEqual:@"open:x-apple.systempreferences:com.apple.Keyboard-Settings.extension"],
               @"#34 Keyboard settings is reopened last");
        Expect([session.addListRefreshDiagnostics[@"removedCaches"] count] == 3 && [session.addListRefreshDiagnostics[@"keyboardSettingsEnded"] integerValue] == 2 &&
               [session.addListRefreshDiagnostics[@"inputHelpersEnded"] integerValue] == 2, @"#34 refresh steps recorded in diagnostics");
        ExpectReadOnly(@"#34 add-list refresh");
        Expect(testClock < 1010, @"#34 refresh waits are bounded");

        ResetSimulation(NO, YES);
        session = [QTActivationFixtureSession new];
        settingsApp = TestNewApplication([NSURL fileURLWithPath:@"/System/Applications/System Settings.app"], 600001, YES);
        settingsApp.bundleIdentifier = @"com.apple.systempreferences";
        testRunningApplications = @[settingsApp];
        testSettingsIgnoresQuit = YES;
        [session refreshAddInputSourceList];
        Expect(settingsApp.terminated && TestEventIndex(@"forceQuit:", NO) < TestEventIndex(@"open:", NO) && testClock < 1010,
               @"#34 System Settings that ignores quit is forced after a bounded wait, before reopening");

        // #9 sandboxed apps' own caches (11-02): first-level folders only,
        // the two exact names only, own regular files only, known ones kept,
        // running apps deferred until they quit.
        ResetSimulation(NO, YES);
        testUserCacheDirectory = [testHome stringByAppendingPathComponent:@"SandboxCaches"];
        NSString *installedPath = testApplication.path;
        NSData *staleIndex = [@"SECRET-CACHE-CONTENT /System/Library/Input Methods/SCIM.app" dataUsingEncoding:NSUTF8StringEncoding];
        NSMutableData *knownIndex = [NSMutableData dataWithData:staleIndex];
        [knownIndex appendData:[installedPath dataUsingEncoding:NSUTF8StringEncoding]];
        NSMutableData *knownIndex16 = [NSMutableData dataWithLength:32];
        [knownIndex16 appendData:[installedPath dataUsingEncoding:NSUTF16LittleEndianStringEncoding]];
        NSString *le = @"com.apple.IntlDataCache.le", *kbdx = @"com.apple.IntlDataCache.le.kbdx";
        NSString *(^folder)(NSString *) = ^NSString *(NSString *name) {
            NSString *path = [testUserCacheDirectory stringByAppendingPathComponent:name];
            [fm createDirectoryAtPath:path withIntermediateDirectories:YES attributes:nil error:NULL];
            return path;
        };
        void (^put)(NSString *, NSString *, NSData *) = ^(NSString *name, NSString *file, NSData *data) {
            Expect([data writeToFile:[folder(name) stringByAppendingPathComponent:file] atomically:NO], @"cache fixture written");
        };
        for (NSString *name in @[@"com.tencent.xinWeChat", @"com.tencent.qq", @"com.example.stale", @"com.example.foreign"]) {
            put(name, le, staleIndex);
            put(name, kbdx, staleIndex);
        }
        put(@"com.tencent.xinWeChat", @"keep.db", staleIndex);
        put(@"com.example.stale", @"com.apple.IntlDataCache.le.sbdx", staleIndex);
        put(@"com.example.stale", @"other.txt", staleIndex);
        put(@"com.example.leonly", le, staleIndex);
        put(@"com.apple.Notes", le, staleIndex);
        put(@"com.apple.Notes", kbdx, knownIndex);
        put(@"com.example.utf16", le, staleIndex);
        put(@"com.example.utf16", kbdx, knownIndex16);
        put(@"com.example.nothing", @"unrelated.db", staleIndex);
        put(@"com.example.nested/inner", le, staleIndex);
        put(@"com.apple.Keyboard-Settings.extension", le, staleIndex);
        Expect([staleIndex writeToFile:[testUserCacheDirectory stringByAppendingPathComponent:le] atomically:NO], @"top-level cache fixture");
        Expect([staleIndex writeToFile:[testUserCacheDirectory stringByAppendingPathComponent:@"com.example.plainfile"] atomically:NO],
               @"top-level plain file fixture");
        NSString *outside = folder(@"../OutsideCache");
        put(@"../OutsideCache", le, staleIndex);
        put(@"../OutsideCache", kbdx, staleIndex);
        Expect([fm createSymbolicLinkAtPath:[folder(@"com.example.linkfile") stringByAppendingPathComponent:le]
                        withDestinationPath:[outside stringByAppendingPathComponent:le] error:NULL], @"symlinked cache file fixture");
        Expect([fm createSymbolicLinkAtPath:[testUserCacheDirectory stringByAppendingPathComponent:@"com.example.linkdir"]
                        withDestinationPath:outside error:NULL], @"symlinked cache folder fixture");
        for (NSString *file in @[le, kbdx])
            [testForeignPaths addObject:[[testUserCacheDirectory stringByAppendingPathComponent:@"com.example.foreign"] stringByAppendingPathComponent:file]];

        QTActivationTestApplication *wechat = TestNewApplication([NSURL fileURLWithPath:@"/Applications/WeChat.app"], 700001, YES);
        wechat.bundleIdentifier = @"com.tencent.xinWeChat"; wechat.localizedName = @"微信";
        QTActivationTestApplication *qq = TestNewApplication([NSURL fileURLWithPath:@"/Applications/QQ.app"], 700002, YES);
        qq.bundleIdentifier = @"com.tencent.qq"; qq.localizedName = @"QQ";
        QTActivationTestApplication *qqSecond = TestNewApplication([NSURL fileURLWithPath:@"/Applications/QQ.app"], 700003, YES);
        qqSecond.bundleIdentifier = @"com.tencent.qq"; qqSecond.localizedName = @"QQ";
        QTActivationTestApplication *notes = TestNewApplication([NSURL fileURLWithPath:@"/System/Applications/Notes.app"], 700004, YES);
        notes.bundleIdentifier = @"com.apple.Notes"; notes.localizedName = @"备忘录";
        testRunningApplications = @[wechat, qq, qqSecond, notes];

        session = [QTActivationFixtureSession new];
        [session clearSandboxedAppCaches];
        NSArray *deleted = [testEvents filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"SELF BEGINSWITH 'unlinkat:'"]];
        Expect([deleted isEqual:(@[@"unlinkat:com.example.leonly/com.apple.IntlDataCache.le",
                                   @"unlinkat:com.example.stale/com.apple.IntlDataCache.le",
                                   @"unlinkat:com.example.stale/com.apple.IntlDataCache.le.kbdx"])],
               [NSString stringWithFormat:@"#9 only the two exact files of stale, not running apps are deleted (%@)", deleted]);
        NSString *(^at)(NSString *, NSString *) = ^NSString *(NSString *name, NSString *file) {
            return [[testUserCacheDirectory stringByAppendingPathComponent:name] stringByAppendingPathComponent:file];
        };
        Expect([fm fileExistsAtPath:at(@"com.example.stale", @"com.apple.IntlDataCache.le.sbdx")] &&
               [fm fileExistsAtPath:at(@"com.example.stale", @"other.txt")] &&
               [fm fileExistsAtPath:at(@"com.example.nothing", @"unrelated.db")] &&
               [fm fileExistsAtPath:at(@"com.example.nested/inner", le)] &&
               [fm fileExistsAtPath:at(@"com.apple.Keyboard-Settings.extension", le)] &&
               [fm fileExistsAtPath:[testUserCacheDirectory stringByAppendingPathComponent:le]],
               @"#9 no wildcard, no recursion; the top-level and Keyboard settings pairs are left to the add-list refresh");
        Expect([fm fileExistsAtPath:at(@"com.apple.Notes", le)] && [fm fileExistsAtPath:at(@"com.apple.Notes", kbdx)] &&
               [fm fileExistsAtPath:at(@"com.example.utf16", le)], @"#9 caches that already list the installed Ztype.app are kept");
        Expect([fm destinationOfSymbolicLinkAtPath:at(@"com.example.linkfile", le) error:NULL] &&
               [fm fileExistsAtPath:[outside stringByAppendingPathComponent:le]] &&
               [fm fileExistsAtPath:[outside stringByAppendingPathComponent:kbdx]] &&
               [fm destinationOfSymbolicLinkAtPath:[testUserCacheDirectory stringByAppendingPathComponent:@"com.example.linkdir"] error:NULL],
               @"#9 a symlinked file or folder is never followed or deleted");
        Expect([fm fileExistsAtPath:at(@"com.example.foreign", le)] && [fm fileExistsAtPath:at(@"com.example.foreign", kbdx)],
               @"#9 files owned by another user are never deleted");
        Expect([fm fileExistsAtPath:at(@"com.tencent.xinWeChat", le)] && [fm fileExistsAtPath:at(@"com.tencent.qq", kbdx)],
               @"#9 a running app's cache is not deleted while it runs");
        Expect([session.appsToReopen isEqual:(@[@"QQ", @"微信"])],
               [NSString stringWithFormat:@"#9 running stale apps are named by localizedName, the known running app is not (%@)", session.appsToReopen]);
        NSDictionary *report = session.sandboxCacheDiagnostics;
        Expect([report[@"clearedCount"] integerValue] == 2 && [report[@"skippedKnownCount"] integerValue] == 2 &&
               [report[@"skippedRunning"] isEqual:(@[@"com.tencent.qq", @"com.tencent.xinWeChat"])] &&
               [report[@"skippedInvalid"] isEqual:(@[@"com.example.foreign", @"com.example.linkdir", @"com.example.linkfile"])],
               [NSString stringWithFormat:@"#9 diagnostics count cleared / known / running / invalid by bundle ID (%@)", report]);
        [session checkAddedQuickly];
        Expect([session.registrationDiagnostics containsString:@"\"sandboxCaches\""] &&
               [session.registrationDiagnostics containsString:@"com.tencent.xinWeChat"] &&
               ![session.registrationDiagnostics containsString:@"SECRET-CACHE-CONTENT"] &&
               ![session.registrationDiagnostics containsString:testUserCacheDirectory],
               @"#9 copyable diagnostics hold bundle IDs and counts, never file contents or cache paths");
        ExpectReadOnly(@"#9 cache scan");
        Expect(testKills.count == 0 && ![testEvents containsObject:@"quit:com.apple.systempreferences"], @"#9 the scan quits and kills nothing");

        // #46: the installer no longer watches apps quit; the input method
        // does (src/QTSandboxCacheWatcher.m, tests/sandbox_cache_watcher_test.m).
        NSNotificationCenter *center = QTActivationTestWorkspace.sharedWorkspace.notificationCenter;
        NSUInteger eventsBefore = testEvents.count;
        wechat.terminated = YES;
        testRunningApplications = @[qq, qqSecond, notes];
        [center postNotificationName:NSWorkspaceDidTerminateApplicationNotification object:nil
                            userInfo:@{NSWorkspaceApplicationKey: wechat}];
        Expect(testEvents.count == eventsBefore && [fm fileExistsAtPath:at(@"com.tencent.xinWeChat", le)] &&
               [session.appsToReopen isEqual:(@[@"QQ", @"微信"])],
               @"#46 the installer does not listen for apps quitting: nothing is deleted, the note stays");
        [session clearSandboxedAppCaches];
        Expect([session.sandboxCacheDiagnostics[@"cleared"] isEqual:@[@"com.tencent.xinWeChat"]] &&
               ![fm fileExistsAtPath:at(@"com.tencent.xinWeChat", le)] && ![fm fileExistsAtPath:at(@"com.tencent.xinWeChat", kbdx)] &&
               [fm fileExistsAtPath:at(@"com.tencent.xinWeChat", @"keep.db")] && [session.appsToReopen isEqual:@[@"QQ"]] &&
               [[testEvents subarrayWithRange:NSMakeRange(eventsBefore, testEvents.count - eventsBefore)] isEqual:(@[
                   @"unlinkat:com.tencent.xinWeChat/com.apple.IntlDataCache.le",
                   @"unlinkat:com.tencent.xinWeChat/com.apple.IntlDataCache.le.kbdx"])] &&
               [fm fileExistsAtPath:at(@"com.example.foreign", le)],
               @"#9 reopening the installer scans again; only the quit app's two stale files go");
        ExpectReadOnly(@"#9 cache cleanup on a second scan");

        // #35 warm-up: one background launch, no selection, no errors raised.
        ResetSimulation(NO, YES);
        session = [QTActivationFixtureSession new];
        [session warmUpInstalledApplication];
        Expect(testLaunchRequests == 0 && [session.warmUpDiagnostics[@"phase"] isEqual:@"skippedIdentity"],
               @"#35 nothing is launched before the installed app is confirmed");
        error = nil;
        Expect([session refreshInstalledInputMethod:&error] && session.activationState == QTInstallerActivationStatePending, @"warm-up fixture Pending");
        [session warmUpInstalledApplication];
        Expect(testLaunchRequests == 1 && [testLastLaunchURL.path isEqual:testApplication.path] && testLaunchConfigurationCorrect,
               @"#35 #46 warm-up runs /usr/bin/open -g <installed app> once, no shell, no -n");
        Expect([session.warmUpDiagnostics[@"phase"] isEqual:@"launched"] && [session.warmUpDiagnostics[@"requestSent"] boolValue] &&
               [session.warmUpDiagnostics[@"launchMethod"] isEqual:@"open"] && [session.warmUpDiagnostics[@"openExitStatus"] intValue] == 0 &&
               [session.warmUpDiagnostics[@"pid"] intValue] == 500001,
               @"#35 warm-up result goes to diagnostics");
        Expect(testSelections == 0 && !testEnables.count && !testDisables.count && testSelected != nil &&
               [TestSourceID(testSelected) isEqual:@"com.apple.keylayout.ABC"], @"#35 warm-up never switches input source");
        [session warmUpInstalledApplication];
        Expect(testLaunchRequests == 1 && [session.warmUpDiagnostics[@"phase"] isEqual:@"alreadyRunning"],
               @"#35 a running warm-up instance is not launched again");
        TestFind(TestBundleID)[(__bridge NSString *)kTISPropertyInputSourceIsEnabled] = @YES;
        error = nil;
        Expect([session selectInstalledInputMethod:&error] && !error && testLaunchRequests == 1 &&
               [session.lastLaunchDiagnostics[@"reusedRunningInstance"] boolValue],
               @"#35 after the user adds Ztype, begin-use reuses the warmed-up instance");

        ResetSimulation(NO, YES);
        testLaunchExitStatus = 42;
        session = [QTActivationFixtureSession new];
        error = nil;
        Expect([session refreshInstalledInputMethod:&error], @"warm-up failure fixture refreshed");
        [session warmUpInstalledApplication];
        Expect([session.warmUpDiagnostics[@"phase"] isEqual:@"failed"] && [session.warmUpDiagnostics[@"openExitStatus"] integerValue] == 42 &&
               session.activationState == QTInstallerActivationStatePending && testSelections == 0,
               @"#35 #46 a non-zero open exit in warm-up is only recorded, state unchanged");

        ResetSimulation(NO, YES);
        testLaunchSpawnError = [NSError errorWithDomain:@"fixture.launch" code:43 userInfo:nil];
        session = [QTActivationFixtureSession new];
        error = nil;
        Expect([session refreshInstalledInputMethod:&error], @"warm-up spawn failure fixture refreshed");
        [session warmUpInstalledApplication];
        Expect([session.warmUpDiagnostics[@"phase"] isEqual:@"failed"] && [session.warmUpDiagnostics[@"errorCode"] integerValue] == 43 &&
               session.activationState == QTInstallerActivationStatePending && testSelections == 0,
               @"#46 open that cannot be spawned in warm-up is only recorded");

        ResetSimulation(NO, YES);
        testLaunchCompletionInBackground = YES;
        session = [QTActivationFixtureSession new];
        error = nil;
        Expect([session refreshInstalledInputMethod:&error], @"background warm-up fixture refreshed");
        [session warmUpInstalledApplication];
        Expect([session.warmUpDiagnostics[@"phase"] isEqual:@"requested"], @"#35 warm-up returns at once; it never waits for the launch");
        TestRunLoop(kCFRunLoopDefaultMode, 0.05, true);
        Expect([session.warmUpDiagnostics[@"phase"] isEqual:@"launched"] && testDeferredMainExecutions == 1,
               @"#35 a background launch completion is recorded on main");

        ResetSimulation(NO, YES);
        session = [QTActivationFixtureSession new];
        error = nil;
        Expect([session refreshInstalledInputMethod:&error], @"other-instance warm-up fixture refreshed");
        QTActivationTestApplication *elsewhere = TestNewApplication([NSURL fileURLWithPath:@"/private/tmp/Other-Ztype.app"], 500009, YES);
        testRunningApplications = @[elsewhere];
        [session warmUpInstalledApplication];
        Expect(testLaunchRequests == 0 && [session.warmUpDiagnostics[@"phase"] isEqual:@"skippedOtherInstance"],
               @"#35 another running copy blocks warm-up instead of starting a second provider");

        ResetSimulation(YES, YES);
        Expect([NSFileManager.defaultManager removeItemAtURL:testApplication error:NULL], @"fresh replacement fixture removed");
        NSURL *legacy = [testApplication.URLByDeletingLastPathComponent URLByAppendingPathComponent:@"QuietType.app"];
        WriteFixture(legacy);
        session = [QTActivationFixtureSession new];
        error = nil;
        Expect(![session refreshInstalledInputMethod:&error] && error != nil && session.activationState == QTInstallerActivationStateUnknown,
               @"cold read-only refresh does not adopt a legacy app instead of fixed Ztype path");
        Expect(testSignatureChecks == 0, @"missing fixed app is rejected before signature check");
        ExpectReadOnly(@"legacy-only cold refresh");
        Expect([NSFileManager.defaultManager createSymbolicLinkAtURL:testApplication withDestinationURL:preserved error:NULL], @"fixed-path alias fixture created");
        error = nil;
        Expect(![session refreshInstalledInputMethod:&error] && error != nil && session.activationState == QTInstallerActivationStateUnknown,
               @"cold refresh rejects symlink application even with original bundle target");
        ExpectReadOnly(@"symlink cold refresh");

        Expect([NSFileManager.defaultManager removeItemAtPath:testHome error:NULL], @"temporary fixture home removed");
        BOOL osascript = NO;
        for (NSArray *task in testTaskArguments ?: @[])
            if ([[task.firstObject lastPathComponent] isEqual:@"osascript"] || [[task.lastObject description] containsString:@"administrator"])
                osascript = YES;
        Expect(!osascript && testPrivilegedCalls == 0,
               @"#34 #9 no password anywhere: osascript, Authorization Services and NSAppleScript are never called");
        printf("PASS: %lu isolated activation-state assertions; no real TIS, LS or process mutation.\n", (unsigned long)testAssertions);
    }
    return 0;
}
