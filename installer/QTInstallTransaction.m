#import "QTInstallTransaction.h"
#import <sys/stat.h>
#import <sys/stdio.h>
#import <sys/wait.h>
#import <fcntl.h>
#import <spawn.h>
#import <unistd.h>
#import <errno.h>

extern char **environ;
static NSString *const QTTransactionDomain = @"org.quiettype.ZtypeInstaller.Transaction";
static NSString *const QTBundleID = @"org.quiettype.inputmethod.QuietType";

static BOOL QTFail(NSError **error, NSInteger code, NSString *message) {
    if (error) *error = [NSError errorWithDomain:QTTransactionDomain code:code
                                      userInfo:@{NSLocalizedDescriptionKey:message}];
    return NO;
}
static NSString *QTIdentity(const struct stat *s) {
    return [NSString stringWithFormat:@"%llu:%llu", (unsigned long long)s->st_dev, (unsigned long long)s->st_ino];
}
static NSString *QTEntryIdentity(int fd, NSString *name) {
    struct stat s;
    if (fstatat(fd, name.fileSystemRepresentation, &s, AT_SYMLINK_NOFOLLOW) != 0) return nil;
    return QTIdentity(&s);
}
static BOOL QTExists(int fd, NSString *name) {
    struct stat s;
    return fstatat(fd, name.fileSystemRepresentation, &s, AT_SYMLINK_NOFOLLOW) == 0 || errno != ENOENT;
}
static int QTOpenAbsoluteDirectory(NSURL *url, NSError **error);
static BOOL QTDirectoryMatches(NSURL *url, int fd) {
    int current = QTOpenAbsoluteDirectory(url, NULL);
    struct stat path, opened;
    BOOL matches = current >= 0 && fstat(current, &path) == 0 && fstat(fd, &opened) == 0
        && path.st_dev == opened.st_dev && path.st_ino == opened.st_ino;
    if (current >= 0) close(current);
    return matches;
}
static int QTOpenChild(int parent, NSString *name, BOOL create, NSError **error) {
    if (create && mkdirat(parent, name.fileSystemRepresentation, 0700) != 0 && errno != EEXIST) {
        QTFail(error, errno, [NSString stringWithFormat:@"无法创建安装目录 %@：%s", name, strerror(errno)]);
        return -1;
    }
    int fd = openat(parent, name.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) QTFail(error, errno, [NSString stringWithFormat:@"目录 %@ 不可安全访问；不接受符号链接：%s", name, strerror(errno)]);
    return fd;
}
// Resolve each existing component with O_NOFOLLOW. Never follow a substituted
// Library or Input Methods symlink, including one in an ancestor directory.
static int QTOpenAbsoluteDirectory(NSURL *url, NSError **error) {
    if (!url.isFileURL || !url.path.isAbsolutePath || ![url.path isEqualToString:url.path.stringByStandardizingPath]) {
        QTFail(error, EINVAL, @"安装目录必须是规范的绝对文件路径。");
        return -1;
    }
    int fd = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (fd < 0) { QTFail(error, errno, @"无法访问文件系统根目录。"); return -1; }
    for (NSString *part in url.path.pathComponents) {
        if ([part isEqualToString:@"/"]) continue;
        int next = QTOpenChild(fd, part, NO, error);
        close(fd);
        if (next < 0) return -1;
        fd = next;
    }
    return fd;
}
static BOOL QTBasicBundle(NSURL *url, BOOL payload, NSError **error) {
    struct stat s;
    if (!url.isFileURL || lstat(url.path.fileSystemRepresentation, &s) != 0 || !S_ISDIR(s.st_mode))
        return QTFail(error, EINVAL, @"应用不是普通目录，或应用路径是符号链接。");
    NSURL *contents = [url URLByAppendingPathComponent:@"Contents" isDirectory:YES];
    NSURL *macOS = [contents URLByAppendingPathComponent:@"MacOS" isDirectory:YES];
    for (NSURL *directory in @[contents, macOS]) {
        if (lstat(directory.path.fileSystemRepresentation, &s) != 0 || !S_ISDIR(s.st_mode))
            return QTFail(error, EINVAL, @"应用的 Contents/MacOS 目录无效或为符号链接。");
    }
    NSURL *plist = [contents URLByAppendingPathComponent:@"Info.plist"];
    NSURL *executable = [macOS URLByAppendingPathComponent:@"QuietType"];
    if (lstat(plist.path.fileSystemRepresentation, &s) != 0 || !S_ISREG(s.st_mode))
        return QTFail(error, EINVAL, @"应用缺少普通文件 Info.plist。");
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfURL:plist];
    if (![info[@"CFBundleIdentifier"] isEqual:QTBundleID] || ![info[@"CFBundleExecutable"] isEqual:@"QuietType"])
        return QTFail(error, EINVAL, @"现有应用或安装载荷的身份不符合 Ztype，未覆盖应用。");
    if (lstat(executable.path.fileSystemRepresentation, &s) != 0 || !S_ISREG(s.st_mode) || !(s.st_mode & 0111))
        return QTFail(error, EINVAL, @"应用缺少可执行的 QuietType 主程序。");
    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:@"0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz._+-"];
    for (NSString *key in @[@"CFBundleShortVersionString", @"CFBundleVersion"]) {
        id value = info[key];
        if (![value isKindOfClass:NSString.class] || ![value length] ||
            [value rangeOfCharacterFromSet:allowed.invertedSet].location != NSNotFound ||
            ![[NSCharacterSet decimalDigitCharacterSet] characterIsMember:[value characterAtIndex:0]])
            return QTFail(error, EINVAL, @"应用版本信息无效。");
    }
    return YES;
}

