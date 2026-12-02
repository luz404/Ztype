#import <Cocoa/Cocoa.h>
@class QTPreferences;

NS_ASSUME_NONNULL_BEGIN
extern NSErrorDomain const QTOptionalServicesErrorDomain;

typedef NS_ENUM(NSInteger, QTAIAction) {
    QTAIActionPolish = 0,
    QTAIActionTranslateEnglish = 1,
    QTAIActionTranslateChinese = 2
};

// Pure functions: no preferences, Keychain, clipboard, network or host access.
FOUNDATION_EXPORT NSURLRequest * _Nullable QTCreateAIRequest(NSString *baseURL, NSString *model,
    NSString *APIKey, QTAIAction action, NSString *text, NSError **error);
FOUNDATION_EXPORT NSString * _Nullable QTParseAIResponse(NSData * _Nullable data,
    NSInteger statusCode, NSError **error);

@protocol QTOptionalCancellation <NSObject>
- (void)cancel;
@end
typedef void (^QTAITransportCompletion)(NSData * _Nullable data, NSInteger statusCode, NSError * _Nullable error);
@protocol QTAITransport <NSObject>
// This method is the only network-triggering boundary. Creating a transport is inert.
- (id<QTOptionalCancellation>)sendRequest:(NSURLRequest *)request completion:(QTAITransportCompletion)completion;
@end

// Main-thread API. A fake transport can validate all request/cancellation behavior
// without Keychain access, a running app, or any network request.
@interface QTAIClient : NSObject
@property(nonatomic, readonly, getter=isBusy) BOOL busy;
- (instancetype)initWithTransport:(id<QTAITransport>)transport;
- (BOOL)performAction:(QTAIAction)action text:(NSString *)text baseURL:(NSString *)baseURL
                model:(NSString *)model APIKey:(NSString *)key
           completion:(void (^)(NSString * _Nullable result, NSError * _Nullable error))completion
                error:(NSError **)error;
- (void)cancel;
@end

@interface QTOptionalServices : NSWindowController <NSWindowDelegate>
@property(class, nonatomic, readonly) QTOptionalServices *sharedController;
@property(nonatomic, copy, nullable) dispatch_block_t settingsHandler;
- (instancetype)initWithPreferences:(QTPreferences *)preferences transport:(nullable id<QTAITransport>)transport;
// These methods only open the UI. They do not send, request permissions, record,
// read the clipboard or insert text into a host application.
- (void)showAIWithText:(nullable NSString *)text;
- (void)showSpeech;
- (void)cancelAll;
@end
NS_ASSUME_NONNULL_END
