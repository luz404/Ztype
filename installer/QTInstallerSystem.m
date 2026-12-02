#import "QTInstallerSystem.h"
#import "../src/QTSandboxCacheCleaner.h"
#import <Carbon/Carbon.h>
#import <Security/Security.h>
#import <libproc.h>
#import <signal.h>
#import <sys/proc_info.h>
#import <sys/stat.h>
#import <fcntl.h>
#import <unistd.h>

static NSString *const QTBundleID = @"org.quiettype.inputmethod.QuietType";
static NSString *const QTModeID = @"org.quiettype.inputmethod.QuietType.pinyin";
static NSString *const QTSystemErrorDomain = @"org.quiettype.installer.system";
NSString *const QTDiagnosticsTextKey = @"QTDiagnosticsText";
const NSTimeInterval QTLaunchWaitSeconds = 60.0;
static const NSTimeInterval QTLaunchCompletionGrace = 5.0;

static BOOL QTFail(NSError **error, NSInteger code, NSString *message, NSError *underlying) {
    if (error) {
        NSMutableDictionary *details = [@{NSLocalizedDescriptionKey: message} mutableCopy];
        if (underlying) details[NSUnderlyingErrorKey] = underlying;
        *error = [NSError errorWithDomain:QTSystemErrorDomain code:code userInfo:details];
    }
    return NO;
}

static BOOL QTStatus(NSError **error, OSStatus status, NSString *operation) {
    if (status == noErr) return YES;
    return QTFail(error, status, [NSString stringWithFormat:@"%@失败（系统错误 %d）。", operation, (int)status],
                  [NSError errorWithDomain:NSOSStatusErrorDomain code:status userInfo:nil]);
}

NSDictionary *QTPayloadManifest(void) {
    NSURL *url = [NSBundle.mainBundle URLForResource:@"PayloadManifest" withExtension:@"plist"];
    return url ? [NSDictionary dictionaryWithContentsOfURL:url] : nil;
}

BOOL QTValidateSignedPayload(NSURL *application, NSError **error) {
    if (!application.isFileURL)
        return QTFail(error, 1, @"输入法安装文件必须位于本机磁盘。", nil);

    // This is a Developer ID Application requirement, not just a team-name
    // comparison. In particular, ad-hoc and Apple Development signatures fail.
    NSString *requirementText = [NSString stringWithFormat:
        @"anchor apple generic and identifier \"%@\" and "
         "certificate 1[field.1.2.840.113635.100.6.2.6] exists and "
         "certificate leaf[field.1.2.840.113635.100.6.1.13] exists and "
         "certificate leaf[subject.OU] = \"9CR7N29TD5\"", QTBundleID];
    SecRequirementRef requirement = NULL;
    SecStaticCodeRef code = NULL;
    OSStatus status = SecRequirementCreateWithString((__bridge CFStringRef)requirementText,
                                                    kSecCSDefaultFlags, &requirement);
    if (status == errSecSuccess)
        status = SecStaticCodeCreateWithPath((__bridge CFURLRef)application, kSecCSDefaultFlags, &code);
    CFErrorRef validationError = NULL;
    if (status == errSecSuccess) {
        status = SecStaticCodeCheckValidityWithErrors(code,
            kSecCSStrictValidate | kSecCSCheckNestedCode | kSecCSCheckAllArchitectures,
            requirement, &validationError);
    }
    NSError *underlying = CFBridgingRelease(validationError);
    if (code) CFRelease(code);
    if (requirement) CFRelease(requirement);
    if (status != errSecSuccess)
        return QTFail(error, status, @"无法验证 Ztype 的正式开发者签名或完整性。请重新下载官方测试磁盘映像；不要关闭系统安全检查。",
                      underlying ?: [NSError errorWithDomain:NSOSStatusErrorDomain code:status userInfo:nil]);

    // Read the current sealed file directly. NSBundle caches Info dictionaries
    // and can otherwise return the previous build after a same-path reinstall.
    NSURL *infoURL = [application URLByAppendingPathComponent:@"Contents/Info.plist"];
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfURL:infoURL];
    NSDictionary *manifest = QTPayloadManifest();
    if (![info[@"CFBundleIdentifier"] isEqual:QTBundleID] ||
        ![info[@"CFBundleShortVersionString"] isEqual:manifest[@"Version"]] ||
        ![info[@"CFBundleVersion"] isEqual:manifest[@"Build"]] ||
        ![info[@"CFBundleExecutable"] isEqual:@"QuietType"])
        return QTFail(error, 2, @"安装文件和安装器记录的版本不一致。请重新下载完整的 Ztype 磁盘映像。", nil);
    return YES;
}

static NSString *QTSourceString(TISInputSourceRef source, CFStringRef property) {
    CFTypeRef value = source ? TISGetInputSourceProperty(source, property) : NULL;
    return value && CFGetTypeID(value) == CFStringGetTypeID() ? (__bridge NSString *)value : nil;
}

static BOOL QTSourceBool(TISInputSourceRef source, CFStringRef property) {
    CFTypeRef value = source ? TISGetInputSourceProperty(source, property) : NULL;
    return value && CFGetTypeID(value) == CFBooleanGetTypeID() && CFBooleanGetValue(value);
}

static BOOL QTIsOurSource(TISInputSourceRef source) {
    NSString *identifier = QTSourceString(source, kTISPropertyInputSourceID);
    return [QTSourceString(source, kTISPropertyBundleID) isEqual:QTBundleID] &&
           ([identifier isEqual:QTBundleID] || [identifier isEqual:QTModeID]);
}

static NSArray *QTAllSources(void) {
    CFArrayRef result = TISCreateInputSourceList(NULL, true);
    return CFBridgingRelease(result) ?: @[];
}

static id QTFindSource(NSArray *sources, NSString *identifier, NSString *bundleID) {
    for (id item in sources) {
        TISInputSourceRef source = (__bridge TISInputSourceRef)item;
        if ([QTSourceString(source, kTISPropertyInputSourceID) isEqual:identifier] &&
            (!bundleID || [QTSourceString(source, kTISPropertyBundleID) isEqual:bundleID])) return item;
    }
    return nil;
}

static id QTEnabledState(TISInputSourceRef source) {
    if (!source) return @"absent";
    CFTypeRef value = TISGetInputSourceProperty(source, kTISPropertyInputSourceIsEnabled);
    if (!value || CFGetTypeID(value) != CFBooleanGetTypeID()) return @"unknown";
    return @(CFBooleanGetValue(value));
}

static id QTBooleanState(TISInputSourceRef source, CFStringRef property) {
    CFTypeRef value = source ? TISGetInputSourceProperty(source, property) : NULL;
    return value && CFGetTypeID(value) == CFBooleanGetTypeID() ? (id)@(CFBooleanGetValue(value)) : @"unknown";
}

static id QTCombinedEnabledState(NSArray *sources, NSString *identifier, NSUInteger *count) {
    BOOL enabled = NO;
    BOOL unknown = NO;
    NSUInteger matching = 0;
    for (id item in sources) {
        TISInputSourceRef source = (__bridge TISInputSourceRef)item;
        if (![QTSourceString(source, kTISPropertyBundleID) isEqual:QTBundleID] ||
            ![QTSourceString(source, kTISPropertyInputSourceID) isEqual:identifier]) continue;
        matching++;
        id state = QTEnabledState(source);
        if ([state isKindOfClass:NSNumber.class]) enabled |= [state boolValue];
        else unknown = YES;
    }
    if (count) *count = matching;
    if (!matching) return @"absent";
    if (enabled) return @YES;
    return unknown ? (id)@"unknown" : @NO;
}

static NSDictionary *QTPauseSnapshot(NSArray *sources, TISInputSourceRef current) {
    NSString *currentID = QTSourceString(current, kTISPropertyInputSourceID);
    NSString *currentBundle = QTSourceString(current, kTISPropertyBundleID);
    // Current-source safety is deliberately broader than the exact two sources
    // we may disable: any mode belonging to our IME must not remain selected.
    BOOL currentIsOwn = [currentBundle isEqual:QTBundleID] || [currentID isEqual:QTBundleID] || [currentID isEqual:QTModeID];
    NSUInteger parentCount = 0;
    NSUInteger modeCount = 0;
    id parentEnabled = QTCombinedEnabledState(sources, QTBundleID, &parentCount);
    id modeEnabled = QTCombinedEnabledState(sources, QTModeID, &modeCount);
    return @{@"currentID": currentID ?: (id)NSNull.null,
             @"currentBundleID": currentBundle ?: (id)NSNull.null,
             @"currentKnown": @(currentID.length > 0),
             @"currentIsOwn": @(currentIsOwn),
             @"enumerationKnown": @(sources != nil),
             @"parentCount": @(parentCount), @"modeCount": @(modeCount),
             @"parentEnabled": parentEnabled, @"modeEnabled": modeEnabled};
}

static void QTPumpMainRunLoop(void);
static NSTask *QTBackgroundOpenTask(NSURL *applicationURL);

// Read only (#34): the user's added third-party input sources. On macOS 27
// this is where "+" in Keyboard settings records Ztype; nothing writes it.
static NSArray<NSDictionary *> *QTThirdPartyEnabledEntries(void) {
    CFStringRef domain = CFSTR("com.apple.inputsources");
    CFPreferencesAppSynchronize(domain);
    id value = CFBridgingRelease(CFPreferencesCopyAppValue(CFSTR("AppleEnabledThirdPartyInputSources"), domain));
    if (![value isKindOfClass:NSArray.class]) return @[];
    NSMutableArray *entries = [NSMutableArray array];
    for (id item in value) {
        if (![item isKindOfClass:NSDictionary.class] || ![item[@"Bundle ID"] isEqual:QTBundleID]) continue;
        NSMutableDictionary *entry = [@{@"Bundle ID": QTBundleID} mutableCopy];
        for (NSString *key in @[@"InputSourceKind", @"Input Mode"])
            if ([item[key] isKindOfClass:NSString.class]) entry[key] = item[key];
        [entries addObject:entry];
    }
    return entries;
}

static BOOL QTThirdPartyEntriesListParent(NSArray<NSDictionary *> *entries) {
    for (NSDictionary *entry in entries)
        if ([entry[@"InputSourceKind"] isEqual:@"Keyboard Input Method"]) return YES;
    return NO;
}

static NSArray<NSDictionary *> *QTRegistrationRows(NSArray *sources, NSString *identifier) {
    NSMutableArray *rows = [NSMutableArray array];
    for (id item in sources) {
        TISInputSourceRef source = (__bridge TISInputSourceRef)item;
        if (![QTSourceString(source, kTISPropertyBundleID) isEqual:QTBundleID] ||
            ![QTSourceString(source, kTISPropertyInputSourceID) isEqual:identifier]) continue;
        [rows addObject:@{@"id": identifier, @"bundleID": QTBundleID,
                         @"type": QTSourceString(source, kTISPropertyInputSourceType) ?: (id)NSNull.null,
                         @"enabled": QTBooleanState(source, kTISPropertyInputSourceIsEnabled),
                         @"enableCapable": QTBooleanState(source, kTISPropertyInputSourceIsEnableCapable),
                         @"selectCapable": QTBooleanState(source, kTISPropertyInputSourceIsSelectCapable)}];
    }
    return rows;
}