// A backup keeps the app's bundle ID. Leaving it named *.app lets
// LaunchServices resolve the input method to the backup instead of the new
// install, so the backup gets a non-bundle extension until it is restored.
static NSString *QTBackupName(NSString *name) { return [name stringByAppendingString:@".backup"]; }

@interface QTOldApplication : NSObject
@property NSString *name;
@property NSString *identity;
@property BOOL moved;
@end
@implementation QTOldApplication
@end

@interface QTTransactionState : NSObject
@property int libraryFD;
@property int inputFD;
@property int lockFD;
@property int stageFD;
@property int backupFD;
@property int backupParentFD;
@property NSURL *libraryURL;
@property NSURL *inputURL;
@property NSURL *stageURL;
@property NSURL *backupURL;
@property NSString *lockIdentity;
@property NSString *stageIdentity;
@property NSString *backupIdentity;
@property NSString *stageName;
@property NSString *backupName;
@property NSString *installedIdentity;
@property BOOL lockOwned;
@property BOOL newInstalled;
@property NSMutableArray<QTOldApplication *> *oldApplications;
@property NSMutableDictionary<NSString *, id> *originalTargets;
@end
@implementation QTTransactionState
- (instancetype)init {
    if ((self = [super init])) {
        _libraryFD = _inputFD = _lockFD = _stageFD = _backupFD = _backupParentFD = -1;
        _oldApplications = [NSMutableArray array]; _originalTargets = [NSMutableDictionary dictionary];
    }
    return self;
}
- (void)dealloc {
    for (NSNumber *number in @[@(_libraryFD), @(_inputFD), @(_lockFD), @(_stageFD), @(_backupFD), @(_backupParentFD)])
        if (number.intValue >= 0) close(number.intValue);
}
@end

@interface QTInstallTransaction ()
@property NSURL *libraryURL;
@property NSURL *payloadURL;
@property(copy) QTInstallValidation validator;
@end

