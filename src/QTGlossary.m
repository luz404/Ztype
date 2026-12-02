#import "QTGlossary.h"

static QTGlossary *QTSharedGlossary;

@implementation QTGlossary {
    NSDictionary<NSString *, NSString *> *_entries;
}

+ (instancetype)sharedGlossary {
    if (!QTSharedGlossary) QTSharedGlossary = [[self alloc] initWithEntries:@{}];
    return QTSharedGlossary;
}

+ (void)setSharedGlossary:(QTGlossary *)glossary {
    // Configured once on the main thread before constructing IMK controllers.
    QTSharedGlossary = glossary ?: [[self alloc] initWithEntries:@{}];
}

- (instancetype)initWithContentsOfURL:(NSURL *)url {
    NSData *data = url.isFileURL ? [NSData dataWithContentsOfURL:url options:NSDataReadingMappedIfSafe error:NULL] : nil;
    id entries = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
    return [self initWithEntries:[entries isKindOfClass:NSDictionary.class] ? entries : @{}];
}

- (instancetype)initWithEntries:(NSDictionary<NSString *, NSString *> *)entries {
    self = [super init];
    if (self) {
        NSMutableDictionary *valid = [NSMutableDictionary dictionaryWithCapacity:entries.count];
        for (id key in entries) {
            id value = entries[key];
            if ([key isKindOfClass:NSString.class] && [key length] &&
                [value isKindOfClass:NSString.class] && [value length]) {
                valid[[key copy]] = [value copy];
            }
        }
        _entries = [valid copy];
    }
    return self;
}

- (NSUInteger)entryCount { return _entries.count; }
- (NSString *)glossForText:(NSString *)text { return _entries[text]; }
@end
