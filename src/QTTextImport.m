#import "QTTextImport.h"
#import <CoreFoundation/CoreFoundation.h>
#import <math.h>

static NSError *QTImportError(NSString *message) {
    return [NSError errorWithDomain:@"QuietType.TextImport" code:1
        userInfo:@{NSLocalizedDescriptionKey: message}];
}

static NSDictionary *QTValidatePhrase(id entry, BOOL allowSystem, BOOL normalize) {
    if (![entry isKindOfClass:NSDictionary.class]) return nil;
    BOOL system = allowSystem && entry[@"code"] == nil && entry[@"text"] == nil &&
        (entry[@"shortcut"] != nil || entry[@"phrase"] != nil);
    id code = entry[system ? @"shortcut" : @"code"];
    id text = entry[system ? @"phrase" : @"text"];
    id priority = system ? @100 : (entry[@"priority"] ?: @100);
    if (![code isKindOfClass:NSString.class] || ![text isKindOfClass:NSString.class] ||
        ![priority isKindOfClass:NSNumber.class] || CFGetTypeID((__bridge CFTypeRef)priority) == CFBooleanGetTypeID()) return nil;
    if (normalize) code = [[code stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] lowercaseString];
    NSCharacterSet *invalidCode = [NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyz0123456789"].invertedSet;
    double rank = [priority doubleValue];
    if (![code length] || [code length] > 32 || [code rangeOfCharacterFromSet:invalidCode].location != NSNotFound ||
        ![text length] || [text length] > 128 || [text rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound ||
        [text rangeOfCharacterFromSet:NSCharacterSet.newlineCharacterSet].location != NSNotFound ||
        !isfinite(rank) || floor(rank) != rank || rank < 0 || rank > 1000000) return nil;
    return @{@"code": [code copy], @"text": [text copy], @"priority": @([priority integerValue])};
}

@interface QTTextImportResult ()
@property(nonatomic, copy, readwrite) NSArray<NSDictionary<NSString *, id> *> *phrases;
@property(nonatomic, copy, readwrite) NSString *formatName;
@property(nonatomic, readwrite) NSUInteger sourceCount;
@property(nonatomic, readwrite) NSUInteger addedCount;
@property(nonatomic, readwrite) NSUInteger updatedCount;
@property(nonatomic, readwrite) NSUInteger duplicateCount;
@property(nonatomic, readwrite) NSUInteger invalidCount;
@property(nonatomic, copy, readwrite) NSArray<NSNumber *> *invalidRows;
@end
@implementation QTTextImportResult
@end

@implementation QTTextImport
+ (QTTextImportResult *)previewData:(NSData *)data existingPhrases:(NSArray<NSDictionary<NSString *,id> *> *)existing error:(NSError **)error {
    if (![data isKindOfClass:NSData.class] || !data.length || data.length > 5 * 1024 * 1024) {
        if (error) *error = QTImportError(@"导入文件不能为空，且不能超过 5 MB。");
        return nil;
    }
    if (![existing isKindOfClass:NSArray.class] || existing.count > 10000) {
        if (error) *error = QTImportError(@"现有短语列表无效，未进行导入。");
        return nil;
    }
    id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    BOOL isJSON = parsed != nil;
    if (!parsed) parsed = [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListImmutable format:NULL error:NULL];
    if ([parsed isKindOfClass:NSDictionary.class]) parsed = parsed[@"customPhrases"];
    if (![parsed isKindOfClass:NSArray.class] || [parsed count] > 10000) {
        if (error) *error = QTImportError(@"需要 macOS 文本替换 plist 或自定义短语 JSON，最多 10000 条。");
        return nil;
    }
    NSMutableArray<NSArray *> *order = [NSMutableArray array];
    NSMutableDictionary<NSArray *, NSDictionary *> *merged = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSArray *, NSDictionary *> *original = [NSMutableDictionary dictionary];
    for (id entry in existing) {
        NSDictionary *phrase = QTValidatePhrase(entry, NO, NO);
        if (!phrase) {
            if (error) *error = QTImportError(@"现有短语列表包含无效条目，未进行导入。");
            return nil;
        }
        NSArray *key = @[phrase[@"code"], phrase[@"text"]];
        if (original[key]) {
            if (error) *error = QTImportError(@"现有短语列表包含重复条目，未进行导入。");
            return nil;
        }
        original[key] = phrase;
        merged[key] = phrase;
        [order addObject:key];
    }
    NSUInteger row = 0, duplicates = 0;
    NSMutableArray *invalidRows = [NSMutableArray array];
    BOOL sawSystem = NO;
    for (id entry in parsed) {
        ++row;
        NSDictionary *phrase = QTValidatePhrase(entry, YES, YES);
        if (!phrase) { [invalidRows addObject:@(row)]; continue; }
        if ([entry isKindOfClass:NSDictionary.class] && entry[@"shortcut"] && !entry[@"code"]) sawSystem = YES;
        NSArray *key = @[phrase[@"code"], phrase[@"text"]];
        NSDictionary *previous = merged[key];
        if (previous) {
            ++duplicates;
            if ([phrase[@"priority"] integerValue] > [previous[@"priority"] integerValue]) merged[key] = phrase;
        } else {
            if (merged.count >= 10000) {
                if (error) *error = QTImportError(@"合并后的短语超过 10000 条，未进行导入。");
                return nil;
            }
            merged[key] = phrase;
            [order addObject:key];
        }
    }
    NSMutableArray *final = [NSMutableArray arrayWithCapacity:merged.count];
    NSUInteger added = 0, updated = 0;
    for (NSArray *key in order) {
        NSDictionary *phrase = merged[key];
        [final addObject:phrase];
        if (!original[key]) ++added;
        else if (![original[key][@"priority"] isEqual:phrase[@"priority"]]) ++updated;
    }
    QTTextImportResult *result = [QTTextImportResult new];
    result.phrases = [final copy];
    result.formatName = sawSystem || !isJSON ? @"macOS 文本替换" : @"Ztype 自定义短语 JSON";
    result.sourceCount = [parsed count];
    result.addedCount = added;
    result.updatedCount = updated;
    result.duplicateCount = duplicates;
    result.invalidCount = invalidRows.count;
    result.invalidRows = [invalidRows copy];
    return result;
}

+ (NSData *)JSONDataForPhrases:(NSArray<NSDictionary<NSString *,id> *> *)phrases error:(NSError **)error {
    if (![phrases isKindOfClass:NSArray.class] || phrases.count > 10000) {
        if (error) *error = QTImportError(@"短语列表无效，无法导出。");
        return nil;
    }
    NSMutableArray *validated = [NSMutableArray array];
    NSMutableSet *seen = [NSMutableSet set];
    for (id entry in phrases) {
        NSDictionary *phrase = QTValidatePhrase(entry, NO, NO);
        NSArray *key = phrase ? @[phrase[@"code"], phrase[@"text"]] : nil;
        if (!phrase || [seen containsObject:key]) {
            if (error) *error = QTImportError(@"短语列表存在无效或重复条目，无法导出。");
            return nil;
        }
        [seen addObject:key];
        [validated addObject:phrase];
    }
    NSData *data = [NSJSONSerialization dataWithJSONObject:@{@"schemaVersion":@1, @"customPhrases":validated}
        options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys error:NULL];
    if (!data || data.length > 5 * 1024 * 1024) {
        if (error) *error = QTImportError(@"短语导出超过 5 MB 限制。");
        return nil;
    }
    return data;
}
@end