static BOOL QTFlagIs(id value, BOOL expected) {
    return [value isKindOfClass:NSNumber.class] && [value boolValue] == expected;
}

static BOOL QTGroupHasTypeAndCapability(NSArray<NSDictionary *> *rows, NSString *type, BOOL selectable) {
    if (!rows.count) return NO;
    for (NSDictionary *row in rows)
        if (![row[@"type"] isEqual:type] ||
            (selectable && !QTFlagIs(row[@"selectCapable"], YES))) return NO;
    return YES;
}

static BOOL QTGroupCanBeEnabled(NSArray<NSDictionary *> *rows) {
    if (!rows.count) return NO;
    for (NSDictionary *row in rows) if (!QTFlagIs(row[@"enableCapable"], YES)) return NO;
    return YES;
}

static BOOL QTGroupIsEnabled(NSArray<NSDictionary *> *rows, BOOL enabled) {
    if (!rows.count) return NO;
    for (NSDictionary *row in rows) if (!QTFlagIs(row[@"enabled"], enabled)) return NO;
    return YES;
}

static NSDictionary *QTReadRegistrationSnapshotWithSources(NSString *phase, NSDictionary *statuses, CFAbsoluteTime started,
                                                         NSArray **enabledSources) {
    NSDictionary *filter = @{(__bridge NSString *)kTISPropertyBundleID: QTBundleID};
    CFArrayRef allResult = TISCreateInputSourceList((__bridge CFDictionaryRef)filter, true);
    CFArrayRef enabledResult = TISCreateInputSourceList((__bridge CFDictionaryRef)filter, false);
    NSArray *all = CFBridgingRelease(allResult);
    NSArray *enabled = CFBridgingRelease(enabledResult);
    if (enabledSources) *enabledSources = enabled;
    TISInputSourceRef current = TISCopyCurrentKeyboardInputSource();
    NSMutableDictionary *state = [QTPauseSnapshot(all, current) mutableCopy];
    if (current) CFRelease(current);
    state[@"phase"] = phase;
    state[@"elapsedSeconds"] = @(MAX(0, CFAbsoluteTimeGetCurrent() - started));
    state[@"requestStatuses"] = [statuses copy] ?: @{};
    state[@"allEnumerationKnown"] = @(all != nil);
    state[@"enabledEnumerationKnown"] = @(enabled != nil);
    state[@"parents"] = QTRegistrationRows(all, QTBundleID);
    state[@"modes"] = QTRegistrationRows(all, QTModeID);
    state[@"enabledParents"] = QTRegistrationRows(enabled, QTBundleID);
    state[@"enabledModes"] = QTRegistrationRows(enabled, QTModeID);
    state[@"thirdPartyEnabled"] = QTThirdPartyEnabledEntries();
    return state;
}

static NSDictionary *QTReadRegistrationSnapshot(NSString *phase, NSDictionary *statuses, CFAbsoluteTime started) {
    return QTReadRegistrationSnapshotWithSources(phase, statuses, started, NULL);
}

static BOOL QTParentRegistrationEnabled(NSDictionary *snapshot) {
    return [snapshot[@"allEnumerationKnown"] boolValue] &&
           QTGroupHasTypeAndCapability(snapshot[@"parents"], (__bridge NSString *)kTISTypeKeyboardInputMethodModeEnabled, NO) &&
           QTGroupIsEnabled(snapshot[@"parents"], YES);
}

static BOOL QTRegistrationSnapshotIsReady(NSDictionary *snapshot) {
    NSString *parentType = (__bridge NSString *)kTISTypeKeyboardInputMethodModeEnabled;
    NSString *modeType = (__bridge NSString *)kTISTypeKeyboardInputMode;
    // IsEnableCapable controls whether we can issue an enable request. It is
    // not an additional requirement for selecting an already enabled mode.
    return [snapshot[@"allEnumerationKnown"] boolValue] && [snapshot[@"enabledEnumerationKnown"] boolValue] &&
           QTGroupHasTypeAndCapability(snapshot[@"parents"], parentType, NO) && QTGroupIsEnabled(snapshot[@"parents"], YES) &&
           QTGroupHasTypeAndCapability(snapshot[@"modes"], modeType, YES) && QTGroupIsEnabled(snapshot[@"modes"], YES) &&
           QTGroupHasTypeAndCapability(snapshot[@"enabledParents"], parentType, NO) && QTGroupIsEnabled(snapshot[@"enabledParents"], YES) &&
           QTGroupHasTypeAndCapability(snapshot[@"enabledModes"], modeType, YES) && QTGroupIsEnabled(snapshot[@"enabledModes"], YES);
}

static BOOL QTCanRequestEnable(NSDictionary *snapshot, BOOL parent) {
    NSArray *rows = snapshot[parent ? @"parents" : @"modes"];
    return [snapshot[@"allEnumerationKnown"] boolValue] &&
           QTGroupHasTypeAndCapability(rows, (__bridge NSString *)(parent ? kTISTypeKeyboardInputMethodModeEnabled : kTISTypeKeyboardInputMode), !parent) &&
           QTGroupCanBeEnabled(rows) &&
           QTGroupIsEnabled(rows, NO);
}

static id QTSourceForEnable(BOOL parent) {
    NSDictionary *filter = @{(__bridge NSString *)kTISPropertyBundleID: QTBundleID};
    CFArrayRef result = TISCreateInputSourceList((__bridge CFDictionaryRef)filter, true);
    NSArray *sources = CFBridgingRelease(result);
    NSString *identifier = parent ? QTBundleID : QTModeID;
    NSArray *rows = QTRegistrationRows(sources, identifier);
    if (!sources || !QTGroupHasTypeAndCapability(rows,
        (__bridge NSString *)(parent ? kTISTypeKeyboardInputMethodModeEnabled : kTISTypeKeyboardInputMode), !parent) ||
        !QTGroupCanBeEnabled(rows) || !QTGroupIsEnabled(rows, NO)) return nil;
    return QTFindSource(sources, identifier, QTBundleID);
}

// Both rows are listed by the system (include-all enumeration). Since 11-02
// the installer never asks anyone to log out (#34); an unlisted Ztype is the
// rare case where the user reopens the installer, which registers it again.
static BOOL QTSnapshotListsSources(NSDictionary *snapshot) {
    return [snapshot[@"allEnumerationKnown"] boolValue] && [snapshot[@"parents"] count] && [snapshot[@"modes"] count];
}

static NSURL *QTInputMethodsDirectory(void) {
    return [NSURL fileURLWithPath:[NSHomeDirectory() stringByAppendingPathComponent:@"Library/Input Methods"]
                      isDirectory:YES];
}

static BOOL QTAllowedInstallationUnder(NSURL *application, NSURL *inputMethods) {
    if (!application.isFileURL || !inputMethods.isFileURL) return NO;
    NSURL *root = inputMethods.URLByStandardizingPath;
    NSString *path = application.URLByStandardizingPath.path;
    BOOL allowedName = [path isEqual:[root URLByAppendingPathComponent:@"Ztype.app"].path] ||
                       [path isEqual:[root URLByAppendingPathComponent:@"QuietType.app"].path];
    if (!allowedName) return NO;
    // A same-named link must not turn an unrelated app elsewhere into an
    // installation target or an eligible process to terminate.
    NSURL *physicalChild = [root.URLByResolvingSymlinksInPath URLByAppendingPathComponent:application.lastPathComponent];
    return [application.URLByResolvingSymlinksInPath.path isEqual:physicalChild.path];
}

static BOOL QTAllowedInstallation(NSURL *application) {
    return QTAllowedInstallationUnder(application, QTInputMethodsDirectory());
}

static BOOL QTDirectoryPathWithoutAliases(NSString *path, struct stat *result) {
    if (!path.isAbsolutePath) return NO;
    NSString *current = @"/";
    struct stat entry = {0};
    for (NSString *component in path.pathComponents) {
        if ([component isEqual:@"/"]) continue;
        if ([component isEqual:@"."] || [component isEqual:@".."]) return NO;
        current = [current stringByAppendingPathComponent:component];
        if (lstat(current.fileSystemRepresentation, &entry) != 0 || !S_ISDIR(entry.st_mode)) return NO;
    }
    if (result) *result = entry;
    return YES;
}

static BOOL QTReadApplicationIdentity(NSURL *application, struct stat *identity) {
    if (!application.isFileURL || !QTDirectoryPathWithoutAliases(application.path, identity)) return NO;
    NSString *contents = [application.path stringByAppendingPathComponent:@"Contents"];
    if (!QTDirectoryPathWithoutAliases(contents, NULL)) return NO;
    NSString *infoPath = [contents stringByAppendingPathComponent:@"Info.plist"];
    struct stat info = {0};
    if (lstat(infoPath.fileSystemRepresentation, &info) != 0 || !S_ISREG(info.st_mode)) return NO;
    NSDictionary *properties = [NSDictionary dictionaryWithContentsOfFile:infoPath];
    return [properties[@"CFBundleIdentifier"] isEqual:QTBundleID];
}

static BOOL QTApplicationHasIdentity(NSURL *application, dev_t device, ino_t inode) {
    struct stat identity = {0};
    return QTReadApplicationIdentity(application, &identity) && identity.st_dev == device && identity.st_ino == inode;
}

// NSRunningApplication represents an instance, whereas a pid alone does not.
// Keep that object AND kernel launch identity; never send a bare kill(pid).
@interface QTProcessIdentity : NSObject
@property(nonatomic, strong) NSRunningApplication *application;
@property(nonatomic) pid_t pid;
@property(nonatomic) uint64_t startSeconds;
@property(nonatomic) uint64_t startMicroseconds;
@property(nonatomic, copy) NSString *executable;
@end
@implementation QTProcessIdentity
@end

static BOOL QTReadOwnedProcess(NSRunningApplication *application, struct proc_bsdinfo *info, NSString **path) {
    if (application.isTerminated || application.processIdentifier <= 0 ||
        ![application.bundleIdentifier isEqual:QTBundleID] || !QTAllowedInstallation(application.bundleURL)) return NO;
    NSString *expected = [application.bundleURL.URLByResolvingSymlinksInPath
                          URLByAppendingPathComponent:@"Contents/MacOS/QuietType"].path;
    if (![[application.executableURL URLByResolvingSymlinksInPath].path isEqual:expected]) return NO;
    memset(info, 0, sizeof(*info));
    if (proc_pidinfo(application.processIdentifier, PROC_PIDTBSDINFO, 0, info, (int)sizeof(*info)) != sizeof(*info) ||
        info->pbi_pid != (uint32_t)application.processIdentifier ||
        info->pbi_uid != getuid() || info->pbi_ruid != getuid() || info->pbi_svuid != getuid()) return NO;
    char executablePath[PROC_PIDPATHINFO_MAXSIZE] = {0};
    if (proc_pidpath(application.processIdentifier, executablePath, sizeof(executablePath)) <= 0) return NO;
    NSString *actual = [[NSURL fileURLWithPath:[NSString stringWithUTF8String:executablePath]] URLByResolvingSymlinksInPath].path;
    if (![actual isEqual:expected]) return NO;
    if (path) *path = actual;
    return YES;
}

