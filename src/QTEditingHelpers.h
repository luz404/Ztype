#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_OPTIONS(NSUInteger, QTEditingOptions) {
    QTEditingOptionPairSymbols = 1 << 0,
    QTEditingOptionASCIIBetweenDigits = 1 << 1,
    QTEditingOptionSpaceChineseEnglish = 1 << 2,
    QTEditingOptionSpaceChineseNumber = 1 << 3,
    QTEditingOptionContinueList = 1 << 4,
    // Character modes for edits that already need a helper plan. A mode alone
    // does not intercept an otherwise ordinary key; native IME handling remains
    // responsible for ordinary punctuation and full-width text.
    QTEditingOptionChinesePunctuation = 1 << 5,
    QTEditingOptionFullWidth = 1 << 6,
};

@interface QTEditingPlan : NSObject
// Relative to the verified read window: before + selected + after (UTF-16).
@property(nonatomic, readonly) NSRange replacementRange;
@property(nonatomic, copy, readonly) NSString *text;
// Relative to that same window AFTER replacement, also in UTF-16 units.
@property(nonatomic, readonly) NSUInteger caretOffset;
@property(nonatomic, copy, readonly) NSString *reason;
@end

// Pure transformations. No client/document/clipboard/clock access occurs here.
// The host must only apply a plan outside IME composition, after verifying that
// the selected range and the supplied bounded text still match the document.
// nil means ordinary insertion/deletion should continue unchanged.
@interface QTEditingHelpers : NSObject
+ (nullable QTEditingPlan *)planForBefore:(NSString *)before selected:(NSString *)selected after:(NSString *)after
                               insertion:(NSString *)insertion options:(QTEditingOptions)options;
// The explicit document-start flag permits list handling on the first line.
// Without it, a list's line start must be visible as a newline inside before.
+ (nullable QTEditingPlan *)planForBefore:(NSString *)before selected:(NSString *)selected after:(NSString *)after
                               insertion:(NSString *)insertion windowStartsAtDocumentStart:(BOOL)startsAtBeginning
                                 options:(QTEditingOptions)options;
+ (nullable QTEditingPlan *)planForBackwardDeleteBefore:(NSString *)before selected:(NSString *)selected
                                                 after:(NSString *)after options:(QTEditingOptions)options;
+ (nullable QTEditingPlan *)planForSelectedChineseBefore:(NSString *)before selected:(NSString *)selected
                                                  after:(NSString *)after traditional:(BOOL)traditional;
@end

NS_ASSUME_NONNULL_END
