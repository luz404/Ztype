#import "QTSandboxCacheCleaner.h"
#import <fcntl.h>
#import <sys/stat.h>
#import <unistd.h>
#import <errno.h>
#import <limits.h>

NSString *const QTIntlCacheFileName = @"com.apple.IntlDataCache.le";
NSString *const QTIntlCacheIndexFileName = @"com.apple.IntlDataCache.le.kbdx";
NSString *const QTKeyboardSettingsCacheFolder = @"com.apple.Keyboard-Settings.extension";
static const off_t QTIntlCacheReadLimit = 256 * 1024 * 1024;

NSString *QTDarwinUserCacheDirectory(void) {
    char buffer[PATH_MAX] = {0};
    size_t length = confstr(_CS_DARWIN_USER_CACHE_DIR, buffer, sizeof(buffer));
    if (length == 0 || length > sizeof(buffer)) return nil;
    NSString *path = [NSString stringWithUTF8String:buffer];
    return path.isAbsolutePath && ![path.pathComponents containsObject:@".."] ? path : nil;
}

NSArray<NSData *> *QTSandboxCacheNeedles(NSArray<NSString *> *installedPaths) {
    NSMutableArray<NSData *> *needles = [NSMutableArray array];
    for (NSString *path in installedPaths) {
        if (!path.length) continue;
        for (NSData *needle in @[[path dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data],
                                 [path dataUsingEncoding:NSUTF16LittleEndianStringEncoding] ?: [NSData data]])
            if (needle.length && ![needles containsObject:needle]) [needles addObject:needle];
    }
    return needles;
}

BOOL QTSandboxCacheFolderNameAllowed(NSString *name) {
    // The top-level pair and the Keyboard settings pair belong to the
    // installer's "+" list refresh.
    return name.length && ![name hasPrefix:@"."] && ![name containsString:@"/"] && ![name isEqual:QTKeyboardSettingsCacheFolder];
}

static BOOL QTOwnRegularFile(const struct stat *entry) {
    return S_ISREG(entry->st_mode) && entry->st_uid == getuid();
}