// Current-user processes whose resolved executable path satisfies `match`.
static NSArray<NSNumber *> *QTCurrentUserProcessIDs(BOOL (^match)(NSString *path), NSError **error) {
    int requested = proc_listpids(PROC_UID_ONLY, getuid(), NULL, 0);
    if (requested <= 0 || requested > 4 * 1024 * 1024) {
        QTFail(error, 18, @"无法检查当前用户的旧输入法进程，安装未继续。请稍后重试。", nil);
        return nil;
    }
    NSMutableData *storage = [NSMutableData dataWithLength:(NSUInteger)requested + 128 * sizeof(pid_t)];
    int actual = proc_listpids(PROC_UID_ONLY, getuid(), storage.mutableBytes, (int)storage.length);
    if (actual <= 0 || (NSUInteger)actual >= storage.length) {
        QTFail(error, 18, @"无法完整检查当前用户的旧输入法进程，安装未继续。请稍后重试。", nil);
        return nil;
    }
    NSMutableArray *result = [NSMutableArray array];
    const pid_t *pids = storage.bytes;
    for (NSUInteger index = 0; index < (NSUInteger)actual / sizeof(pid_t); index++) {
        pid_t pid = pids[index];
        if (pid <= 0) continue;
        struct proc_bsdinfo info = {0};
        if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof(info)) != sizeof(info) || info.pbi_uid != getuid()) continue;
        char executable[PROC_PIDPATHINFO_MAXSIZE] = {0};
        if (proc_pidpath(pid, executable, sizeof(executable)) <= 0) continue;
        NSString *path = [NSURL fileURLWithPath:[NSString stringWithUTF8String:executable]].URLByResolvingSymlinksInPath.path;
        if (match(path)) [result addObject:@(pid)];
    }
    return result;
}

static NSArray<NSNumber *> *QTInstalledProcessIDs(NSError **error) {
    // NSRunningApplication only tracks applications known to LaunchServices.
    // Detect an exact-path process that is not represented there, but never
    // terminate it using a pid alone. Such an installation must fail safely.
    NSMutableSet *paths = [NSMutableSet set];
    for (NSString *name in @[@"Ztype.app", @"QuietType.app"]) {
        NSURL *bundle = [QTInputMethodsDirectory() URLByAppendingPathComponent:name];
        if (QTAllowedInstallation(bundle))
            [paths addObject:[bundle.URLByResolvingSymlinksInPath URLByAppendingPathComponent:@"Contents/MacOS/QuietType"].path];
    }
    return QTCurrentUserProcessIDs(^BOOL(NSString *path) { return [paths containsObject:path]; }, error);
}

typedef NS_ENUM(NSInteger, QTProcessState) {
    QTProcessExited,
    QTProcessSameInstance,
    QTProcessUnverifiable
};

static QTProcessState QTIdentityState(QTProcessIdentity *identity) {
    if (identity.application.isTerminated) return QTProcessExited;
    NSRunningApplication *current = [NSRunningApplication runningApplicationWithProcessIdentifier:identity.pid];
    // A new application reusing the pid is not our original instance and must
    // never receive a termination request on the strength of that pid.
    if (current && ![current isEqual:identity.application]) return QTProcessExited;
    struct proc_bsdinfo info = {0};
    int size = proc_pidinfo(identity.pid, PROC_PIDTBSDINFO, 0, &info, sizeof(info));
    if (size != sizeof(info)) {
        return errno == ESRCH ? QTProcessExited : QTProcessUnverifiable;
    }
    if (info.pbi_start_tvsec != identity.startSeconds || info.pbi_start_tvusec != identity.startMicroseconds)
        return QTProcessExited;
    NSString *path = nil;
    if (!current || !QTReadOwnedProcess(current, &info, &path) || ![path isEqual:identity.executable])
        return QTProcessUnverifiable;
    return QTProcessSameInstance;
}

static void QTPumpMainRunLoop(void) {
    // Required for NSRunningApplication's cached termination properties and
    // input-source notifications to advance. All surrounding waits are bounded.
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, true);
}

static NSString *const QTLaunchServicesTool =
    @"/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister";

static void QTUnregisterFromLaunchServices(NSURL *bundle) {
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:QTLaunchServicesTool];
    task.arguments = @[@"-u", bundle.path];
    task.standardOutput = NSFileHandle.fileHandleWithNullDevice;
    task.standardError = NSFileHandle.fileHandleWithNullDevice;
    if ([task launchAndReturnError:NULL]) [task waitUntilExit];
}

// Backups (.app / .app.backup) with our bundle ID under App Backups.
static NSArray<NSURL *> *QTOldBackups(NSURL *library) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *backups = [library URLByAppendingPathComponent:@"Application Support/QuietType/App Backups" isDirectory:YES];
    NSDirectoryEnumerator *walk = [fm enumeratorAtURL:backups includingPropertiesForKeys:@[NSURLIsSymbolicLinkKey]
                                              options:NSDirectoryEnumerationSkipsHiddenFiles errorHandler:nil];
    NSMutableArray<NSURL *> *result = [NSMutableArray array];
    for (NSURL *item in walk) {
        if (walk.level > 2) { [walk skipDescendants]; continue; }
        if (![item.pathExtension isEqual:@"app"] && ![item.lastPathComponent hasSuffix:@".app.backup"]) continue;
        [walk skipDescendants];
        NSNumber *link = nil;
        [item getResourceValue:&link forKey:NSURLIsSymbolicLinkKey error:NULL];
        NSDictionary *info = [NSDictionary dictionaryWithContentsOfURL:[item URLByAppendingPathComponent:@"Contents/Info.plist"]];
        if (!link.boolValue && [info[@"CFBundleIdentifier"] isEqual:QTBundleID]) [result addObject:item];
    }
    return result;
}

NSArray<NSString *> *QTRetireStaleCopies(NSURL *library, NSURL *installed, NSArray<NSURL *> *registered,
                                         NSTimeInterval timeLimit, BOOL *timedOut, void (^unregister)(NSURL *bundle)) {
    // Every copy shares one bundle ID, and the input source is launched by that
    // ID. Any extra registered copy (old QuietType.app path, backups, unzipped
    // test packages) can win, which shows the old name, bounces selection or
    // starts a server that never connects. Keep exactly the installed copy.
    // This runs inside the install transaction, whose own rollback backup lives
    // in App Backups, so it only unregisters and never deletes files (#23).
    NSString *keep = installed.URLByResolvingSymlinksInPath.path;
    NSMutableSet<NSString *> *stale = [NSMutableSet set];
    for (NSURL *item in QTOldBackups(library)) [stale addObject:item.path];
    for (NSString *name in @[@"QuietType.app", @"Ztype.app"]) {
        NSURL *candidate = [library URLByAppendingPathComponent:[@"Input Methods" stringByAppendingPathComponent:name]];
        if (![candidate.URLByResolvingSymlinksInPath.path isEqual:keep]) [stale addObject:candidate.path];
    }
    for (NSURL *url in registered) {
        NSString *path = url.URLByResolvingSymlinksInPath.path;
        if (path.length && ![path isEqual:keep]) [stale addObject:url.path];
    }
    NSArray *retired = [stale.allObjects sortedArrayUsingSelector:@selector(compare:)];
    // A development Mac can hold ~200 registered test copies (#34): a few
    // workers run lsregister -u concurrently off the calling thread, and the
    // caller waits at most timeLimit. Late workers stop taking new paths;
    // the ones already running finish harmlessly in the background.
    NSMutableArray<NSString *> *queue = [retired mutableCopy];
    NSLock *lock = [NSLock new];
    __block BOOL stopped = NO;
    dispatch_group_t group = dispatch_group_create();
    NSUInteger workers = MIN((NSUInteger)8, queue.count);
    for (NSUInteger worker = 0; worker < workers; worker++) {
        dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            while (YES) {
                [lock lock];
                NSString *path = stopped ? nil : queue.firstObject;
                if (path) [queue removeObjectAtIndex:0];
                [lock unlock];
                if (!path) return;
                unregister([NSURL fileURLWithPath:path]);
            }
        });
    }
    BOOL late = dispatch_group_wait(group, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(MAX(0, timeLimit) * NSEC_PER_SEC))) != 0;
    if (late) { [lock lock]; stopped = YES; [lock unlock]; }
    if (timedOut) *timedOut = late;
    return retired;
}

NSArray<NSString *> *QTDeleteOldVersions(NSURL *library) {
    // Old versions are not kept at all (#15). Call only after an install has
    // committed: backups from earlier installers and staging folders left by
    // failed ones go; personal data in QuietType/ is never touched.
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableArray<NSString *> *deleted = [NSMutableArray array];
    for (NSURL *item in QTOldBackups(library))
        if ([fm removeItemAtURL:item error:NULL]) [deleted addObject:item.path];
    NSURL *backups = [library URLByAppendingPathComponent:@"Application Support/QuietType/App Backups" isDirectory:YES];
    for (NSURL *folder in [fm contentsOfDirectoryAtURL:backups includingPropertiesForKeys:nil options:0 error:NULL])
        rmdir(folder.path.fileSystemRepresentation);
    rmdir(backups.path.fileSystemRepresentation);
    NSURL *inputMethods = [library URLByAppendingPathComponent:@"Input Methods" isDirectory:YES];
    for (NSURL *item in [fm contentsOfDirectoryAtURL:inputMethods includingPropertiesForKeys:@[NSURLIsSymbolicLinkKey] options:0 error:NULL]) {
        NSNumber *link = nil;
        [item getResourceValue:&link forKey:NSURLIsSymbolicLinkKey error:NULL];
        if (link.boolValue || ![item.lastPathComponent hasPrefix:@".Ztype-stage-"]) continue;
        if ([fm removeItemAtURL:item error:NULL]) [deleted addObject:item.path];
    }
    return deleted;
}

@interface QTInstallerSession ()
@property(nonatomic, readwrite, copy) NSString *registrationSummary;
@property(nonatomic, readwrite, copy) NSString *registrationDiagnostics;
@property(nonatomic, readwrite) QTInstallerActivationState activationState;
@property(nonatomic, readwrite) BOOL sourcesListed;
@property(nonatomic, readwrite, copy) NSArray<NSString *> *appsToReopen;
@property(nonatomic, copy) NSDictionary *sandboxCacheDiagnostics;
@property(nonatomic, copy) NSDictionary *lastSnapshot;
@property(nonatomic, copy) NSDictionary *addListRefreshDiagnostics;
@property(nonatomic, strong) NSMutableDictionary *warmUpDiagnostics;
// Written by retireStaleCopiesForApplication: on the transaction thread.
@property(atomic, copy) NSDictionary *retireDiagnostics;
@property(nonatomic, copy) NSDictionary<NSString *, NSNumber *> *previousEnabled;
@property(nonatomic, copy) NSString *previousSelectedID;
@property(nonatomic, copy) NSString *previousSelectedBundleID;
@property(nonatomic, strong) NSURL *previousApplication;
@property(nonatomic) dev_t previousDevice;
@property(nonatomic) ino_t previousInode;
@property(nonatomic, strong) NSMutableSet<NSString *> *enabledBySession;
@property(nonatomic, strong) NSURL *installedApplication;
@property(nonatomic) dev_t installedDevice;
@property(nonatomic) ino_t installedInode;
@property(nonatomic, strong) NSMutableDictionary *requestStatuses;
@property(nonatomic, strong) NSMutableDictionary *lastLaunchDiagnostics;
@property(nonatomic) BOOL captured;
@property(nonatomic) BOOL busy;
@end

