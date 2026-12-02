#import <Foundation/Foundation.h>
#import "QTEditingHelpers.h"
@class QTTextCommitToken;
NS_ASSUME_NONNULL_BEGIN

@interface QTTextClientBridge : NSObject
// All reads are a bounded, verified window around the current caret/mark.
// YES means an explicit replacement was sent; callers must not insert twice.
+ (BOOL)insertText:(NSString *)text client:(id)client options:(QTEditingOptions)options replacingMarked:(BOOL)marked;
+ (BOOL)deleteBackwardInClient:(id)client options:(QTEditingOptions)options;
+ (BOOL)convertSelectionInClient:(id)client traditional:(BOOL)traditional;
// Immutable, memory-only evidence for one just-inserted commit (1..128 UTF-16
// units). It holds the client weakly and never reads beyond a bounded context.
// Unsupported range/length/mark APIs, a selection, or an active mark return nil.
+ (nullable QTTextCommitToken *)captureCommitForText:(NSString *)text client:(id)client;
// Revalidates identity, caret, complete commit and its captured surroundings;
// deletes only the final whole grapheme. YES means a write was attempted, so
// the caller must consume the key even if confirmation fails or a host throws.
// confirmed is YES only after exact post-write text, mark and caret validation.
+ (BOOL)deleteBackwardForCommit:(nullable QTTextCommitToken *)token client:(id)client confirmed:(BOOL * _Nullable)confirmed;
@end
NS_ASSUME_NONNULL_END
