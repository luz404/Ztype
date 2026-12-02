// #9 #34 #46: sandboxed apps (App Store WeChat, QQ) each keep their own
// input-source cache under <DARWIN_USER_CACHE_DIR>/<bundle id>/ and do not see
// an input method installed after it was written (measured 11-02 on macOS
// 27.0.1). Deleting the two files needs no administrator rights; the app lists
// Ztype after it is reopened.
//
// Pure scanning / deciding / deleting logic shared by the installer and the
// Ztype input method. Foundation and POSIX only: no NSWorkspace, no UI. Which
// apps are running is supplied by the caller.
//
// Safety rules (all callers): first-level folders of the cache directory
// only, only the two exact file names, only regular files owned by this user,
// neither the folder nor the files are followed through a symbolic link, a
// folder whose index already lists the installed Ztype.app is kept, and a
// running app's files are never deleted.
#import <Foundation/Foundation.h>
NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSString *const QTIntlCacheFileName;      // com.apple.IntlDataCache.le
FOUNDATION_EXPORT NSString *const QTIntlCacheIndexFileName; // com.apple.IntlDataCache.le.kbdx
// Belongs to the "+" dialog refresh in the installer; never touched here.
FOUNDATION_EXPORT NSString *const QTKeyboardSettingsCacheFolder;

typedef NS_ENUM(NSInteger, QTCacheFolderState) {
    QTCacheFolderEmpty,    // not a folder, or neither file exists: ignored
    QTCacheFolderInvalid,  // folder is a link, or a file is not this user's regular file
    QTCacheFolderKnown,    // the index already lists the installed Ztype.app
    QTCacheFolderStale
};

// confstr(_CS_DARWIN_USER_CACHE_DIR); nil unless an absolute path without "..".
FOUNDATION_EXPORT NSString *_Nullable QTDarwinUserCacheDirectory(void);
// The installed Ztype paths as they appear in an IntlDataCache index (plain
// UTF-8 in the 27.0.1 files; UTF-16LE accepted too).
FOUNDATION_EXPORT NSArray<NSData *> *QTSandboxCacheNeedles(NSArray<NSString *> *installedPaths);
// A first-level folder name that may be looked at: a plain bundle ID, not
// hidden, no "/", not "..", not the Keyboard settings extension.
FOUNDATION_EXPORT BOOL QTSandboxCacheFolderNameAllowed(NSString *_Nullable name);
// Opens one first-level folder (never through a link) and classifies it.
// With `remove`, a Stale folder's two exact files are unlinked through the
// same descriptor. Nothing else in the folder is looked at.
FOUNDATION_EXPORT QTCacheFolderState QTVisitSandboxCacheFolder(NSString *cacheDirectory, NSString *name,
                                                               NSArray<NSData *> *needles, BOOL remove);

// Returns nil when no instance of bundleID runs, else a display name ("" is
// allowed; the bundle ID is used then).
typedef NSString *_Nullable (^QTSandboxRunningName)(NSString *bundleID);

@interface QTSandboxCacheScan : NSObject
@property(nonatomic, readonly) BOOL cacheDirectoryKnown;
@property(nonatomic, readonly, copy) NSArray<NSString *> *cleared;   // bundle IDs, sorted
@property(nonatomic, readonly, copy) NSArray<NSString *> *known;
@property(nonatomic, readonly, copy) NSArray<NSString *> *running;   // stale but running: kept
@property(nonatomic, readonly, copy) NSArray<NSString *> *invalid;
// Bundle ID -> display name, for `running`.
@property(nonatomic, readonly, copy) NSDictionary<NSString *, NSString *> *runningNames;
// Display names in `running` order.
@property(nonatomic, readonly, copy) NSArray<NSString *> *runningDisplayNames;
// Bundle IDs and counts only (at most ten IDs per list); never paths or contents.
- (NSDictionary *)diagnostics;
@end

// Scans every first-level folder once and deletes the stale caches of apps
// that are not running. Any thread.
FOUNDATION_EXPORT QTSandboxCacheScan *QTScanSandboxCaches(NSString *_Nullable cacheDirectory, NSArray<NSData *> *needles,
                                                          QTSandboxRunningName runningName);
// One app quit: checks only its folder and deletes its two stale files unless
// another instance still runs. Any thread. Returns the folder state; Stale
// means the files were deleted. A disallowed name or a running app returns
// Empty and touches nothing.
FOUNDATION_EXPORT QTCacheFolderState QTClearSandboxCacheOfApp(NSString *_Nullable cacheDirectory, NSString *_Nullable bundleID,
                                                              NSArray<NSData *> *needles, QTSandboxRunningName runningName);
NS_ASSUME_NONNULL_END