@implementation QTInstallerSession

- (instancetype)init {
    if ((self = [super init])) {
        _registrationSummary = @"尚未注册输入法。";
        _registrationDiagnostics = @"尚无注册诊断。";
        _activationState = QTInstallerActivationStateUnknown;
        _enabledBySession = [NSMutableSet set];
        _requestStatuses = [NSMutableDictionary dictionary];
        _appsToReopen = @[];
    }
    return self;
}

- (BOOL)requireMainThread:(NSError **)error {
    return NSThread.isMainThread || QTFail(error, 3, @"输入法注册和暂停必须在主线程执行。", nil);
}

- (BOOL)validatePayload:(NSURL *)application error:(NSError **)error {
    return QTValidateSignedPayload(application, error);
}

- (void)recordRegistrationSnapshot:(NSDictionary *)snapshot {
    [self storeRegistrationDiagnostics:snapshot];
    self.activationState = QTRegistrationSnapshotIsReady(snapshot) ? QTInstallerActivationStateReady : QTInstallerActivationStatePending;
    self.sourcesListed = QTSnapshotListsSources(snapshot);
    if (self.activationState == QTInstallerActivationStateReady)
        self.registrationSummary = @"Ztype 拼音已注册并启用，可从菜单栏的输入法列表选择。";
    else if (self.sourcesListed)
        self.registrationSummary = @"Ztype 已装好，等用户在键盘设置里添加（macOS 27 不允许程序自己启用第三方输入法）。";
    else
        self.registrationSummary = @"Ztype 已装好，但系统暂时没有列出它；请重新打开安装器再试。";
}

- (void)storeRegistrationDiagnostics:(NSDictionary *)snapshot {
    self.lastSnapshot = snapshot;
    NSMutableDictionary *details = [snapshot mutableCopy] ?: [NSMutableDictionary dictionary];
    if (self.lastLaunchDiagnostics.count) details[@"lastLaunch"] = [self.lastLaunchDiagnostics copy];
    if (self.retireDiagnostics.count) details[@"retire"] = self.retireDiagnostics;
    if (self.sandboxCacheDiagnostics.count) details[@"sandboxCaches"] = self.sandboxCacheDiagnostics;
    if (self.addListRefreshDiagnostics.count) details[@"addListRefresh"] = self.addListRefreshDiagnostics;
    if (self.warmUpDiagnostics.count) details[@"warmUp"] = [self.warmUpDiagnostics copy];
    NSData *json = [NSJSONSerialization dataWithJSONObject:details options:NSJSONWritingSortedKeys error:NULL];
    self.registrationDiagnostics = [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding] ?: @"注册诊断暂不可用。";
}

- (void)attachRegistrationError:(NSError **)error phase:(NSString *)phase started:(CFAbsoluteTime)started {
    NSDictionary *snapshot = QTReadRegistrationSnapshot(phase, self.requestStatuses, started);
    [self storeRegistrationDiagnostics:snapshot];
    self.activationState = QTInstallerActivationStateUnknown;
    if (error && *error) {
        NSMutableDictionary *details = [(*error).userInfo mutableCopy];
        details[@"QTRegistrationState"] = snapshot;
        details[QTDiagnosticsTextKey] = [@"注册状态（不含输入内容）：" stringByAppendingString:self.registrationDiagnostics];
        *error = [NSError errorWithDomain:(*error).domain code:(*error).code userInfo:details];
    }
}

- (BOOL)installedApplicationStillValid:(NSError **)error adoptIfNeeded:(BOOL)adopt {
    NSURL *application = self.installedApplication;
    struct stat identity = {0};
    if (!application && adopt) application = [QTInputMethodsDirectory() URLByAppendingPathComponent:@"Ztype.app"];
    if (!application || !QTAllowedInstallation(application) ||
        ![application.lastPathComponent isEqual:@"Ztype.app"] || !QTReadApplicationIdentity(application, &identity))
        return QTFail(error, 24, @"无法确认已安装 Ztype 的普通目录及应用身份。请检查安装状态后重试。", nil);
    if (self.installedApplication && (identity.st_dev != self.installedDevice || identity.st_ino != self.installedInode))
        return QTFail(error, 25, @"安装路径中的应用身份已经改变，未操作该应用的输入源。请重新打开安装器检查。", nil);
    if (![self validatePayload:application error:error]) return NO;
    if (!QTApplicationHasIdentity(application, identity.st_dev, identity.st_ino))
        return QTFail(error, 25, @"验证期间已安装应用身份改变，未操作其输入源。请重新检查。", nil);
    if (!self.installedApplication) {
        self.installedApplication = application;
        self.installedDevice = identity.st_dev;
        self.installedInode = identity.st_ino;
    }
    return YES;
}

- (BOOL)selectSource:(TISInputSourceRef)source error:(NSError **)error {
    NSString *identifier = QTSourceString(source, kTISPropertyInputSourceID);
    NSString *bundleID = QTSourceString(source, kTISPropertyBundleID);
    if (!QTStatus(error, TISSelectInputSource(source), @"切换输入源")) return NO;
    CFAbsoluteTime end = CFAbsoluteTimeGetCurrent() + 1.5;
    do {
        TISInputSourceRef selected = TISCopyCurrentKeyboardInputSource();
        BOOL matches = [QTSourceString(selected, kTISPropertyInputSourceID) isEqual:identifier] &&
                       (!bundleID || [QTSourceString(selected, kTISPropertyBundleID) isEqual:bundleID]);
        if (selected) CFRelease(selected);
        if (matches) return YES;
        QTPumpMainRunLoop();
    } while (CFAbsoluteTimeGetCurrent() < end);
    return QTFail(error, 4, @"系统没有确认输入源切换。请在菜单栏手动选择 ABC 后重试。", nil);
}

// Ends every running copy of the input method: a normal quit first, then a
// forced one. The user accepted losing an unfinished composition (#21), so
// the installer never asks them to switch input sources or log out.
- (void)stopRunningCopies {
    NSMutableArray<NSRunningApplication *> *applications = [NSMutableArray array];
    for (NSRunningApplication *application in [NSRunningApplication runningApplicationsWithBundleIdentifier:QTBundleID]) {
        if (application.isTerminated || application.processIdentifier == getpid()) continue;
        [applications addObject:application];
        [application terminate];
    }
    NSArray<NSNumber *> *untracked = QTInstalledProcessIDs(NULL) ?: @[];
    CFAbsoluteTime end = CFAbsoluteTimeGetCurrent() + 1.0;
    BOOL running;
    do {
        running = NO;
        for (NSRunningApplication *application in applications) if (!application.isTerminated) running = YES;
        if (!running) break;
        QTPumpMainRunLoop();
    } while (CFAbsoluteTimeGetCurrent() < end);
    for (NSRunningApplication *application in applications) if (!application.isTerminated) [application forceTerminate];
    // Processes LaunchServices does not track: matched by exact executable
    // path and current user in QTInstalledProcessIDs.
    for (NSNumber *pid in [untracked arrayByAddingObjectsFromArray:QTInstalledProcessIDs(NULL) ?: @[]])
        kill(pid.intValue, SIGKILL);
    end = CFAbsoluteTimeGetCurrent() + 1.0;
    do {
        running = NO;
        for (NSRunningApplication *application in applications) if (!application.isTerminated) running = YES;
        if (!running && ![QTInstalledProcessIDs(NULL) count]) break;
        QTPumpMainRunLoop();
    } while (CFAbsoluteTimeGetCurrent() < end);
}

- (BOOL)pauseExistingInputMethod:(NSError **)error {
    if (![self requireMainThread:error]) return NO;
    if (self.busy || self.captured) return QTFail(error, 5, @"输入法安装操作已在进行中。", nil);
    self.busy = YES;
    self.activationState = QTInstallerActivationStateUnknown;
    @try {
        // Remember enough to restore the previous input method on rollback.
        NSArray *sources = CFBridgingRelease(TISCreateInputSourceList(NULL, true)) ?: @[];
        NSMutableDictionary *states = [NSMutableDictionary dictionary];
        for (id item in sources) {
            TISInputSourceRef source = (__bridge TISInputSourceRef)item;
            if (!QTIsOurSource(source)) continue;
            id enabled = QTEnabledState(source);
            if ([enabled isKindOfClass:NSNumber.class]) states[QTSourceString(source, kTISPropertyInputSourceID)] = enabled;
        }
        self.previousEnabled = states;
        TISInputSourceRef selected = TISCopyCurrentKeyboardInputSource();
        self.previousSelectedID = QTSourceString(selected, kTISPropertyInputSourceID);
        self.previousSelectedBundleID = QTSourceString(selected, kTISPropertyBundleID);
        if (selected) CFRelease(selected);
        for (NSString *name in @[@"Ztype.app", @"QuietType.app"]) {
            NSURL *candidate = [QTInputMethodsDirectory() URLByAppendingPathComponent:name];
            struct stat existing = {0};
            if (lstat(candidate.path.fileSystemRepresentation, &existing) == 0 && QTReadApplicationIdentity(candidate, &existing)) {
                self.previousApplication = candidate;
                self.previousDevice = existing.st_dev;
                self.previousInode = existing.st_ino;
                break;
            }
        }
        self.captured = YES;

        // Move typing to a system English layout so nothing is routed to the
        // input method while it is replaced. No confirmation is awaited.
        for (id candidate in sources) {
            TISInputSourceRef source = (__bridge TISInputSourceRef)candidate;
            NSString *identifier = QTSourceString(source, kTISPropertyInputSourceID);
            if (([identifier isEqual:@"com.apple.keylayout.ABC"] || [identifier isEqual:@"com.apple.keylayout.US"] ||
                 [identifier hasPrefix:@"com.apple.keylayout."]) &&
                QTSourceBool(source, kTISPropertyInputSourceIsEnabled) &&
                QTSourceBool(source, kTISPropertyInputSourceIsASCIICapable) &&
                QTSourceBool(source, kTISPropertyInputSourceIsSelectCapable)) {
                TISSelectInputSource(source);
                break;
            }
        }
        [self stopRunningCopies];
        self.registrationSummary = @"旧输入法已结束，正在替换。";
        return YES;
    } @finally {
        self.busy = NO;
    }
}

