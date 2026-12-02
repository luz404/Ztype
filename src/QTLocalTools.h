#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

extern NSString *const QTLocalToolsPropertyName;

// Pure, bounded candidate generation. No clipboard API, network, user defaults,
// file access, or clock reads occur here. The caller supplies all current data.
@interface QTLocalTools : NSObject
// Result dictionaries contain text, comment, kind and integer priority.
// customPhrases can be QTPreferences.customPhrases or an isolated test fixture.
+ (NSArray<NSDictionary<NSString *, id> *> *)candidatesForInput:(NSString *)input
                                                        date:(NSDate *)date
                                                    timeZone:(NSTimeZone *)timeZone
                                               clipboardText:(nullable NSString *)clipboardText
                                               customPhrases:(NSArray<NSDictionary<NSString *, id> *> *)customPhrases;
// Set this string as the session property QTLocalToolsPropertyName before the
// matching native translation. Empty candidates produce an empty property.
// The Lua translator rejects stale/malformed input and creates native indexes.
+ (NSString *)serializedCandidates:(NSArray<NSDictionary<NSString *, id> *> *)candidates
                          forInput:(NSString *)input;
@end

NS_ASSUME_NONNULL_END
