// #46 #9: the input method's sandboxed-app cache cleaner. Temporary folder
// only, a private notification center and a fake "running" table: never the
// real DARWIN_USER_CACHE_DIR, never NSWorkspace notifications.
#import <Cocoa/Cocoa.h>
#import "../src/QTSandboxCacheWatcher.h"

static int failures = 0;
static void Check(BOOL ok, NSString *message) {
    if (!ok) { fprintf(stderr, "FAIL: %s\n", message.UTF8String); failures++; }
}

@interface QTFakeQuitApplication : NSObject
@property(nonatomic, copy) NSString *bundleIdentifier;
@end
@implementation QTFakeQuitApplication
@end

int main(int argc, const char **argv) { @autoreleasepool {
    if (argc != 2) { fprintf(stderr, "usage: sandbox_cache_watcher_test <temporary directory>\n"); return 2; }
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *root = [[NSString stringWithUTF8String:argv[1]] stringByAppendingPathComponent:@"watcher"];
    NSString *caches = [root stringByAppendingPathComponent:@"UserCaches"];
    NSString *installed = [root stringByAppendingPathComponent:@"Library/Input Methods/Ztype.app"];
    NSString *le = QTIntlCacheFileName, *kbdx = QTIntlCacheIndexFileName;
    NSData *stale = [@"/System/Library/Input Methods/SCIM.app" dataUsingEncoding:NSUTF8StringEncoding];
    NSMutableData *known = [stale mutableCopy];
    [known appendData:[installed dataUsingEncoding:NSUTF8StringEncoding]];
    NSString *(^at)(NSString *, NSString *) = ^NSString *(NSString *name, NSString *file) {
        return [[caches stringByAppendingPathComponent:name] stringByAppendingPathComponent:file];
    };
    void (^put)(NSString *, NSString *, NSData *) = ^(NSString *name, NSString *file, NSData *data) {
        [fm createDirectoryAtPath:[caches stringByAppendingPathComponent:name] withIntermediateDirectories:YES attributes:nil error:NULL];
        Check([data writeToFile:at(name, file) atomically:NO], @"fixture written");
    };
    for (NSString *name in @[@"com.tencent.xinWeChat", @"com.tencent.qq", @"com.example.stale", @"com.example.idle"]) {
        put(name, le, stale); put(name, kbdx, stale);
    }
    put(@"com.tencent.xinWeChat", @"keep.db", stale);
    put(@"com.apple.Notes", le, stale); put(@"com.apple.Notes", kbdx, known);
    put(@"com.apple.Keyboard-Settings.extension", le, stale);
    NSString *outside = [root stringByAppendingPathComponent:@"Outside"];
    [fm createDirectoryAtPath:outside withIntermediateDirectories:YES attributes:nil error:NULL];
    [stale writeToFile:[outside stringByAppendingPathComponent:le] atomically:NO];
    [stale writeToFile:[outside stringByAppendingPathComponent:kbdx] atomically:NO];
    Check([fm createSymbolicLinkAtPath:[caches stringByAppendingPathComponent:@"com.example.linkdir"] withDestinationPath:outside error:NULL],
          @"symlinked folder fixture");

    // Running instances by bundle ID. WeChat, QQ (two instances) and "idle"
    // run at start; the gate holds the first background lookup.
    NSMutableDictionary<NSString *, NSNumber *> *running = [@{@"com.tencent.xinWeChat": @1, @"com.tencent.qq": @2,
                                                              @"com.example.idle": @1} mutableCopy];
    NSLock *lock = [NSLock new];
    dispatch_semaphore_t gate = dispatch_semaphore_create(0);
    __block BOOL gated = YES, lookupOnMain = NO;
    __block NSUInteger lookups = 0;
    QTSandboxRunningName runningName = ^NSString *(NSString *bundleID) {
        if (NSThread.isMainThread) lookupOnMain = YES;
        [lock lock]; BOOL wait = gated; gated = NO; lookups++; NSInteger count = running[bundleID].integerValue; [lock unlock];
        if (wait) dispatch_semaphore_wait(gate, DISPATCH_TIME_FOREVER);
        return count > 0 ? bundleID : nil;
    };
    NSNotificationCenter *center = [NSNotificationCenter new];
    dispatch_queue_t queue = dispatch_queue_create("test.sandbox-cache", DISPATCH_QUEUE_SERIAL);
    QTSandboxCacheWatcher *watcher = [[QTSandboxCacheWatcher alloc] initWithCacheDirectory:caches installedPaths:@[installed]
        notificationCenter:center runningName:runningName queue:queue];
    void (^quit)(NSString *) = ^(NSString *bundleID) {
        QTFakeQuitApplication *application = [QTFakeQuitApplication new];
        application.bundleIdentifier = bundleID;
        [center postNotificationName:NSWorkspaceDidTerminateApplicationNotification object:nil
                            userInfo:@{NSWorkspaceApplicationKey: application}];
    };
    void (^drain)(void) = ^{ dispatch_sync(queue, ^{}); };

    // 1. Start returns at once; the scan waits on the background queue.
    CFAbsoluteTime started = CFAbsoluteTimeGetCurrent();
    [watcher start];
    CFAbsoluteTime elapsed = CFAbsoluteTimeGetCurrent() - started;
    Check(elapsed < 0.2 && [fm fileExistsAtPath:at(@"com.example.stale", le)],
          [NSString stringWithFormat:@"start does not block the main thread (%.3f s) and deletes nothing synchronously", elapsed]);
    dispatch_semaphore_signal(gate);
    drain();
    Check(!lookupOnMain, @"running lookups happen on the background queue");
    Check([watcher.clearedAtStart isEqual:@[@"com.example.stale"]] &&
          ![fm fileExistsAtPath:at(@"com.example.stale", le)] && ![fm fileExistsAtPath:at(@"com.example.stale", kbdx)],
          [NSString stringWithFormat:@"start scan deletes only stale caches of apps that are not running (%@)", watcher.clearedAtStart]);
    Check([fm fileExistsAtPath:at(@"com.tencent.xinWeChat", le)] && [fm fileExistsAtPath:at(@"com.tencent.qq", kbdx)] &&
          [fm fileExistsAtPath:at(@"com.example.idle", le)], @"running apps' caches are kept");
    Check([fm fileExistsAtPath:at(@"com.apple.Notes", le)] && [fm fileExistsAtPath:at(@"com.apple.Notes", kbdx)],
          @"a cache that already lists Ztype is kept");
    Check([fm fileExistsAtPath:at(@"com.apple.Keyboard-Settings.extension", le)] &&
          [fm fileExistsAtPath:[outside stringByAppendingPathComponent:le]], @"Keyboard settings folder and symlinked folders are left alone");
    NSUInteger firstScanLookups = lookups;
    [watcher start];
    drain();
    Check(lookups == firstScanLookups && firstScanLookups == 4, @"a second start does not scan again");

    // 2. WeChat quits: only its two files go. "idle" also stopped running but
    //    did not post a quit: its cache stays (no scan, no poll).
    [lock lock]; [running removeObjectForKey:@"com.tencent.xinWeChat"]; [running removeObjectForKey:@"com.example.idle"]; [lock unlock];
    dispatch_semaphore_t hold = dispatch_semaphore_create(0);
    dispatch_async(queue, ^{ dispatch_semaphore_wait(hold, DISPATCH_TIME_FOREVER); });
    quit(@"com.tencent.xinWeChat");
    Check([fm fileExistsAtPath:at(@"com.tencent.xinWeChat", le)], @"the quit notification handler does no file work on the main thread");
    dispatch_semaphore_signal(hold);
    drain();
    Check(![fm fileExistsAtPath:at(@"com.tencent.xinWeChat", le)] && ![fm fileExistsAtPath:at(@"com.tencent.xinWeChat", kbdx)] &&
          [fm fileExistsAtPath:at(@"com.tencent.xinWeChat", @"keep.db")], @"after WeChat quits exactly its two cache files are deleted");
    Check([fm fileExistsAtPath:at(@"com.example.idle", le)] && [fm fileExistsAtPath:at(@"com.tencent.qq", le)],
          @"other apps' caches are not touched by WeChat quitting");
    Check([watcher.clearedAfterQuit isEqual:@[@"com.tencent.xinWeChat"]], @"quit cleanup is recorded");

    // 3. One of two QQ instances quits: kept. The last one quits: deleted.
    [lock lock]; running[@"com.tencent.qq"] = @1; [lock unlock];
    quit(@"com.tencent.qq");
    drain();
    Check([fm fileExistsAtPath:at(@"com.tencent.qq", le)], @"while another QQ instance runs its cache stays");
    [lock lock]; [running removeObjectForKey:@"com.tencent.qq"]; [lock unlock];
    quit(@"com.tencent.qq");
    drain();
    Check(![fm fileExistsAtPath:at(@"com.tencent.qq", le)] && ![fm fileExistsAtPath:at(@"com.tencent.qq", kbdx)],
          @"the last QQ instance quitting deletes its cache");

    // 4. Known caches, links, odd names and unknown apps change nothing.
    quit(@"com.apple.Notes"); quit(@"com.example.linkdir"); quit(@"../Outside"); quit(@"com.apple.Keyboard-Settings.extension");
    quit(@"com.example.never");
    QTFakeQuitApplication *nameless = [QTFakeQuitApplication new];
    [center postNotificationName:NSWorkspaceDidTerminateApplicationNotification object:nil userInfo:@{NSWorkspaceApplicationKey: nameless}];
    [center postNotificationName:NSWorkspaceDidTerminateApplicationNotification object:nil userInfo:nil];
    drain();
    Check([fm fileExistsAtPath:at(@"com.apple.Notes", kbdx)] && [fm fileExistsAtPath:[outside stringByAppendingPathComponent:le]] &&
          [fm fileExistsAtPath:[outside stringByAppendingPathComponent:kbdx]] &&
          [fm fileExistsAtPath:at(@"com.apple.Keyboard-Settings.extension", le)] &&
          [fm destinationOfSymbolicLinkAtPath:[caches stringByAppendingPathComponent:@"com.example.linkdir"] error:NULL],
          @"known caches, symlinked folders, '..' and the Keyboard settings folder are never deleted");
    Check([watcher.clearedAfterQuit isEqual:(@[@"com.tencent.xinWeChat", @"com.tencent.qq"])], @"nothing else was cleared");

    // 5. After stop, quits are ignored.
    [watcher stop];
    quit(@"com.example.idle");
    drain();
    Check([fm fileExistsAtPath:at(@"com.example.idle", le)], @"a stopped watcher ignores quits");

    // 6. The production factory refuses anything but the installed bundle.
    Check(QTSandboxCacheWatcher.installedInputMethodWatcher == nil,
          @"a test host or development build never gets a watcher for the real caches");

    [fm removeItemAtPath:root error:NULL];
    if (failures) { fprintf(stderr, "sandbox cache watcher: %d failures\n", failures); return 1; }
    printf("sandbox cache watcher: OK\n");
    return 0;
}}
