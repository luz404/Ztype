#import <Cocoa/Cocoa.h>
NS_ASSUME_NONNULL_BEGIN
FOUNDATION_EXPORT BOOL QTValidateSignedPayload(NSURL *application, NSError **error);
// The bundled payload's Version, Build, SHA256 (zip) and ExecutableSHA256.
FOUNDATION_EXPORT NSDictionary *_Nullable QTPayloadManifest(void);
// Unregisters every LaunchServices copy of the input method except `installed`.
// Safe inside the install transaction: it never deletes files. Returns every
// stale path. `unregister` runs concurrently on background queues (#34); the
// call waits at most `timeLimit` seconds and reports an overrun in `timedOut`.
FOUNDATION_EXPORT NSArray<NSString *> *QTRetireStaleCopies(NSURL *library, NSURL *installed,
                                                           NSArray<NSURL *> *registered,
                                                           NSTimeInterval timeLimit, BOOL *_Nullable timedOut,
                                                           void (^unregister)(NSURL *bundle));
// Deletes old-version backups and leftover staging folders. Only after an
// install has committed; never touches personal data. Returns deleted paths.
FOUNDATION_EXPORT NSArray<NSString *> *QTDeleteOldVersions(NSURL *library);

// #9 #34 (11-02): sandboxed apps (App Store WeChat, QQ) each keep their own
// input-source cache; see src/QTSandboxCacheCleaner.h. No password is ever
// asked: the installer deletes those stale per-app caches instead.
// "微信、QQ 正在运行：退出后重新打开即可使用 Ztype。" At most three names,
// then "等 N 个应用". nil for an empty list.
FOUNDATION_EXPORT NSString *_Nullable QTReopenAppsText(NSArray<NSString *> *names);

// Error userInfo key holding the diagnostics JSON. The localized description
// stays a short sentence for people; diagnostics go only to the copy buttons.
FOUNDATION_EXPORT NSString *const QTDiagnosticsTextKey;
// How long begin-use waits for a fresh launch to be confirmed (#29): the first
// launch of an unnotarized package includes a Gatekeeper/XProtect scan.
FOUNDATION_EXPORT const NSTimeInterval QTLaunchWaitSeconds;

typedef NS_ENUM(NSInteger, QTInstallerActivationState) {
    QTInstallerActivationStateUnknown,
    QTInstallerActivationStatePending,
    // Registry flags are ready; this does not certify an IMK client session.
    QTInstallerActivationStateReady
};

typedef NS_ENUM(NSInteger, QTAddedCheck) {
    QTAddedCheckNotAdded,
    // TIS reports the parent and mode enabled: begin use now.
    QTAddedCheckReady,
    // The user added Ztype (preferences or parent flag) but TIS is not complete yet.
    QTAddedCheckAddedNotReady
};

// Call session methods on the main queue unless noted. No system settings or
// unrelated processes are modified, except the documented add-list refresh.
@interface QTInstallerSession : NSObject
@property(nonatomic, readonly) NSString *registrationSummary;
@property(nonatomic, readonly) NSString *registrationDiagnostics;
@property(nonatomic, readonly) QTInstallerActivationState activationState;
// The system lists both Ztype rows (TIS include-all). NO is the rare case where
// the user is told to reopen the installer.
@property(nonatomic, readonly) BOOL sourcesListed;
// Display names of running sandboxed apps whose stale cache is kept until
// they quit (#9). Empty when nothing needs reopening. The input method, not
// the installer, deletes those caches when the apps quit (#46).
@property(nonatomic, readonly) NSArray<NSString *> *appsToReopen;
// Called on main while begin-use waits for the launch, with seconds elapsed.
@property(nonatomic, copy, nullable) void (^launchWaitHandler)(NSTimeInterval elapsed);
- (BOOL)pauseExistingInputMethod:(NSError **)error;
// Any thread, inside the transaction before registration: concurrent
// lsregister -u of stale copies with a total time limit. Never deletes files.
- (void)retireStaleCopiesForApplication:(NSURL *)application;
// YES means the signed bundle and registration requests succeeded. The system
// may still require user activation; inspect activationState before offering use.
- (BOOL)registerAndEnableApplication:(NSURL *)application error:(NSError **)error;
// Reads only: validates/pins the installed app and refreshes source status. Does
// not register, enable, select, or launch an input source. YES can still be Pending.
- (BOOL)refreshInstalledInputMethod:(NSError **)error;
// For a reopened installer: registers the pinned app again as the user when
// the system does not list it. Requires a successful refresh first.
- (void)registerInstalledAgainIfUnlisted;
- (void)restorePreviousState;
// Explicit user action only: launches/reuses the exact signed installed app,
// verifies its running identity, then requests and observes one source switch.
// Success still requires an actual typing test in the user's target application.
- (BOOL)selectInstalledInputMethod:(NSError **)error;
- (void)openKeyboardSettings;

// #9: deletes stale per-app input-source caches of sandboxed apps through
// QTScanSandboxCaches (src/QTSandboxCacheCleaner.h, same safety rules). A
// running app's cache is kept and the app is named in appsToReopen; the
// installer does not watch it quit (#46). Results (bundle IDs and counts only)
// go to the diagnostics.
- (void)clearSandboxedAppCaches;
// Makes the "+" dialog list a newly registered Ztype without logging out:
// quits System Settings, ends the keyboard settings extension, deletes the
// four exact IntlDataCache files of this user, ends CursorUIViewService and
// TextInputSwitcher, then opens Keyboard settings. Bounded waits only.
- (void)refreshAddInputSourceList;
// Lightweight check for the 3-second poll: one TIS read and one preferences
// read; no signature validation and no waiting.
- (QTAddedCheck)checkAddedQuickly;
// Launches the installed Ztype once in the background, without selecting it,
// so the first-launch security scan and disk cache are done early (#35).
// Non-blocking; failures only go to diagnostics.
- (void)warmUpInstalledApplication;
@end
NS_ASSUME_NONNULL_END
