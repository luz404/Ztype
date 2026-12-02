#import <Foundation/Foundation.h>
#import "../src/QTTextImport.h"

int main(void) {
    @autoreleasepool {
        NSArray *existing = @[@{@"code":@"brb", @"text":@"马上回来", @"priority":@900}];
        NSArray *system = @[@{@"shortcut":@" BRB ", @"phrase":@"马上回来"},
            @{@"shortcut":@"ADDR", @"phrase":@"测试地址"},
            @{@"shortcut":@"hi2", @"phrase":@"你好"},
            @{@"shortcut":@"bad!", @"phrase":@"无效编码"},
            @{@"shortcut":@"multiline", @"phrase":@"两\n行"}];
        for (NSNumber *format in @[@(NSPropertyListXMLFormat_v1_0), @(NSPropertyListBinaryFormat_v1_0)]) {
            NSData *data = [NSPropertyListSerialization dataWithPropertyList:system format:format.unsignedIntegerValue options:0 error:NULL];
            NSError *error = nil;
            QTTextImportResult *result = [QTTextImport previewData:data existingPhrases:existing error:&error];
            NSCAssert(result && !error && result.sourceCount == 5 && result.addedCount == 2 && result.duplicateCount == 1 &&
                result.invalidCount == 2 && result.updatedCount == 0 && result.phrases.count == 3, @"system import count preview");
            NSCAssert([result.phrases[0][@"priority"] integerValue] == 900 && [result.phrases[1][@"code"] isEqualToString:@"addr"],
                @"normalization and preserving stronger existing priority");
            NSCAssert(([result.invalidRows isEqual:@[@4,@5]]), @"errors only identify row numbers");
        }
        NSArray *incoming = @[@{@"code":@"brb", @"text":@"马上回来", @"priority":@950},
            @{@"code":@"brb", @"text":@"稍后回来", @"priority":@100},
            @{@"code":@"brb", @"text":@"稍后回来", @"priority":@200},
            @{@"code":@"bad", @"text":@"数值错误", @"priority":@1.5}];
        NSData *data = [NSJSONSerialization dataWithJSONObject:@{@"customPhrases":incoming} options:0 error:NULL];
        QTTextImportResult *result = [QTTextImport previewData:data existingPhrases:existing error:NULL];
        NSCAssert(result.addedCount == 1 && result.updatedCount == 1 && result.duplicateCount == 2 && result.invalidCount == 1,
            @"JSON duplicate merge and preview semantics");
        NSCAssert([result.phrases[1][@"priority"] integerValue] == 200, @"same imported pair uses maximum priority");
        NSData *export = [QTTextImport JSONDataForPhrases:result.phrases error:NULL];
        QTTextImportResult *roundtrip = [QTTextImport previewData:export existingPhrases:@[] error:NULL];
        NSCAssert([roundtrip.phrases isEqual:result.phrases], @"export/import preserves exact validated phrases");
        NSCAssert(![QTTextImport previewData:[@"garbage" dataUsingEncoding:NSUTF8StringEncoding] existingPhrases:@[] error:NULL], @"malformed file rejected");
        NSCAssert(![QTTextImport previewData:[NSMutableData dataWithLength:5 * 1024 * 1024 + 1] existingPhrases:@[] error:NULL], @"input size bound");
        NSCAssert((![QTTextImport JSONDataForPhrases:@[existing[0],existing[0]] error:NULL]), @"duplicate exports rejected");
        NSCAssert([QTTextImport previewData:[@"[]" dataUsingEncoding:NSUTF8StringEncoding] existingPhrases:existing error:NULL].phrases.count == 1,
            @"empty import leaves existing phrases untouched");
        printf("Text import: XML/binary plist, JSON, normalization, duplicate priority merge, preview counts, invalid rows and export roundtrip passed.\n");
    }
    return 0;
}