// Reads the index through the folder descriptor, never following a link.
static BOOL QTIndexListsInstalled(int folder, NSArray<NSData *> *needles) {
    int file = openat(folder, QTIntlCacheIndexFileName.fileSystemRepresentation, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (file < 0) return NO;
    struct stat entry = {0};
    if (fstat(file, &entry) != 0 || !QTOwnRegularFile(&entry) || entry.st_size > QTIntlCacheReadLimit) { close(file); return NO; }
    NSFileHandle *handle = [[NSFileHandle alloc] initWithFileDescriptor:file closeOnDealloc:YES];
    NSData *data = [handle readDataUpToLength:(NSUInteger)entry.st_size error:NULL] ?: [NSData data];
    for (NSData *needle in needles)
        if (needle.length && [data rangeOfData:needle options:0 range:NSMakeRange(0, data.length)].location != NSNotFound) return YES;
    return NO;
}

QTCacheFolderState QTVisitSandboxCacheFolder(NSString *cacheDirectory, NSString *name, NSArray<NSData *> *needles, BOOL remove) {
    if (!cacheDirectory.length || !QTSandboxCacheFolderNameAllowed(name)) return QTCacheFolderEmpty;
    NSString *path = [cacheDirectory stringByAppendingPathComponent:name];
    struct stat link = {0};
    if (lstat(path.fileSystemRepresentation, &link) != 0) return QTCacheFolderEmpty;
    if (S_ISLNK(link.st_mode)) return QTCacheFolderInvalid;
    if (!S_ISDIR(link.st_mode)) return QTCacheFolderEmpty;
    // O_NOFOLLOW also refuses a folder swapped for a link after the lstat.
    int folder = open(path.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (folder < 0) return errno == ELOOP || errno == ENOTDIR ? QTCacheFolderInvalid : QTCacheFolderEmpty;
    struct stat opened = {0};
    if (fstat(folder, &opened) != 0 || opened.st_dev != link.st_dev || opened.st_ino != link.st_ino) {
        close(folder);
        return QTCacheFolderInvalid;
    }
    NSMutableArray<NSString *> *present = [NSMutableArray array];
    QTCacheFolderState state = QTCacheFolderStale;
    for (NSString *file in @[QTIntlCacheFileName, QTIntlCacheIndexFileName]) {
        struct stat entry = {0};
        if (fstatat(folder, file.fileSystemRepresentation, &entry, AT_SYMLINK_NOFOLLOW) != 0) {
            if (errno != ENOENT) state = QTCacheFolderInvalid;
            continue;
        }
        if (!QTOwnRegularFile(&entry)) state = QTCacheFolderInvalid;
        [present addObject:file];
    }
    if (state == QTCacheFolderStale && !present.count) state = QTCacheFolderEmpty;
    if (state == QTCacheFolderStale && [present containsObject:QTIntlCacheIndexFileName] && QTIndexListsInstalled(folder, needles))
        state = QTCacheFolderKnown;
    if (state == QTCacheFolderStale && remove)
        for (NSString *file in present) unlinkat(folder, file.fileSystemRepresentation, 0);
    close(folder);
    return state;
}

@interface QTSandboxCacheScan ()
@property(nonatomic, readwrite) BOOL cacheDirectoryKnown;
@property(nonatomic, readwrite, copy) NSArray<NSString *> *cleared;
@property(nonatomic, readwrite, copy) NSArray<NSString *> *known;
@property(nonatomic, readwrite, copy) NSArray<NSString *> *running;
@property(nonatomic, readwrite, copy) NSArray<NSString *> *invalid;
@property(nonatomic, readwrite, copy) NSDictionary<NSString *, NSString *> *runningNames;
@end

static NSArray *QTSample(NSArray *items) {
    return [items subarrayWithRange:NSMakeRange(0, MIN((NSUInteger)10, items.count))];
}

@implementation QTSandboxCacheScan
- (NSArray<NSString *> *)runningDisplayNames {
    NSMutableArray *names = [NSMutableArray array];
    for (NSString *bundleID in self.running) if (self.runningNames[bundleID]) [names addObject:self.runningNames[bundleID]];
    return names;
}
- (NSDictionary *)diagnostics {
    return @{@"cacheDirectoryKnown": @(self.cacheDirectoryKnown),
             @"clearedCount": @(self.cleared.count), @"cleared": QTSample(self.cleared),
             @"skippedKnownCount": @(self.known.count), @"skippedKnown": QTSample(self.known),
             @"skippedRunningCount": @(self.running.count), @"skippedRunning": QTSample(self.running),
             @"skippedInvalidCount": @(self.invalid.count), @"skippedInvalid": QTSample(self.invalid)};
}
@end

QTSandboxCacheScan *QTScanSandboxCaches(NSString *cacheDirectory, NSArray<NSData *> *needles, QTSandboxRunningName runningName) {
    NSMutableArray<NSString *> *cleared = [NSMutableArray array], *known = [NSMutableArray array],
                               *running = [NSMutableArray array], *invalid = [NSMutableArray array];
    NSMutableDictionary<NSString *, NSString *> *names = [NSMutableDictionary dictionary];
    NSArray *entries = cacheDirectory.length ? [[NSFileManager.defaultManager contentsOfDirectoryAtPath:cacheDirectory error:NULL]
                                                sortedArrayUsingSelector:@selector(compare:)] : @[];
    for (NSString *name in entries) {
        if (!QTSandboxCacheFolderNameAllowed(name)) continue;
        QTCacheFolderState state = QTVisitSandboxCacheFolder(cacheDirectory, name, needles, NO);
        if (state == QTCacheFolderStale) {
            NSString *display = runningName(name);
            if (display) {
                names[name] = display.length ? display : name;
                [running addObject:name];
                continue;
            }
            // Visited again: the decision is made on what is there now.
            state = QTVisitSandboxCacheFolder(cacheDirectory, name, needles, YES);
        }
        if (state == QTCacheFolderStale) [cleared addObject:name];
        else if (state == QTCacheFolderKnown) [known addObject:name];
        else if (state == QTCacheFolderInvalid) [invalid addObject:name];
    }
    QTSandboxCacheScan *scan = [QTSandboxCacheScan new];
    scan.cacheDirectoryKnown = cacheDirectory.length > 0;
    scan.cleared = cleared; scan.known = known; scan.running = running; scan.invalid = invalid; scan.runningNames = names;
    return scan;
}

QTCacheFolderState QTClearSandboxCacheOfApp(NSString *cacheDirectory, NSString *bundleID, NSArray<NSData *> *needles,
                                            QTSandboxRunningName runningName) {
    if (!cacheDirectory.length || !QTSandboxCacheFolderNameAllowed(bundleID)) return QTCacheFolderEmpty;
    QTCacheFolderState state = QTVisitSandboxCacheFolder(cacheDirectory, bundleID, needles, NO);
    if (state != QTCacheFolderStale) return state;
    // Another instance may still run (two QQ windows): it could read a
    // half-written cache, so its files stay until the last one quits.
    if (runningName(bundleID)) return QTCacheFolderEmpty;
    return QTVisitSandboxCacheFolder(cacheDirectory, bundleID, needles, YES);
}