@implementation QTInstallTransaction
- (instancetype)initWithLibraryURL:(NSURL *)libraryURL payloadURL:(NSURL *)payloadURL validator:(QTInstallValidation)validator {
    if ((self = [super init])) { _libraryURL = [libraryURL copy]; _payloadURL = [payloadURL copy]; _validator = [validator copy]; }
    return self;
}
// Kept separate so isolated tests can substitute a fixture system directory.
- (NSURL *)systemInputMethodsURL { return [NSURL fileURLWithPath:@"/Library/Input Methods" isDirectory:YES]; }
- (BOOL)checkSystemInstallations:(NSError **)error {
    for (NSString *name in @[@"Ztype.app", @"QuietType.app"]) {
        NSURL *url = [[self systemInputMethodsURL] URLByAppendingPathComponent:name];
        struct stat s;
        if (lstat(url.path.fileSystemRepresentation, &s) == 0)
            return QTFail(error, EEXIST, @"检测到系统级 Ztype／QuietType。请由管理员迁移 /Library/Input Methods 中的旧版，再安装当前用户版本。");
        if (errno != ENOENT) return QTFail(error, errno, @"无法确认系统级输入法目录状态，未替换应用。");
    }
    return YES;
}
- (BOOL)validate:(NSURL *)url payload:(BOOL)payload error:(NSError **)error {
    if (!QTBasicBundle(url, payload, error)) return NO;
    if (payload && !_validator(url, error)) {
        if (error && !*error) QTFail(error, EACCES, @"正式载荷签名校验未通过。");
        return NO;
    }
    return YES;
}
- (BOOL)directoriesUnchanged:(QTTransactionState *)s error:(NSError **)error {
    if (!QTDirectoryMatches(s.libraryURL, s.libraryFD) || !QTDirectoryMatches(s.inputURL, s.inputFD) ||
        (s.lockOwned && (![QTEntryIdentity(s.inputFD, @".QuietType-upgrade.lock") isEqual:s.lockIdentity] ||
                         !QTDirectoryMatches([s.inputURL URLByAppendingPathComponent:@".QuietType-upgrade.lock"], s.lockFD))) ||
        (s.stageFD >= 0 && (!QTDirectoryMatches(s.stageURL, s.stageFD) ||
                          ![QTEntryIdentity(s.inputFD, s.stageName) isEqual:s.stageIdentity])) ||
        (s.backupFD >= 0 && !QTDirectoryMatches(s.backupURL, s.backupFD)))
        return QTFail(error, ESTALE, @"安装目录在操作期间发生变化，已停止替换。");
    return YES;
}
- (BOOL)copyPayload:(QTTransactionState *)s error:(NSError **)error {
    if (![self directoriesUnchanged:s error:error]) return NO;
    int logFD = openat(s.stageFD, "copy.log", O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (logFD < 0) return QTFail(error, errno, @"无法建立安装复制日志。");
    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    // Pin ditto's working directory to the opened stage inode rather than a
    // potentially substituted pathname. Preserve payload symlinks and ticket.
    int status = posix_spawn_file_actions_addfchdir_np(&actions, s.stageFD);
    if (!status) status = posix_spawn_file_actions_adddup2(&actions, logFD, STDOUT_FILENO);
    if (!status) status = posix_spawn_file_actions_adddup2(&actions, logFD, STDERR_FILENO);
    const char *source = _payloadURL.path.fileSystemRepresentation;
    char *const argv[] = {"/usr/bin/ditto", (char *)source, "Ztype.app", NULL};
    pid_t pid = -1;
    if (!status) status = posix_spawn(&pid, "/usr/bin/ditto", &actions, NULL, argv, environ);
    posix_spawn_file_actions_destroy(&actions);
    close(logFD);
    if (status) return QTFail(error, status, [NSString stringWithFormat:@"无法启动安装复制：%s", strerror(status)]);
    int result = 0;
    pid_t waited;
    do { waited = waitpid(pid, &result, 0); } while (waited < 0 && errno == EINTR);
    if (waited < 0 || !WIFEXITED(result) || WEXITSTATUS(result) != 0)
        return QTFail(error, EIO, @"复制安装载荷失败；原有输入法尚未移动。");
    return [self directoriesUnchanged:s error:error];
}
- (BOOL)prepareAndInstall:(QTTransactionState *)s before:(QTInstallAction)before after:(QTInstallValidation)after error:(NSError **)error {
    if (!_validator || !before || !after) return QTFail(error, EINVAL, @"安装校验或注册步骤不可用。");
    if (![self validate:_payloadURL payload:YES error:error] || ![self checkSystemInstallations:error]) return NO;
    s.libraryURL = _libraryURL;
    s.libraryFD = QTOpenAbsoluteDirectory(_libraryURL, error);
    if (s.libraryFD < 0) return NO;
    s.inputFD = QTOpenChild(s.libraryFD, @"Input Methods", YES, error);
    if (s.inputFD < 0) return NO;
    s.inputURL = [_libraryURL URLByAppendingPathComponent:@"Input Methods" isDirectory:YES];
    if (mkdirat(s.inputFD, ".QuietType-upgrade.lock", 0700) != 0)
        return QTFail(error, errno, @"另一次安装或升级正在进行，或安装锁不可创建。未移动原有应用。");
    s.lockOwned = YES;
    s.lockIdentity = QTEntryIdentity(s.inputFD, @".QuietType-upgrade.lock");
    s.lockFD = QTOpenChild(s.inputFD, @".QuietType-upgrade.lock", NO, error);
    if (s.lockFD < 0 || ![self directoriesUnchanged:s error:error]) return NO;
    for (NSString *name in @[@"QuietType.app", @"Ztype.app"]) {
        NSString *identity = QTEntryIdentity(s.inputFD, name);
        if (!identity && QTExists(s.inputFD, name)) return QTFail(error, EIO, @"无法读取现有输入法状态。");
        s.originalTargets[name] = identity ?: NSNull.null;
        if (identity) {
            NSURL *old = [s.inputURL URLByAppendingPathComponent:name isDirectory:YES];
            if (![self validate:old payload:NO error:error]) return NO;
            QTOldApplication *entry = [QTOldApplication new]; entry.name = name; entry.identity = identity;
            [s.oldApplications addObject:entry];
        }
    }
    s.stageName = [@".Ztype-stage-" stringByAppendingString:NSUUID.UUID.UUIDString];
    if (mkdirat(s.inputFD, s.stageName.fileSystemRepresentation, 0700) != 0) return QTFail(error, errno, @"无法创建独立安装暂存目录。");
    s.stageURL = [s.inputURL URLByAppendingPathComponent:s.stageName isDirectory:YES];
    s.stageIdentity = QTEntryIdentity(s.inputFD, s.stageName);
    s.stageFD = QTOpenChild(s.inputFD, s.stageName, NO, error);
    if (s.stageFD < 0 || ![self copyPayload:s error:error]) return NO;
    NSURL *stageApp = [s.stageURL URLByAppendingPathComponent:@"Ztype.app" isDirectory:YES];
    if (![self validate:stageApp payload:YES error:error]) return NO;
    s.installedIdentity = QTEntryIdentity(s.stageFD, @"Ztype.app");
    if (!s.installedIdentity) return QTFail(error, ESTALE, @"暂存应用身份不可确认。");
    if (s.oldApplications.count) {
        int support = QTOpenChild(s.libraryFD, @"Application Support", YES, error);
        if (support < 0) return NO;
        int quiet = QTOpenChild(support, @"QuietType", YES, error); close(support);
        if (quiet < 0) return NO;
        s.backupParentFD = QTOpenChild(quiet, @"App Backups", YES, error); close(quiet);
        if (s.backupParentFD < 0) return NO;
        struct stat inputStat, backupStat;
        if (fstat(s.inputFD, &inputStat) != 0 || fstat(s.backupParentFD, &backupStat) != 0 || inputStat.st_dev != backupStat.st_dev)
            return QTFail(error, EXDEV, @"备份目录与输入法目录必须位于同一卷，未移动原有应用。");
        s.backupName = [@"Ztype-reinstall-" stringByAppendingString:NSUUID.UUID.UUIDString];
        if (mkdirat(s.backupParentFD, s.backupName.fileSystemRepresentation, 0700) != 0)
            return QTFail(error, errno, @"无法创建独立旧版备份目录。");
        s.backupURL = [[[_libraryURL URLByAppendingPathComponent:@"Application Support/QuietType/App Backups" isDirectory:YES]
                        URLByAppendingPathComponent:s.backupName isDirectory:YES] copy];
        s.backupIdentity = QTEntryIdentity(s.backupParentFD, s.backupName);
        s.backupFD = QTOpenChild(s.backupParentFD, s.backupName, NO, error);
        if (s.backupFD < 0) return NO;
    }
    if (!before(error)) { if (error && !*error) QTFail(error, ECANCELED, @"未暂停旧输入服务，安装已取消。"); return NO; }
    if (![self directoriesUnchanged:s error:error] || ![self checkSystemInstallations:error]) return NO;
    if (![QTEntryIdentity(s.stageFD, @"Ztype.app") isEqual:s.installedIdentity] || ![self validate:stageApp payload:YES error:error])
        return QTFail(error, ESTALE, @"暂存应用在替换前发生变化，未移动原有应用。");
    for (NSString *name in s.originalTargets) {
        id expected = s.originalTargets[name];
        NSString *actual = QTEntryIdentity(s.inputFD, name);
        if ((expected == NSNull.null && QTExists(s.inputFD, name)) || (expected != NSNull.null && ![actual isEqual:expected]))
            return QTFail(error, ESTALE, @"现有输入法在安装期间被其他操作改变，已停止替换。");
    }
    for (QTOldApplication *entry in s.oldApplications) {
        if (![QTEntryIdentity(s.inputFD, entry.name) isEqual:entry.identity])
            return QTFail(error, ESTALE, @"旧输入法身份改变，已停止并恢复可恢复的旧版。");
        if (renameatx_np(s.inputFD, entry.name.fileSystemRepresentation, s.backupFD, QTBackupName(entry.name).fileSystemRepresentation, RENAME_EXCL) != 0)
            return QTFail(error, errno, @"无法移动旧输入法到备份目录，正在回滚。");
        entry.moved = YES;
        if (![QTEntryIdentity(s.backupFD, QTBackupName(entry.name)) isEqual:entry.identity])
            return QTFail(error, ESTALE, @"旧输入法在备份时发生竞争变化，保留备份以便恢复。");
    }
    if (renameatx_np(s.stageFD, "Ztype.app", s.inputFD, "Ztype.app", RENAME_EXCL) != 0)
        return QTFail(error, errno, @"新输入法安装位置已被占用或无法替换，正在恢复旧版。");
    s.newInstalled = YES;
    NSURL *installed = [s.inputURL URLByAppendingPathComponent:@"Ztype.app" isDirectory:YES];
    if (![QTEntryIdentity(s.inputFD, @"Ztype.app") isEqual:s.installedIdentity] || ![self directoriesUnchanged:s error:error])
        return QTFail(error, ESTALE, @"安装后的应用或目录身份改变，正在恢复旧版。");
    if (![self validate:installed payload:YES error:error]) return NO;
    if (!after(installed, error)) { if (error && !*error) QTFail(error, EIO, @"输入源注册未通过核验，正在恢复旧版。"); return NO; }
    if (![self validate:installed payload:YES error:error]) return NO;
    if (![self directoriesUnchanged:s error:error] || ![QTEntryIdentity(s.inputFD, @"Ztype.app") isEqual:s.installedIdentity])
        return QTFail(error, ESTALE, @"注册期间应用或安装目录被改变，未提交安装。");
    // Registration and final validation may yield to other user operations.
    // Recheck both install names at the commit boundary, including the legacy
    // name that was vacated before installing the new app.
    if (QTExists(s.inputFD, @"QuietType.app"))
        return QTFail(error, ESTALE, @"注册期间出现另一份 QuietType.app，未提交安装；正在恢复可安全恢复的旧版。");
    return YES;
}
- (NSArray<NSString *> *)rollback:(QTTransactionState *)s {
    NSMutableArray *errors = [NSMutableArray array];
    BOOL hasMovedOld = NO;
    for (QTOldApplication *entry in s.oldApplications) if (entry.moved) hasMovedOld = YES;
    if ((s.newInstalled || hasMovedOld) && !QTDirectoryMatches(s.inputURL, s.inputFD))
        return @[@"输入法目录被其他操作替换，未向变化后的目录写入；旧版保留在备份目录。"];
    if (s.newInstalled) {
        if ([QTEntryIdentity(s.inputFD, @"Ztype.app") isEqual:s.installedIdentity]) {
            if (renameatx_np(s.inputFD, "Ztype.app", s.stageFD, "Ztype.app", RENAME_EXCL) != 0)
                [errors addObject:@"无法撤回新应用；保留当前应用及备份，没有覆盖其他路径。"];
        } else [errors addObject:@"新安装位置已被其他操作改变；没有移动或覆盖该位置。"];
    }
    for (QTOldApplication *entry in s.oldApplications.reverseObjectEnumerator) {
        if (!entry.moved) continue;
        if (![QTEntryIdentity(s.backupFD, QTBackupName(entry.name)) isEqual:entry.identity]) {
            [errors addObject:[NSString stringWithFormat:@"备份 %@ 的身份改变，未自动移动。", entry.name]];
            continue;
        }
        if (renameatx_np(s.backupFD, QTBackupName(entry.name).fileSystemRepresentation, s.inputFD, entry.name.fileSystemRepresentation, RENAME_EXCL) != 0)
            [errors addObject:[NSString stringWithFormat:@"原路径 %@ 被占用或不可写；旧版保留在备份目录。", entry.name]];
        else entry.moved = NO;
    }
    return errors;
}
- (void)cleanup:(QTTransactionState *)s preserve:(BOOL)preserve {
    // rmdir only removes empty directories. Never steal another operation's
    // shared lock or recursively remove an unexpected path/inode.
    if (!preserve && s.stageFD >= 0 && QTDirectoryMatches(s.stageURL, s.stageFD) &&
        [QTEntryIdentity(s.inputFD, s.stageName) isEqual:s.stageIdentity]) {
        NSString *appIdentity = QTEntryIdentity(s.stageFD, @"Ztype.app");
        if (appIdentity && (!s.installedIdentity || [appIdentity isEqual:s.installedIdentity]))
            [NSFileManager.defaultManager removeItemAtURL:[s.stageURL URLByAppendingPathComponent:@"Ztype.app"] error:NULL];
        unlinkat(s.stageFD, "copy.log", 0);
        unlinkat(s.inputFD, s.stageName.fileSystemRepresentation, AT_REMOVEDIR);
    }
    if (!preserve && s.backupParentFD >= 0 && s.backupName &&
        [QTEntryIdentity(s.backupParentFD, s.backupName) isEqual:s.backupIdentity])
        unlinkat(s.backupParentFD, s.backupName.fileSystemRepresentation, AT_REMOVEDIR);
    if (s.lockOwned && [QTEntryIdentity(s.inputFD, @".QuietType-upgrade.lock") isEqual:s.lockIdentity])
        unlinkat(s.inputFD, ".QuietType-upgrade.lock", AT_REMOVEDIR);
}
- (NSDictionary *)installBeforeReplacing:(QTInstallAction)before verifyInstalled:(QTInstallValidation)after error:(NSError **)error {
    if (error) *error = nil;
    QTTransactionState *s = [QTTransactionState new];
    NSError *failure = nil;
    BOOL success = NO;
    @try {
        success = [self prepareAndInstall:s before:before after:after error:&failure];
    } @catch (NSException *exception) {
        QTFail(&failure, EIO, [NSString stringWithFormat:@"安装步骤异常（%@），正在恢复旧版。", exception.name]);
    }
    NSArray *rollbackErrors = success ? @[] : [self rollback:s];
    // The backup only exists to roll back this install; old versions are not
    // kept (#15). Delete it once the new app is committed.
    if (success) for (QTOldApplication *entry in s.oldApplications) {
        if (!entry.moved || ![QTEntryIdentity(s.backupFD, QTBackupName(entry.name)) isEqual:entry.identity]) continue;
        if ([NSFileManager.defaultManager removeItemAtURL:[s.backupURL URLByAppendingPathComponent:QTBackupName(entry.name)] error:NULL])
            entry.moved = NO;
    }
    [self cleanup:s preserve:rollbackErrors.count > 0];
    if (success && s.backupURL) rmdir(s.backupURL.URLByDeletingLastPathComponent.path.fileSystemRepresentation);
    if (!success) {
        if (!failure) QTFail(&failure, EIO, @"安装未完成。");
        if (rollbackErrors.count) {
            NSMutableArray *paths = [NSMutableArray array];
            if (s.backupURL) [paths addObject:s.backupURL.path];
            if (s.stageURL) [paths addObject:s.stageURL.path];
            NSString *message = [NSString stringWithFormat:@"%@\n部分路径无法安全恢复：%@\n恢复文件保留在：%@", failure.localizedDescription,
                                 [rollbackErrors componentsJoinedByString:@"；"], [paths componentsJoinedByString:@"；"]];
            failure = [NSError errorWithDomain:QTTransactionDomain code:failure.code userInfo:@{
                NSLocalizedDescriptionKey:message, NSUnderlyingErrorKey:failure, @"rollbackErrors":rollbackErrors, @"recoveryPaths":paths}];
        }
        if (error) *error = failure;
        return nil;
    }
    NSMutableArray *backups = [NSMutableArray array];
    for (QTOldApplication *entry in s.oldApplications) if (entry.moved)
        [backups addObject:[s.backupURL URLByAppendingPathComponent:QTBackupName(entry.name) isDirectory:YES]];
    NSURL *installedURL = [s.inputURL URLByAppendingPathComponent:@"Ztype.app" isDirectory:YES];
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfURL:[installedURL URLByAppendingPathComponent:@"Contents/Info.plist"]];
    return @{@"applicationURL":installedURL,
             @"version":info[@"CFBundleShortVersionString"] ?: @"", @"build":info[@"CFBundleVersion"] ?: @"", @"backupURLs":backups,
             @"replacedNames":[s.oldApplications valueForKey:@"name"]};
}
@end
