// #46 #9: the resident input method deletes sandboxed apps' stale input
// source caches (src/QTSandboxCacheCleaner.h), so the installer need not stay
// open for WeChat or QQ to quit.
//
// - start: one low-priority background scan of all first-level folders, and
//   an observer for NSWorkspaceDidTerminateApplicationNotification. No poll,
//   no timer. Nothing is shown.
// - an app quits: only that app's two cache files are checked and, if stale
//   and no other instance runs, deleted. Also on the background queue.
#import <Cocoa/Cocoa.h>
#import "QTSandboxCacheCleaner.h"
NS_ASSUME_NONNULL_BEGIN

@interface QTSandboxCacheWatcher : NSObject
// For the installed input method only: nil unless the running bundle is
// ~/Library/Input Methods/Ztype.app (development builds and test hosts never
// touch the real caches).
+ (nullable instancetype)installedInputMethodWatcher;
// Everything injectable for tests. `queue` must be serial.
- (instancetype)initWithCacheDirectory:(nullable NSString *)cacheDirectory
                        installedPaths:(NSArray<NSString *> *)installedPaths
                    notificationCenter:(NSNotificationCenter *)center
                           runningName:(QTSandboxRunningName)runningName
                                 queue:(dispatch_queue_t)queue NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
// Main thread. Returns at once; the scan runs on `queue`. Calling twice does nothing.
- (void)start;
- (void)stop;
@property(nonatomic, readonly) dispatch_queue_t queue;
// Read on `queue` (tests): bundle IDs deleted by the start scan / after a quit.
@property(nonatomic, readonly, copy) NSArray<NSString *> *clearedAtStart;
@property(nonatomic, readonly, copy) NSArray<NSString *> *clearedAfterQuit;
@end
NS_ASSUME_NONNULL_END
