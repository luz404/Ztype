#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// #55: word-level Simplified <-> Traditional conversion with the OpenCC code that
// is statically linked into librime, using OpenCC's default s2t / t2s data in
// <rime shared data>/opencc. The engine itself always works in Simplified, so
// learning data never sees Traditional text; only display / commit / selected
// text conversion goes through here.
@interface QTChineseConverter : NSObject
// Defaults to <main bundle>/Resources/rime/opencc. Changing it drops loaded converters.
+ (void)setDataDirectory:(nullable NSString *)directory;
+ (NSString *)dataDirectory;
// nil when the OpenCC data cannot be loaded or conversion fails.
+ (nullable NSString *)convertText:(NSString *)text toTraditional:(BOOL)traditional;
@end

NS_ASSUME_NONNULL_END