- (BOOL)registerAndEnableApplication:(NSURL *)application error:(NSError **)error {
    if (![self requireMainThread:error]) return NO;
    if (self.busy || !self.captured) return QTFail(error, 12, @"请先完成旧输入法暂停操作。", nil);
    self.busy = YES;
    self.activationState = QTInstallerActivationStateUnknown;
    self.requestStatuses = [@{@"launchServices": @"notRequested", @"register": @"notRequested",
                             @"enableParent": @"notRequested", @"enableMode": @"notRequested"} mutableCopy];
    CFAbsoluteTime started = CFAbsoluteTimeGetCurrent();
    NSString *phase = @"validateInstalledApplication";
    BOOL success = NO;
    @try {
        struct stat identity = {0};
        if (!QTAllowedInstallation(application) || ![application.lastPathComponent isEqual:@"Ztype.app"] ||
            !QTReadApplicationIdentity(application, &identity))
            return QTFail(error, 13, @"只能注册当前用户输入法目录中身份可确认的 Ztype.app。", nil);
        if (![self validatePayload:application error:error]) return NO;
        if (!QTApplicationHasIdentity(application, identity.st_dev, identity.st_ino))
            return QTFail(error, 25, @"验证期间安装应用身份改变，未注册该应用。", nil);
        self.installedApplication = application;
        self.installedDevice = identity.st_dev;
        self.installedInode = identity.st_ino;

        phase = @"stopRelaunchedCopies";
        [self stopRunningCopies];
        // Stale copies were already retired off the main thread, before this
        // call (retireStaleCopiesForApplication:), so no lsregister runs here.

        phase = @"launchServicesRegistration";
        OSStatus status = LSRegisterURL((__bridge CFURLRef)application, true);
        self.requestStatuses[@"launchServices"] = @(status);
        if (!QTStatus(error, status, @"登记 Ztype 应用")) return NO;
        phase = @"inputSourceRegistration";
        status = TISRegisterInputSource((__bridge CFURLRef)application);
        self.requestStatuses[@"register"] = @(status);
        if (!QTStatus(error, status, @"注册 Ztype 输入法")) return NO;

        phase = @"discoverRegisteredSources";
        CFAbsoluteTime end = CFAbsoluteTimeGetCurrent() + 2.0;
        NSDictionary *snapshot = nil;
        do {
            snapshot = QTReadRegistrationSnapshot(phase, self.requestStatuses, started);
            if ([snapshot[@"allEnumerationKnown"] boolValue] &&
                [snapshot[@"parents"] count] && [snapshot[@"modes"] count]) break;
            if (CFAbsoluteTimeGetCurrent() >= end) break;
            QTPumpMainRunLoop();
        } while (YES);

        if ([snapshot[@"allEnumerationKnown"] boolValue] &&
            [snapshot[@"parents"] count] && [snapshot[@"modes"] count]) {
            phase = @"enableParent";
            if (QTCanRequestEnable(snapshot, YES)) {
                if (!QTApplicationHasIdentity(application, self.installedDevice, self.installedInode))
                    return QTFail(error, 25, @"启用前安装应用身份改变，未操作其输入源。", nil);
                id parent = QTSourceForEnable(YES);
                if (parent) {
                    status = TISEnableInputSource((__bridge TISInputSourceRef)parent);
                    self.requestStatuses[@"enableParent"] = @(status);
                    if (!QTStatus(error, status, @"启用 Ztype 输入法")) return NO;
                    [self.enabledBySession addObject:QTBundleID];
                }
            }
            // A mode can only be enabled after its parent is actually enabled.
            // An acknowledged request is not enough, so wait for a new snapshot.
            phase = @"confirmParentEnabled";
            end = CFAbsoluteTimeGetCurrent() + 2.0;
            do {
                snapshot = QTReadRegistrationSnapshot(phase, self.requestStatuses, started);
                if (QTParentRegistrationEnabled(snapshot)) break;
                if (CFAbsoluteTimeGetCurrent() >= end) break;
                QTPumpMainRunLoop();
            } while (YES);
            if (QTParentRegistrationEnabled(snapshot)) {
                phase = @"enableMode";
                // Retained true preferences are never rewritten. For a new or
                // disabled mode request enable once; noErr may still be a no-op
                // on some macOS versions, which is Pending rather than Ready.
                if (QTCanRequestEnable(snapshot, NO)) {
                    if (!QTApplicationHasIdentity(application, self.installedDevice, self.installedInode))
                        return QTFail(error, 25, @"启用前安装应用身份改变，未操作其输入源。", nil);
                    id mode = QTSourceForEnable(NO);
                    if (mode) {
                        status = TISEnableInputSource((__bridge TISInputSourceRef)mode);
                        self.requestStatuses[@"enableMode"] = @(status);
                        if (!QTStatus(error, status, @"启用 Ztype 拼音")) return NO;
                        [self.enabledBySession addObject:QTModeID];
                    }
                }
                phase = @"confirmModeAvailable";
                end = CFAbsoluteTimeGetCurrent() + 2.0;
                do {
                    snapshot = QTReadRegistrationSnapshot(phase, self.requestStatuses, started);
                    if (QTRegistrationSnapshotIsReady(snapshot)) break;
                    if (CFAbsoluteTimeGetCurrent() >= end) break;
                    QTPumpMainRunLoop();
                } while (YES);
            }
        }
        if (!QTApplicationHasIdentity(application, self.installedDevice, self.installedInode))
            return QTFail(error, 25, @"注册期间安装应用身份改变，安装未被确认为成功。", nil);
        [self recordRegistrationSnapshot:snapshot];
        success = YES;
        return YES;
    } @finally {
        if (!success) [self attachRegistrationError:error phase:phase started:started];
        self.busy = NO;
    }
}

- (BOOL)refreshInstalledInputMethod:(NSError **)error {
    if (![self requireMainThread:error]) return NO;
    if (self.busy) return QTFail(error, 16, @"输入法安装操作仍在进行中。", nil);
    self.busy = YES;
    self.activationState = QTInstallerActivationStateUnknown;
    CFAbsoluteTime started = CFAbsoluteTimeGetCurrent();
    BOOL success = NO;
    @try {
        if (![self installedApplicationStillValid:error adoptIfNeeded:YES]) return NO;
        NSDictionary *snapshot = nil;
        CFAbsoluteTime end = CFAbsoluteTimeGetCurrent() + 2.0;
        do {
            snapshot = QTReadRegistrationSnapshot(@"readOnlyRefresh", self.requestStatuses, started);
            if (QTRegistrationSnapshotIsReady(snapshot)) break;
            if (CFAbsoluteTimeGetCurrent() >= end) break;
            QTPumpMainRunLoop();
        } while (YES);
        if (!QTApplicationHasIdentity(self.installedApplication, self.installedDevice, self.installedInode))
            return QTFail(error, 25, @"检查期间已安装应用身份改变，未确认其输入源状态。", nil);
        [self recordRegistrationSnapshot:snapshot];
        success = YES;
        return YES;
    } @finally {
        if (!success) {
            self.registrationSummary = @"无法确认已安装 Ztype 的状态，未操作任何输入源。";
            [self attachRegistrationError:error phase:@"readOnlyRefreshValidationFailed" started:started];
        }
        self.busy = NO;
    }
}

- (void)restorePreviousState {
    if (!NSThread.isMainThread || self.busy || !self.captured) return;
    self.busy = YES;
    NSMutableArray<NSString *> *failures = [NSMutableArray array];
    @try {
        // A failed transaction may deliberately leave a competing directory
        // at the original path and preserve our backup elsewhere. A URL alone
        // must never grant that competing app the original input-source state.
        BOOL canRestoreOwn = self.previousApplication &&
            QTApplicationHasIdentity(self.previousApplication, self.previousDevice, self.previousInode);
        if (self.previousApplication && !canRestoreOwn)
            [failures addObject:@"原输入法目录尚未还原或身份已改变，已保留英文键盘；请检查备份并手动恢复"];
        if (canRestoreOwn) {
            // Registration may have unregistered this path from LaunchServices.
            LSRegisterURL((__bridge CFURLRef)self.previousApplication, true);
            OSStatus status = TISRegisterInputSource((__bridge CFURLRef)self.previousApplication);
            if (status != noErr) {
                [failures addObject:[NSString stringWithFormat:@"旧输入法重新注册失败（%d）", (int)status]];
                canRestoreOwn = NO;
            }
            if (!QTApplicationHasIdentity(self.previousApplication, self.previousDevice, self.previousInode)) {
                [failures addObject:@"恢复期间原输入法目录身份改变，未恢复其启用状态"];
                canRestoreOwn = NO;
            }
        }
        BOOL wantMode = self.previousEnabled[QTModeID].boolValue;
        BOOL wantParent = self.previousEnabled[QTBundleID].boolValue;
        for (NSString *identifier in (canRestoreOwn ? @[QTBundleID, QTModeID] : @[])) {
            if (!QTApplicationHasIdentity(self.previousApplication, self.previousDevice, self.previousInode)) {
                canRestoreOwn = NO;
                [failures addObject:@"恢复期间原输入法目录身份改变，未继续启用输入源"];
                break;
            }
            BOOL desired = [identifier isEqual:QTBundleID] ? (wantParent || wantMode) : wantMode;
            id item = QTFindSource(QTAllSources(), identifier, QTBundleID);
            if (!item) {
                if (desired) [failures addObject:@"原输入源暂不可用"];
                continue;
            }
            TISInputSourceRef source = (__bridge TISInputSourceRef)item;
            if (desired && !QTSourceBool(source, kTISPropertyInputSourceIsEnabled)) {
                OSStatus status = TISEnableInputSource(source);
                if (status != noErr) [failures addObject:[NSString stringWithFormat:@"恢复输入源启用状态失败（%d）", (int)status]];
            }
        }
        for (NSString *identifier in (canRestoreOwn ? @[QTModeID, QTBundleID] : @[])) {
            if (!QTApplicationHasIdentity(self.previousApplication, self.previousDevice, self.previousInode)) {
                canRestoreOwn = NO;
                [failures addObject:@"恢复期间原输入法目录身份改变，未继续修改输入源"];
                break;
            }
            BOOL desired = [identifier isEqual:QTBundleID] ? wantParent : wantMode;
            id item = QTFindSource(QTAllSources(), identifier, QTBundleID);
            TISInputSourceRef source = (__bridge TISInputSourceRef)item;
            if (source && !desired && QTSourceBool(source, kTISPropertyInputSourceIsEnabled)) {
                OSStatus status = TISDisableInputSource(source);
                if (status != noErr) [failures addObject:[NSString stringWithFormat:@"恢复输入源停用状态失败（%d）", (int)status]];
            }
        }
        for (NSString *identifier in (canRestoreOwn ? self.previousEnabled : @{})) {
            TISInputSourceRef source = (__bridge TISInputSourceRef)QTFindSource(QTAllSources(), identifier, QTBundleID);
            if (!source || QTSourceBool(source, kTISPropertyInputSourceIsEnabled) != self.previousEnabled[identifier].boolValue)
                [failures addObject:@"系统未确认原启用状态"];
        }
        if (!self.previousApplication) {
            // First-install rollback can undo only the sources enabled by this
            // session. Never enable a stale source that has no original app.
            for (NSString *identifier in @[QTModeID, QTBundleID]) {
                if (![self.enabledBySession containsObject:identifier]) continue;
                BOOL absent = YES;
                for (NSString *name in @[@"Ztype.app", @"QuietType.app"]) {
                    struct stat entry = {0};
                    NSURL *path = [QTInputMethodsDirectory() URLByAppendingPathComponent:name];
                    if (lstat(path.path.fileSystemRepresentation, &entry) == 0 || errno != ENOENT) absent = NO;
                }
                if (!absent) {
                    [failures addObject:@"安装路径出现其它目录，未修改该目录对应的输入源；请手动检查"];
                    break;
                }
                TISInputSourceRef source = (__bridge TISInputSourceRef)QTFindSource(QTAllSources(), identifier, QTBundleID);
                if (source && QTSourceBool(source, kTISPropertyInputSourceIsEnabled)) {
                    OSStatus status = TISDisableInputSource(source);
                    if (status != noErr)
                        [failures addObject:[NSString stringWithFormat:@"撤销新输入源启用状态失败（%d）", (int)status]];
                }
            }
            if (wantMode || wantParent) [failures addObject:@"原目录不存在，未重新启用残留的旧输入源"];
        }
        BOOL previousSelectionIsOwn = [self.previousSelectedBundleID isEqual:QTBundleID] ||
            [self.previousSelectedID isEqual:QTBundleID] || [self.previousSelectedID isEqual:QTModeID];
        BOOL maySelectPrevious = !previousSelectionIsOwn || (canRestoreOwn &&
            QTApplicationHasIdentity(self.previousApplication, self.previousDevice, self.previousInode));
        if (self.previousSelectedID && maySelectPrevious) {
            id selected = QTFindSource(QTAllSources(), self.previousSelectedID, self.previousSelectedBundleID);
            NSError *selectionError = nil;
            if (!selected || ![self selectSource:(__bridge TISInputSourceRef)selected error:&selectionError])
                [failures addObject:selectionError.localizedDescription ?: @"原选中输入源暂不可用"];
        }
        self.registrationSummary = failures.count ?
            [@"安装已撤回，但系统输入源状态需要手动恢复：" stringByAppendingString:[failures componentsJoinedByString:@"；"]] :
            @"已恢复安装前的输入源状态。";
    } @finally {
        self.captured = NO;
        self.busy = NO;
    }
}

