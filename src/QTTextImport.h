#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface QTTextImportResult : NSObject
// Validated final list, including the existing phrases. Nothing is persisted.
@property(nonatomic, copy, readonly) NSArray<NSDictionary<NSString *, id> *> *phrases;
@property(nonatomic, copy, readonly) NSString *formatName;
@property(nonatomic, readonly) NSUInteger sourceCount;
@property(nonatomic, readonly) NSUInteger addedCount;
@property(nonatomic, readonly) NSUInteger updatedCount;
@property(nonatomic, readonly) NSUInteger duplicateCount;
@property(nonatomic, readonly) NSUInteger invalidCount;
// One-based row numbers only. No phrase content or potential secrets in errors.
@property(nonatomic, copy, readonly) NSArray<NSNumber *> *invalidRows;
@end

@interface QTTextImport : NSObject
// macOS text replacement .plist (phrase/shortcut), or a JSON array of
// code/text/priority records, or JSON {customPhrases:[...]}. Max input 5 MB.
// Codes are trimmed/lowercased. Invalid rows are counted/skipped for preview.
// The same code+text pair is merged using the larger priority; same code with
// different text remains selectable. The caller explicitly applies the result.
+ (nullable QTTextImportResult *)previewData:(NSData *)data
                            existingPhrases:(NSArray<NSDictionary<NSString *, id> *> *)existing
                                      error:(NSError * _Nullable * _Nullable)error;
// Exports only custom phrase data, never other preferences or AI credentials.
+ (nullable NSData *)JSONDataForPhrases:(NSArray<NSDictionary<NSString *, id> *> *)phrases
                                error:(NSError * _Nullable * _Nullable)error;
@end

NS_ASSUME_NONNULL_END
