#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Immutable, exact Chinese-word lookup. No networking or character-by-character
// fallback: an unknown phrase has no gloss rather than a fabricated translation.
@interface QTGlossary : NSObject
@property(nonatomic, readonly) NSUInteger entryCount;
+ (instancetype)sharedGlossary;
+ (void)setSharedGlossary:(QTGlossary *)glossary;
- (instancetype)initWithContentsOfURL:(nullable NSURL *)url;
- (instancetype)initWithEntries:(NSDictionary<NSString *, NSString *> *)entries;
- (nullable NSString *)glossForText:(NSString *)text;
@end

NS_ASSUME_NONNULL_END