// The single running instance whose bundle is exactly the installed one, or
// nil (none, several, or another path). Never a basis for selection alone.
static NSRunningApplication *QTExactRunningApplication(NSURL *applicationURL) {
    NSString *expected = applicationURL.URLByResolvingSymlinksInPath.path;
    NSRunningApplication *found = nil;
    for (NSRunningApplication *running in [NSRunningApplication runningApplicationsWithBundleIdentifier:QTBundleID]) {
        if (running.isTerminated) continue;
        if (found || ![running.bundleURL.URLByResolvingSymlinksInPath.path isEqual:expected]) return nil;
        found = running;
    }
    return found;
}

- (void)reportLaunchWait:(CFAbsoluteTime)started {
    if (self.launchWaitHandler) self.launchWaitHandler(MAX(0, CFAbsoluteTimeGetCurrent() - started));
}

- (QTProcessIdentity *)ensureInstalledApplicationRunning:(NSError **)error {
    NSURL *applicationURL = self.installedApplication;
    CFAbsoluteTime started = CFAbsoluteTimeGetCurrent();
    // One budget covers the launch request and the identity confirmation. A
    // fresh unnotarized install is scanned by Gatekeeper/XProtect before it
    // runs (measured ~3.4 s on an M1, more on slower or busier Macs); only a
    // real failure waits the whole budget (#29).
    CFAbsoluteTime deadline = started + QTLaunchWaitSeconds;
    self.lastLaunchDiagnostics = [@{@"phase": @"preflight", @"requestSent": @NO,
        @"expectedBundleID": QTBundleID, @"installedName": @"Ztype.app",
        @"expectedApplicationPath": applicationURL.path ?: (id)NSNull.null,
        @"clientInputVerified": @NO} mutableCopy];
    if (!applicationURL || !QTApplicationHasIdentity(applicationURL, self.installedDevice, self.installedInode)) {
        self.activationState = QTInstallerActivationStateUnknown;
        QTFail(error, 25, @"启动前已安装应用身份改变，未启动或切换输入法。", nil);
        return nil;
    }

    NSRunningApplication *application = nil;
    for (NSRunningApplication *running in [NSRunningApplication runningApplicationsWithBundleIdentifier:QTBundleID]) {
        if (running.isTerminated) continue;
        if (application || ![running.bundleURL.URLByResolvingSymlinksInPath.path
                             isEqual:applicationURL.URLByResolvingSymlinksInPath.path]) {
            self.lastLaunchDiagnostics[@"phase"] = @"otherInstancePresent";
            self.lastLaunchDiagnostics[@"otherInstancePath"] = running.bundleURL.path ?: (id)NSNull.null;
            QTFail(error, 26, @"另一个位置或多个 Ztype 输入法实例正在运行。未另开实例或切换输入法；请退出其它副本后重试。", nil);
            return nil;
        }
        application = running;
    }
    NSArray *existingPIDs = QTInstalledProcessIDs(error);
    if (!existingPIDs) return nil;
    for (NSNumber *pid in existingPIDs) {
        if (!application || pid.intValue != application.processIdentifier) {
            self.lastLaunchDiagnostics[@"phase"] = @"untrackedInstancePresent";
            QTFail(error, 26, @"已有无法安全确认的输入法进程。未另开实例或切换输入法；请稍后重试。", nil);
            return nil;
        }
    }

    if (!application) {
        self.lastLaunchDiagnostics[@"phase"] = @"requestExactApplicationLaunch";
        self.lastLaunchDiagnostics[@"requestSent"] = @YES;
        self.lastLaunchDiagnostics[@"launchMethod"] = @"open";
        // #46: /usr/bin/open, not NSWorkspace. An app started by NSWorkspace
        // is recorded as the installer's subordinate (parentASN), and macOS 27
        // then keeps the quit installer in the Dock ("停止在后台运行").
        NSTask *opener = QTBackgroundOpenTask(applicationURL);
        __block BOOL acceptsCompletion = YES;
        __block BOOL completed = NO;
        __block BOOL openSucceeded = NO;
        __block int openStatus = 0;
        opener.terminationHandler = ^(NSTask *finished) {
            // NSTask calls this on a private queue. All shared state is
            // serialized on main; a late callback changes nothing.
            int status = finished.terminationStatus;
            BOOL exited = finished.terminationReason == NSTaskTerminationReasonExit;
            void (^accept)(void) = ^{
                if (!acceptsCompletion) return;
                openStatus = status;
                openSucceeded = exited && status == 0;
                completed = YES;
            };
            // Not the GCD main queue: begin-use may itself run inside a
            // main-queue block (after install), and that queue is not
            // re-entered while the run loop is pumped there (#29).
            if (NSThread.isMainThread) accept();
            else {
                CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopDefaultMode, accept);
                CFRunLoopWakeUp(CFRunLoopGetMain());
            }
        };
        NSError *spawnError = nil;
        if (![opener launchAndReturnError:&spawnError]) {
            acceptsCompletion = NO;
            self.lastLaunchDiagnostics[@"phase"] = @"launchRequestFailed";
            if (spawnError) {
                self.lastLaunchDiagnostics[@"errorDomain"] = spawnError.domain;
                self.lastLaunchDiagnostics[@"errorCode"] = @(spawnError.code);
            }
            QTFail(error, 27, @"系统未能启动已安装的 Ztype。未继续切换输入法。", spawnError);
            return nil;
        }
        // open exits once Launch Services has started the app; the process
        // must also be visible. If open has not exited while one exact-path
        // instance has been running for a while, continue with that instance;
        // the confirmation loop below applies every identity check.
        NSRunningApplication *appeared = nil;
        CFAbsoluteTime appearedSince = -1;
        while (CFAbsoluteTimeGetCurrent() < deadline) {
            if (completed && !openSucceeded) break;
            NSRunningApplication *running = QTExactRunningApplication(applicationURL);
            if (!running || ![running isEqual:appeared]) appearedSince = running ? CFAbsoluteTimeGetCurrent() : -1;
            appeared = running;
            if (appeared && (completed || CFAbsoluteTimeGetCurrent() - appearedSince >= QTLaunchCompletionGrace)) break;
            [self reportLaunchWait:started];
            QTPumpMainRunLoop();
        }
        acceptsCompletion = NO;
        if (completed) self.lastLaunchDiagnostics[@"openExitStatus"] = @(openStatus);
        if (completed && !openSucceeded) {
            self.lastLaunchDiagnostics[@"phase"] = @"launchRequestFailed";
            QTFail(error, 27, [NSString stringWithFormat:@"系统未能启动已安装的 Ztype（open 退出码 %d）。未继续切换输入法。", openStatus], nil);
            return nil;
        }
        if (!appeared || (!completed && CFAbsoluteTimeGetCurrent() - appearedSince < QTLaunchCompletionGrace)) {
            self.lastLaunchDiagnostics[@"phase"] = @"launchRequestTimedOut";
            QTFail(error, 28, @"Ztype 已装好，但还没启动完。", nil);
            return nil;
        }
        if (!completed) self.lastLaunchDiagnostics[@"launchCompletionMissing"] = @YES;
        application = appeared;
    } else {
        self.lastLaunchDiagnostics[@"reusedRunningInstance"] = @YES;
    }

    QTProcessIdentity *identity = nil;
    CFAbsoluteTime stableSince = -1;
    BOOL observedVerifiedInstance = NO;
    self.lastLaunchDiagnostics[@"phase"] = @"confirmApplicationLaunch";
    do {
        if (!QTApplicationHasIdentity(applicationURL, self.installedDevice, self.installedInode)) {
            self.activationState = QTInstallerActivationStateUnknown;
            QTFail(error, 25, @"启动期间安装路径中的应用身份改变，未切换输入法。", nil);
            return nil;
        }
        self.lastLaunchDiagnostics[@"pid"] = @(application.processIdentifier);
        self.lastLaunchDiagnostics[@"finishedLaunching"] = @(application.isFinishedLaunching);
        self.lastLaunchDiagnostics[@"terminated"] = @(application.isTerminated);
        self.lastLaunchDiagnostics[@"actualBundleID"] = application.bundleIdentifier ?: (id)NSNull.null;
        self.lastLaunchDiagnostics[@"actualApplicationPath"] = application.bundleURL.path ?: (id)NSNull.null;
        self.lastLaunchDiagnostics[@"actualExecutablePath"] = application.executableURL.path ?: (id)NSNull.null;
        self.lastLaunchDiagnostics[@"elapsedSeconds"] = @(MAX(0, CFAbsoluteTimeGetCurrent() - started));
        if (application.isTerminated) {
            QTFail(error, 30, @"Ztype 启动后已经退出，未继续切换。请复制诊断以便检查启动问题。", nil);
            return nil;
        }
        NSString *expectedBundlePath = applicationURL.URLByResolvingSymlinksInPath.path;
        NSString *expectedExecutable = [applicationURL.URLByResolvingSymlinksInPath
                                       URLByAppendingPathComponent:@"Contents/MacOS/QuietType"].path;
        if ((application.bundleIdentifier && ![application.bundleIdentifier isEqual:QTBundleID]) ||
            (application.bundleURL && ![application.bundleURL.URLByResolvingSymlinksInPath.path isEqual:expectedBundlePath]) ||
            (application.executableURL && ![application.executableURL.URLByResolvingSymlinksInPath.path isEqual:expectedExecutable])) {
            QTFail(error, 29, @"系统返回的运行应用不是此次安装的 Ztype，未切换输入法。", nil);
            return nil;
        }
        if (!identity) {
            struct proc_bsdinfo info = {0};
            NSString *executable = nil;
            if (QTReadOwnedProcess(application, &info, &executable)) {
                identity = [QTProcessIdentity new];
                identity.application = application;
                identity.pid = application.processIdentifier;
                identity.startSeconds = info.pbi_start_tvsec;
                identity.startMicroseconds = info.pbi_start_tvusec;
                identity.executable = executable;
                self.lastLaunchDiagnostics[@"startSeconds"] = @(identity.startSeconds);
                self.lastLaunchDiagnostics[@"startMicroseconds"] = @(identity.startMicroseconds);
                self.lastLaunchDiagnostics[@"processUID"] = @(info.pbi_uid);
            } else if (info.pbi_pid == (uint32_t)application.processIdentifier &&
                       (info.pbi_uid != getuid() || info.pbi_ruid != getuid() || info.pbi_svuid != getuid())) {
                QTFail(error, 29, @"Ztype 运行进程不属于当前用户，未切换输入法。", nil);
                return nil;
            }
        }
        QTProcessState state = identity ? QTIdentityState(identity) : QTProcessUnverifiable;
        if (identity && state == QTProcessExited) {
            QTFail(error, 30, @"Ztype 启动进程已退出或被替换，未切换输入法。", nil);
            return nil;
        }
        if (observedVerifiedInstance && state != QTProcessSameInstance) {
            QTFail(error, 29, @"无法继续确认同一个 Ztype 运行进程，未切换输入法。", nil);
            return nil;
        }
        if (state == QTProcessSameInstance && application.isFinishedLaunching) {
            observedVerifiedInstance = YES;
            if (stableSince < 0) stableSince = CFAbsoluteTimeGetCurrent();
            if (CFAbsoluteTimeGetCurrent() - stableSince >= 0.25) {
                // Do not permit a concurrent launch to create two providers of
                // the same IMK connection while we were waiting.
                for (NSRunningApplication *running in [NSRunningApplication runningApplicationsWithBundleIdentifier:QTBundleID]) {
                    if (!running.isTerminated && ![running isEqual:application]) {
                        QTFail(error, 26, @"启动期间出现另一个输入法实例，未继续切换。", nil);
                        return nil;
                    }
                }
                NSArray *pids = QTInstalledProcessIDs(error);
                if (!pids) return nil;
                for (NSNumber *pid in pids) if (pid.intValue != identity.pid) {
                    QTFail(error, 26, @"启动期间出现无法确认的输入法实例，未继续切换。", nil);
                    return nil;
                }
                self.lastLaunchDiagnostics[@"phase"] = @"applicationLaunchConfirmed";
                return identity;
            }
        } else {
            stableSince = -1;
        }
        if (CFAbsoluteTimeGetCurrent() >= deadline) break;
        [self reportLaunchWait:started];
        QTPumpMainRunLoop();
    } while (YES);
    QTFail(error, 31, @"Ztype 已装好，但还没启动完。", nil);
    return nil;
}

