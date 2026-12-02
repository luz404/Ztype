#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN
typedef BOOL (^QTInstallValidation)(NSURL *application, NSError **error);
typedef BOOL (^QTInstallAction)(NSError **error);

@interface QTInstallTransaction : NSObject
- (instancetype)initWithLibraryURL:(NSURL *)libraryURL
                        payloadURL:(NSURL *)payloadURL
                         validator:(QTInstallValidation)validator;
// Both callbacks run on the caller's queue. The first runs after staging and
// validating, immediately before moving any old app; the second validates the
// installed app's registration. Any failure restores old app paths.
- (nullable NSDictionary *)installBeforeReplacing:(QTInstallAction)before
                                 verifyInstalled:(QTInstallValidation)after
                                           error:(NSError **)error;
@end
NS_ASSUME_NONNULL_END
