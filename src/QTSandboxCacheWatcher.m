#import "QTSandboxCacheWatcher.h"

@interface QTSandboxCacheWatcher ()
@property(nonatomic, copy, nullable) NSString *cacheDirectory;
@property(nonatomic, copy) NSArray<NSData *> *needles;
@property(nonatomic, strong) NSNotificationCenter *center;
@property(nonatomic, copy) QTSandboxRunningName runningName;
@property(nonatomic, readwrite) dispatch_queue_t queue;
@property(nonatomic, readwrite, copy) NSArray<NSString *> *clearedAtStart;
@property(nonatomic, strong) NSMutableArray<NSString *> *quitCleared;
@property(nonatomic) BOOL started;
@end

@implementation QTSandboxCacheWatcher

+ (instancetype)installedInputMethodWatcher {
    NSString *expected = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Input Methods/Ztype.app"];
    NSString *bundle = NSBundle.mainBundle.bundlePath;
    if (!bundle.length || ![bundle.stringByResolvingSymlinksInPath isEqual:expected.stringByResolvingSymlinksInPath]) return nil;
    NSString *own = NSBundle.mainBundle.bundleIdentifier;
    dispatch_queue_attr_t attributes = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_BACKGROUND, 0);
    return [[self alloc] initWithCacheDirectory:QTDarwinUserCacheDirectory()
                                 installedPaths:@[expected, bundle]
                             notificationCenter:NSWorkspace.sharedWorkspace.notificationCenter
                                    runningName:^NSString *(NSString *bundleID) {
        if ([bundleID isEqual:own]) return @"";  // never our own folder
        for (NSRunningApplication *application in [NSRunningApplication runningApplicationsWithBundleIdentifier:bundleID])
            if (!application.isTerminated) return application.localizedName ?: @"";
        return nil;
    } queue:dispatch_queue_create("org.quiettype.sandbox-cache", attributes)];
}

- (instancetype)initWithCacheDirectory:(NSString *)cacheDirectory installedPaths:(NSArray<NSString *> *)installedPaths
                    notificationCenter:(NSNotificationCenter *)center runningName:(QTSandboxRunningName)runningName
                                 queue:(dispatch_queue_t)queue {
    if ((self = [super init])) {
        _cacheDirectory = [cacheDirectory copy];
        _needles = QTSandboxCacheNeedles(installedPaths);
        _center = center;
        _runningName = [runningName copy];
        _queue = queue;
        _clearedAtStart = @[];
        _quitCleared = [NSMutableArray array];
    }
    return self;
}

- (void)dealloc { if (_started) [_center removeObserver:self]; }

- (void)start {
    if (self.started || !self.cacheDirectory.length || !self.needles.count) return;
    self.started = YES;
    [self.center addObserver:self selector:@selector(applicationDidTerminate:)
                        name:NSWorkspaceDidTerminateApplicationNotification object:nil];
    NSString *directory = self.cacheDirectory;
    NSArray<NSData *> *needles = self.needles;
    QTSandboxRunningName running = self.runningName;
    __weak typeof(self) weakSelf = self;
    dispatch_async(self.queue, ^{
        QTSandboxCacheScan *scan = QTScanSandboxCaches(directory, needles, running);
        weakSelf.clearedAtStart = scan.cleared;
    });
}

- (void)stop {
    if (!self.started) return;
    self.started = NO;
    [self.center removeObserver:self name:NSWorkspaceDidTerminateApplicationNotification object:nil];
}

- (NSArray<NSString *> *)clearedAfterQuit { return [self.quitCleared copy]; }

- (void)applicationDidTerminate:(NSNotification *)notification {
    NSRunningApplication *application = notification.userInfo[NSWorkspaceApplicationKey];
    NSString *bundleID = [application respondsToSelector:@selector(bundleIdentifier)] ? application.bundleIdentifier : nil;
    if (!self.started || !QTSandboxCacheFolderNameAllowed(bundleID)) return;
    NSString *directory = self.cacheDirectory;
    NSArray<NSData *> *needles = self.needles;
    QTSandboxRunningName running = self.runningName;
    __weak typeof(self) weakSelf = self;
    dispatch_async(self.queue, ^{
        if (QTClearSandboxCacheOfApp(directory, bundleID, needles, running) == QTCacheFolderStale)
            [weakSelf.quitCleared addObject:bundleID];
    });
}
@end