- (void)attachLaunchError:(NSError **)error started:(CFAbsoluteTime)started {
    NSDictionary *snapshot = QTReadRegistrationSnapshot(@"beginUseFailed", self.requestStatuses, started);
    [self storeRegistrationDiagnostics:snapshot];
    if (error && *error) {
        NSMutableDictionary *details = [(*error).userInfo mutableCopy];
        details[@"QTLaunchState"] = [self.lastLaunchDiagnostics copy] ?: @{};
        details[QTDiagnosticsTextKey] = [@"启动与输入源状态（不含输入内容）：" stringByAppendingString:self.registrationDiagnostics];
        *error = [NSError errorWithDomain:(*error).domain code:(*error).code userInfo:details];
    }
}

- (BOOL)selectInstalledInputMethod:(NSError **)error {
    if (![self requireMainThread:error]) return NO;
    if (self.busy) return QTFail(error, 16, @"输入法安装操作仍在进行中。", nil);
    // A cached Ready value is not authority to launch a possibly replaced app.
    // Refresh revalidates the pinned bundle and performs no activation itself.
    if (![self refreshInstalledInputMethod:error]) return NO;
    if (self.activationState != QTInstallerActivationStateReady)
        return QTFail(error, 17, self.registrationSummary, nil);
    self.busy = YES;
    CFAbsoluteTime started = CFAbsoluteTimeGetCurrent();
    BOOL success = NO;
    @try {
        QTProcessIdentity *identity = [self ensureInstalledApplicationRunning:error];
        if (!identity) return NO;
        // Launch completion is not evidence that either the file or process
        // stayed unchanged. Revalidate both before asking TIS to select it.
        if (![self installedApplicationStillValid:error adoptIfNeeded:NO]) {
            self.activationState = QTInstallerActivationStateUnknown;
            return NO;
        }
        NSArray *sources = nil;
        NSDictionary *selectionSnapshot = QTReadRegistrationSnapshotWithSources(@"confirmBeforeSelection", self.requestStatuses,
                                                                                started, &sources);
        [self recordRegistrationSnapshot:selectionSnapshot];
        if (self.activationState != QTInstallerActivationStateReady)
            return QTFail(error, 17, self.registrationSummary, nil);
        TISInputSourceRef parent = (__bridge TISInputSourceRef)QTFindSource(sources, QTBundleID, QTBundleID);
        TISInputSourceRef mode = (__bridge TISInputSourceRef)QTFindSource(sources, QTModeID, QTBundleID);
        if (!QTSourceBool(parent, kTISPropertyInputSourceIsEnabled) ||
            !QTSourceBool(mode, kTISPropertyInputSourceIsEnabled) ||
            !QTSourceBool(mode, kTISPropertyInputSourceIsSelectCapable) ||
            ![QTSourceString(mode, kTISPropertyInputSourceType) isEqual:(__bridge NSString *)kTISTypeKeyboardInputMode]) {
            self.activationState = QTInstallerActivationStatePending;
            return QTFail(error, 17, @"Ztype 拼音尚不可选。请打开键盘设置检查输入法列表。", nil);
        }
        if (!QTApplicationHasIdentity(self.installedApplication, self.installedDevice, self.installedInode) ||
            QTIdentityState(identity) != QTProcessSameInstance) {
            self.activationState = QTInstallerActivationStateUnknown;
            return QTFail(error, 29, @"开始使用前应用或运行进程身份改变，未切换到该输入法。", nil);
        }
        self.lastLaunchDiagnostics[@"phase"] = @"requestSourceSelection";
        if (![self selectSource:mode error:error]) return NO;
        CFAbsoluteTime observeUntil = CFAbsoluteTimeGetCurrent() + 0.25;
        do {
            if (!QTApplicationHasIdentity(self.installedApplication, self.installedDevice, self.installedInode) ||
                QTIdentityState(identity) != QTProcessSameInstance) {
                self.activationState = QTInstallerActivationStateUnknown;
                return QTFail(error, 30, @"切换后无法继续确认同一个 Ztype 进程，未确认实际输入可用。", nil);
            }
            TISInputSourceRef selected = TISCopyCurrentKeyboardInputSource();
            BOOL matches = [QTSourceString(selected, kTISPropertyInputSourceID) isEqual:QTModeID] &&
                           [QTSourceString(selected, kTISPropertyBundleID) isEqual:QTBundleID];
            if (selected) CFRelease(selected);
            if (!matches)
                return QTFail(error, 32, @"系统未保持 Ztype 输入源选择。请在实际输入框重新选择并验证；安装文件已保留。", nil);
            if (CFAbsoluteTimeGetCurrent() >= observeUntil) break;
            QTPumpMainRunLoop();
        } while (YES);
        self.lastLaunchDiagnostics[@"phase"] = @"applicationAndSelectionObserved";
        self.lastLaunchDiagnostics[@"elapsedSeconds"] = @(MAX(0, CFAbsoluteTimeGetCurrent() - started));
        [self storeRegistrationDiagnostics:QTReadRegistrationSnapshot(@"beginUseObserved", self.requestStatuses, started)];
        success = YES;
        return YES;
    } @finally {
        if (!success) [self attachLaunchError:error started:started];
        self.busy = NO;
    }
}

// ---- Stale copies (#34) -------------------------------------------------

- (void)retireStaleCopiesForApplication:(NSURL *)application {
    NSArray *registered = CFBridgingRelease(LSCopyApplicationURLsForBundleIdentifier((__bridge CFStringRef)QTBundleID, NULL)) ?: @[];
    NSURL *library = [NSURL fileURLWithPath:[NSHomeDirectory() stringByAppendingPathComponent:@"Library"] isDirectory:YES];
    BOOL timedOut = NO;
    CFAbsoluteTime started = CFAbsoluteTimeGetCurrent();
    NSArray *retired = QTRetireStaleCopies(library, application, registered, 10.0, &timedOut, ^(NSURL *bundle) {
        QTUnregisterFromLaunchServices(bundle);
    });
    // Only a count and the first ten paths: a development Mac had ~200.
    self.retireDiagnostics = @{@"retiredCount": @(retired.count),
                               @"retiredSample": [retired subarrayWithRange:NSMakeRange(0, MIN((NSUInteger)10, retired.count))],
                               @"retireTimedOut": @(timedOut),
                               @"retireSeconds": @(MAX(0, CFAbsoluteTimeGetCurrent() - started))};
}

- (void)registerInstalledAgainIfUnlisted {
    if (!NSThread.isMainThread || self.busy || self.sourcesListed || !self.installedApplication ||
        !QTApplicationHasIdentity(self.installedApplication, self.installedDevice, self.installedInode)) return;
    NSMutableDictionary *statuses = [self.requestStatuses mutableCopy] ?: [NSMutableDictionary dictionary];
    statuses[@"reopenLaunchServices"] = @(LSRegisterURL((__bridge CFURLRef)self.installedApplication, true));
    statuses[@"reopenRegister"] = @(TISRegisterInputSource((__bridge CFURLRef)self.installedApplication));
    self.requestStatuses = statuses;
    [self recordRegistrationSnapshot:QTReadRegistrationSnapshot(@"reopenRegistered", self.requestStatuses, CFAbsoluteTimeGetCurrent())];
}

// ---- "+" dialog list refresh (#34, measured 11-02 on macOS 27.0.1) ----------

static NSString *const QTSystemSettingsBundleID = @"com.apple.systempreferences";

static NSString *QTUserCacheDirectory(void) { return QTDarwinUserCacheDirectory(); }

// Exactly these four files; no wildcard, no recursion.
static NSArray<NSString *> *QTAddListCacheFiles(NSString *cacheDirectory) {
    NSString *extension = [cacheDirectory stringByAppendingPathComponent:@"com.apple.Keyboard-Settings.extension"];
    return @[[extension stringByAppendingPathComponent:@"com.apple.IntlDataCache.le"],
             [extension stringByAppendingPathComponent:@"com.apple.IntlDataCache.le.kbdx"],
             [cacheDirectory stringByAppendingPathComponent:@"com.apple.IntlDataCache.le"],
             [cacheDirectory stringByAppendingPathComponent:@"com.apple.IntlDataCache.le.kbdx"]];
}

static BOOL QTIsKeyboardSettingsExtension(NSString *path) {
    return [path isEqual:@"/System/Library/ExtensionKit/Extensions/KeyboardSettings.appex/Contents/MacOS/KeyboardSettings"] ||
           [path isEqual:@"/System/Library/ExtensionKit/Extensions/KeyboardSettingsIntents.appex/Contents/MacOS/KeyboardSettingsIntents"];
}

