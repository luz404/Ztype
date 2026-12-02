#import <Cocoa/Cocoa.h>

NS_ASSUME_NONNULL_BEGIN
extern NSNotificationName const QTClipboardHistoryDidChangeNotification;
extern NSErrorDomain const QTClipboardHistoryErrorDomain;

// Read types before string data. A provider can be replaced by a test double.
@protocol QTClipboardPasteboard <NSObject>
- (NSInteger)changeCount;
- (NSArray<NSString *> *)types;
- (nullable NSString *)readString;
- (BOOL)writeString:(NSString *)text;
@end
FOUNDATION_EXPORT BOOL QTClipboardTypesAreSafe(NSArray<NSString *> *types);

// Main-thread, explicitly invoked local service. Initialization only loads its
// own history file and purges expired history; it never accesses a pasteboard.
@interface QTClipboardHistory : NSObject
@property(class, nonatomic, readonly) QTClipboardHistory *sharedHistory;
@property(nonatomic, readonly, copy) NSString *directory;
@property(nonatomic, readonly, copy) NSString *filePath;
@property(nonatomic, readonly, nullable) NSError *lastError;
@property(nonatomic, getter=isEnabled) BOOL enabled;
- (instancetype)initWithDirectory:(NSString *)directory error:(NSError **)error;
- (instancetype)initWithDirectory:(NSString *)directory
                      pasteboard:(id<QTClipboardPasteboard>)pasteboard
                           clock:(NSDate * (^)(void))clock
                           error:(NSError **)error NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
// Start/stop only controls collection. Neither operation clears history.
- (void)startMonitoring;
- (void)stopMonitoring;
// The first enabled tick establishes a changeCount baseline without reading
// content. Following ticks read types/text only after a new changeCount.
- (void)pollPasteboard;
// Injected text/types/date; no pasteboard access. Ignored input returns NO with
// no error. Persistence failure returns NO with an error and preserves state.
- (BOOL)observeText:(nullable NSString *)text types:(NSArray<NSString *> *)types
             atDate:(NSDate *)date error:(NSError **)error;
// Immutable snapshots; no disk or pasteboard reads/writes. Entries have
// id, text, copiedAt (Unix seconds). Newest first, at most 100, within 7 days.
- (NSArray<NSDictionary<NSString *, id> *> *)entries;
- (NSArray<NSDictionary<NSString *, id> *> *)entriesAtDate:(NSDate *)date;
- (BOOL)purgeExpiredAtDate:(NSDate *)date error:(NSError **)error;
- (BOOL)purgeExpiredHistoryWithError:(NSError **)error;
- (BOOL)deleteEntryWithID:(NSString *)identifier error:(NSError **)error;
// Call only after a UI confirmation or equivalent explicit user action.
- (BOOL)clearHistoryWithError:(NSError **)error;
// Explicit copy writes only the requested current entry to the pasteboard.
- (BOOL)copyEntryWithID:(NSString *)identifier error:(NSError **)error;
@end

@interface QTClipboardHistoryWindow : NSWindowController <NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate>
@property(class, nonatomic, readonly) QTClipboardHistoryWindow *sharedWindow;
// When bound to application preferences, the owner persists the requested state
// and updates the service. A failed save leaves collection unchanged. Merely
// assigning this handler does not load preferences, enable collection or read it.
@property(nonatomic, copy, nullable) BOOL (^enabledChangeHandler)(BOOL enabled, NSError **error);
- (instancetype)initWithHistory:(QTClipboardHistory *)history;
// Opens the manager without enabling collection or reading the clipboard.
- (void)showHistory;
@end
NS_ASSUME_NONNULL_END
