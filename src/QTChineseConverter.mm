#import "QTChineseConverter.h"

#include <memory>
#include <string>

// Declarations copied from OpenCC 556ed22 (src/Config.hpp, src/Converter.hpp),
// the revision built into the bundled librime. Only the members used
// here are declared; the definitions come from librime's exported symbols.
// `internal` only keeps Config's layout identical to the real class.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wunused-private-field"
namespace opencc {
class Converter {
public:
  std::string Convert(const std::string &text) const;
};
class Config {
public:
  Config();
  virtual ~Config();
  std::shared_ptr<Converter> NewFromFile(const std::string &fileName);

private:
  void *internal;
};
} // namespace opencc
#pragma clang diagnostic pop

static NSLock *QTConverterLock(void) {
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSLock new]; });
    return lock;
}

static NSString *QTConverterDirectory;
static std::shared_ptr<opencc::Converter> QTConverters[2];
static BOOL QTConverterTried[2];

static NSString *QTDefaultConverterDirectory(void) {
    NSString *resources = NSBundle.mainBundle.resourcePath ?: @"";
    return [[resources stringByAppendingPathComponent:@"rime"] stringByAppendingPathComponent:@"opencc"];
}

@implementation QTChineseConverter

+ (void)setDataDirectory:(NSString *)directory {
    NSLock *lock = QTConverterLock();
    [lock lock];
    QTConverterDirectory = [directory copy];
    for (int i = 0; i < 2; i++) { QTConverters[i].reset(); QTConverterTried[i] = NO; }
    [lock unlock];
}

+ (NSString *)dataDirectory {
    NSLock *lock = QTConverterLock();
    [lock lock];
    NSString *directory = QTConverterDirectory.length ? QTConverterDirectory : QTDefaultConverterDirectory();
    [lock unlock];
    return directory;
}

+ (NSString *)convertText:(NSString *)text toTraditional:(BOOL)traditional {
    if (!text.length) return text;
    int index = traditional ? 0 : 1;
    std::shared_ptr<opencc::Converter> converter;
    NSLock *lock = QTConverterLock();
    [lock lock];
    if (!QTConverterTried[index]) {
        QTConverterTried[index] = YES;
        NSString *directory = QTConverterDirectory.length ? QTConverterDirectory : QTDefaultConverterDirectory();
        NSString *path = [directory stringByAppendingPathComponent:traditional ? @"s2t.json" : @"t2s.json"];
        if ([NSFileManager.defaultManager fileExistsAtPath:path]) {
            try {
                opencc::Config config;
                QTConverters[index] = config.NewFromFile(path.fileSystemRepresentation);
            } catch (...) {
                QTConverters[index].reset();
            }
        }
        if (!QTConverters[index]) NSLog(@"Ztype: OpenCC data unavailable at %@", path);
    }
    converter = QTConverters[index];
    [lock unlock];
    if (!converter) return nil;
    const char *utf8 = text.UTF8String;
    if (!utf8) return nil;
    try {
        std::string converted = converter->Convert(std::string(utf8));
        return [[NSString alloc] initWithBytes:converted.data() length:converted.size() encoding:NSUTF8StringEncoding];
    } catch (...) {
        return nil;
    }
}

@end