static BOOL QTIsInputUIHelper(NSString *path) {
    return [path hasPrefix:@"/System/Library/"] &&
           ([path.lastPathComponent isEqual:@"CursorUIViewService"] || [path.lastPathComponent isEqual:@"TextInputSwitcher"]);
}

// Ends this user's matching system helpers (they are relaunched on demand):
// SIGTERM, a bounded wait, then SIGKILL only for the same pids still matching.
static NSUInteger QTEndUserHelpers(BOOL (^match)(NSString *path)) {
    NSArray<NSNumber *> *pids = QTCurrentUserProcessIDs(match, NULL) ?: @[];
    for (NSNumber *pid in pids) kill(pid.intValue, SIGTERM);
    CFAbsoluteTime end = CFAbsoluteTimeGetCurrent() + 1.0;
    NSMutableSet *remaining = [NSMutableSet setWithArray:pids];
    while (remaining.count && CFAbsoluteTimeGetCurrent() < end) {
        QTPumpMainRunLoop();
        [remaining intersectSet:[NSSet setWithArray:QTCurrentUserProcessIDs(match, NULL) ?: @[]]];
    }
    for (NSNumber *pid in remaining) kill(pid.intValue, SIGKILL);
    return pids.count;
}

- (void)refreshAddInputSourceList {
    if (!NSThread.isMainThread) return;
    NSMutableDictionary *report = [NSMutableDictionary dictionary];
    // 1. Quit System Settings: with the Keyboard page open, ending only the
    //    extension is not enough. NSRunningApplication needs no Automation
    //    permission, unlike an AppleScript "quit".
    NSMutableArray<NSRunningApplication *> *settings = [NSMutableArray array];
    for (NSRunningApplication *application in [NSRunningApplication runningApplicationsWithBundleIdentifier:QTSystemSettingsBundleID])
        if (!application.isTerminated && [application terminate]) [settings addObject:application];
    CFAbsoluteTime end = CFAbsoluteTimeGetCurrent() + 3.0;
    BOOL settingsRunning = settings.count > 0;
    while (settingsRunning && CFAbsoluteTimeGetCurrent() < end) {
        QTPumpMainRunLoop();
        settingsRunning = NO;
        for (NSRunningApplication *application in settings) if (!application.isTerminated) settingsRunning = YES;
    }
    for (NSRunningApplication *application in settings) if (!application.isTerminated) [application forceTerminate];
    report[@"settingsQuit"] = @(settings.count);
    report[@"settingsForced"] = @(settingsRunning);
    // 2. The keyboard settings extension holds the "+" dialog's own cache.
    report[@"keyboardSettingsEnded"] = @(QTEndUserHelpers(^BOOL(NSString *path) { return QTIsKeyboardSettingsExtension(path); }));
    // 3. Delete the four exact cache files, only regular files of this user.
    NSMutableArray *removed = [NSMutableArray array];
    NSString *cacheDirectory = QTUserCacheDirectory();
    for (NSString *file in cacheDirectory ? QTAddListCacheFiles(cacheDirectory) : @[]) {
        struct stat entry = {0};
        if (lstat(file.fileSystemRepresentation, &entry) != 0 || !S_ISREG(entry.st_mode) || entry.st_uid != getuid()) continue;
        if (unlink(file.fileSystemRepresentation) == 0)
            [removed addObject:[file substringFromIndex:cacheDirectory.length]];
    }
    report[@"cacheDirectoryKnown"] = @(cacheDirectory != nil);
    report[@"removedCaches"] = removed;
    // 4. The input menu and cursor indicator also cache the source list.
    report[@"inputHelpersEnded"] = @(QTEndUserHelpers(^BOOL(NSString *path) { return QTIsInputUIHelper(path); }));
    self.addListRefreshDiagnostics = report;
    // 5. Reopen Keyboard settings on the page with the input sources.
    [self openKeyboardSettings];
}

// ---- Sandboxed apps' own caches (#9, measured 11-02 on macOS 27.0.1) -------
// App Store WeChat, QQ and other sandboxed apps write their own
// <cache dir>/<bundle id>/com.apple.IntlDataCache.le{,.kbdx} on first use and
// never see an input method installed later. Deleting the two files (no
// administrator rights needed) makes the app list Ztype after it is reopened.
// A running app is left alone: it could read a half-written cache.

NSString *QTReopenAppsText(NSArray<NSString *> *names) {
    if (!names.count) return nil;
    NSString *listed = [[names subarrayWithRange:NSMakeRange(0, MIN((NSUInteger)3, names.count))] componentsJoinedByString:@"、"];
    if (names.count > 3) listed = [listed stringByAppendingFormat:@"等 %lu 个应用", (unsigned long)names.count];
    unichar last = [listed characterAtIndex:listed.length - 1];
    BOOL latin = last < 0x80 && [NSCharacterSet.alphanumericCharacterSet characterIsMember:last];
    return [listed stringByAppendingString:latin ? @" 正在运行：退出后重新打开即可使用 Ztype。" : @"正在运行：退出后重新打开即可使用 Ztype。"];
}

// The installed Ztype path as it appears in an IntlDataCache index.
static NSArray<NSData *> *QTInstalledPathNeedles(void) {
    return QTSandboxCacheNeedles(@[[QTInputMethodsDirectory() URLByAppendingPathComponent:@"Ztype.app"].path]);
}

// #46: the scan, decision and deletion live in src/QTSandboxCacheCleaner.m,
// shared with the input method. The installer scans once and names running
// apps; it no longer stays open to watch them quit: the resident input method
// cleans an app's cache when that app quits.
- (void)clearSandboxedAppCaches {
    if (!NSThread.isMainThread) return;
    QTSandboxCacheScan *scan = QTScanSandboxCaches(QTUserCacheDirectory(), QTInstalledPathNeedles(), ^NSString *(NSString *bundleID) {
        for (NSRunningApplication *application in [NSRunningApplication runningApplicationsWithBundleIdentifier:bundleID])
            if (!application.isTerminated) return application.localizedName ?: @"";
        return nil;
    });
    self.sandboxCacheDiagnostics = scan.diagnostics;
    self.appsToReopen = scan.runningDisplayNames;
    if (self.lastSnapshot) [self storeRegistrationDiagnostics:self.lastSnapshot];
}

// ---- Added detection (#34) ---------------------------------------------

- (QTAddedCheck)checkAddedQuickly {
    if (!NSThread.isMainThread || self.busy) return QTAddedCheckNotAdded;
    // One TIS read plus one preferences read. No signature validation, no
    // waiting: this runs every three seconds while the window is open.
    NSDictionary *snapshot = QTReadRegistrationSnapshot(@"quickCheck", self.requestStatuses, CFAbsoluteTimeGetCurrent());
    [self storeRegistrationDiagnostics:snapshot];
    BOOL sameApplication = self.installedApplication &&
        QTApplicationHasIdentity(self.installedApplication, self.installedDevice, self.installedInode);
    if (!sameApplication) return QTAddedCheckNotAdded;
    if (QTRegistrationSnapshotIsReady(snapshot)) return QTAddedCheckReady;
    // The mode reports IsEnabled=1 even before it is added (Info.plist
    // default), so only the parent flag or the user's preferences count.
    if (QTParentRegistrationEnabled(snapshot) || QTThirdPartyEntriesListParent(snapshot[@"thirdPartyEnabled"]))
        return QTAddedCheckAddedNotReady;
    return QTAddedCheckNotAdded;
}

// ---- Warm-up (#35) -----------------------------------------------------

// #46: start the installed app the way Finder would, in the background
// (-g); no -n, so never a second instance. Never -j: a hidden input method
// also hides its candidate window (11-03, user typed blind). Arguments go to open
// directly, never through a shell. Unlike NSWorkspace, open does not make
// Ztype a subordinate of the installer (no parentASN).
static NSTask *QTBackgroundOpenTask(NSURL *applicationURL) {
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/open"];
    task.arguments = @[@"-g", applicationURL.path];
    task.standardInput = NSFileHandle.fileHandleWithNullDevice;
    task.standardOutput = NSFileHandle.fileHandleWithNullDevice;
    task.standardError = NSFileHandle.fileHandleWithNullDevice;
    return task;
}

- (void)warmUpInstalledApplication {
    if (!NSThread.isMainThread) return;
    NSURL *applicationURL = self.installedApplication;
    NSMutableDictionary *report = [@{@"requestSent": @NO} mutableCopy];
    self.warmUpDiagnostics = report;
    if (!applicationURL || !QTApplicationHasIdentity(applicationURL, self.installedDevice, self.installedInode)) {
        report[@"phase"] = @"skippedIdentity";
        return;
    }
    // Same preflight as begin-use: never start a second provider.
    for (NSRunningApplication *running in [NSRunningApplication runningApplicationsWithBundleIdentifier:QTBundleID]) {
        if (running.isTerminated) continue;
        report[@"phase"] = [running.bundleURL.URLByResolvingSymlinksInPath.path isEqual:applicationURL.URLByResolvingSymlinksInPath.path] ?
            @"alreadyRunning" : @"skippedOtherInstance";
        return;
    }
    if ([QTInstalledProcessIDs(NULL) count]) { report[@"phase"] = @"skippedUntrackedInstance"; return; }
    report[@"phase"] = @"requested";
    report[@"requestSent"] = @YES;
    report[@"launchMethod"] = @"open";
    CFAbsoluteTime started = CFAbsoluteTimeGetCurrent();
    NSTask *opener = QTBackgroundOpenTask(applicationURL);
    opener.terminationHandler = ^(NSTask *finished) {
        int status = finished.terminationStatus;
        BOOL succeeded = finished.terminationReason == NSTaskTerminationReasonExit && status == 0;
        void (^record)(void) = ^{
            // Only diagnostics: no selection, no alert, nothing to undo.
            report[@"phase"] = succeeded ? @"launched" : @"failed";
            report[@"openExitStatus"] = @(status);
            report[@"seconds"] = @(MAX(0, CFAbsoluteTimeGetCurrent() - started));
            NSRunningApplication *running = QTExactRunningApplication(applicationURL);
            if (running) report[@"pid"] = @(running.processIdentifier);
        };
        if (NSThread.isMainThread) record();
        else {
            CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopDefaultMode, record);
            CFRunLoopWakeUp(CFRunLoopGetMain());
        }
    };
    NSError *spawnError = nil;
    if (![opener launchAndReturnError:&spawnError]) {
        report[@"phase"] = @"failed";
        if (spawnError) { report[@"errorDomain"] = spawnError.domain; report[@"errorCode"] = @(spawnError.code); }
    }
}

- (void)openKeyboardSettings {
    if (!NSThread.isMainThread) return;
    NSURL *settings = [NSURL URLWithString:@"x-apple.systempreferences:com.apple.Keyboard-Settings.extension"];
    if (![NSWorkspace.sharedWorkspace openURL:settings])
        [NSWorkspace.sharedWorkspace openURL:[NSURL fileURLWithPath:@"/System/Library/PreferencePanes/Keyboard.prefPane"]];
}
@end
