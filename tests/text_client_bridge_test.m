#import <Foundation/Foundation.h>
#import "../src/QTTextClientBridge.h"
@interface QTBridgeClient : NSObject
@property NSMutableString *text;
@property NSRange selection;
@property NSRange mark;
@property BOOL denyReads;
@property NSUInteger writes;
- (void)insertText:(id)text replacementRange:(NSRange)range;
@end
@implementation QTBridgeClient
- (instancetype)init { if ((self = [super init])) { _text = [NSMutableString string]; _mark = NSMakeRange(NSNotFound, 0); } return self; }
- (NSRange)selectedRange { return _selection; }
- (NSRange)markedRange { return _mark; }
- (NSInteger)length { return _text.length; }
- (NSAttributedString *)attributedSubstringFromRange:(NSRange)range {
    if (_denyReads || range.location > _text.length || range.length > _text.length - range.location) return nil;
    return [[NSAttributedString alloc] initWithString:[_text substringWithRange:range]];
}
- (void)insertText:(id)text replacementRange:(NSRange)range {
    NSCAssert(range.location != NSNotFound && NSMaxRange(range) <= _text.length, @"Explicit valid range");
    [_text replaceCharactersInRange:range withString:text]; _selection = NSMakeRange(range.location + [text length], 0);
    _mark = NSMakeRange(NSNotFound, 0); _writes++;
}
@end
int main(void) {
    @autoreleasepool {
        QTBridgeClient *c = [QTBridgeClient new];
        NSCAssert([QTTextClientBridge insertText:@"（" client:c options:QTEditingOptionPairSymbols replacingMarked:NO], @"Pair applied");
        NSCAssert([c.text isEqualToString:@"（）"] && c.selection.location == 1, @"Pair caret inside through IMK replace API");
        NSCAssert([QTTextClientBridge insertText:@"）" client:c options:QTEditingOptionPairSymbols replacingMarked:NO], @"Skip existing closer");
        NSCAssert([c.text isEqualToString:@"（）"] && c.selection.location == 2, @"Skip moves caret without new text");
        c.selection = NSMakeRange(1, 0);
        NSCAssert([QTTextClientBridge deleteBackwardInClient:c options:QTEditingOptionPairSymbols] && !c.text.length, @"Pair deletion exact range");
        c.text = [@"中文Obsiadian" mutableCopy]; c.mark = NSMakeRange(2, 9); c.selection = NSMakeRange(11,0);
        NSCAssert([QTTextClientBridge insertText:@"Obsidian" client:c options:QTEditingOptionSpaceChineseEnglish replacingMarked:YES], @"Commit replaces existing mark once");
        NSCAssert([c.text isEqualToString:@"中文 Obsidian"] && c.selection.location == c.text.length, @"Marked spelling not duplicated");
        c.text = [@"3。" mutableCopy]; c.selection = NSMakeRange(2,0);
        NSCAssert([QTTextClientBridge insertText:@"14" client:c options:QTEditingOptionASCIIBetweenDigits replacingMarked:NO], @"Numeric punctuation edit");
        NSCAssert([c.text isEqualToString:@"3.14"], @"Replaces only local punctuation");
        c.text = [@"中文" mutableCopy]; c.selection = NSMakeRange(2,0);
        NSUInteger modeWrites = c.writes;
        NSCAssert([QTTextClientBridge insertText:@"3" client:c options:QTEditingOptionFullWidth | QTEditingOptionSpaceChineseNumber replacingMarked:NO], @"Full-width digit and spacing edit");
        NSCAssert([c.text isEqualToString:@"中文 ３"] && c.writes == modeWrites + 1, @"Correct width is committed once");
        c.text = [@"" mutableCopy]; c.selection = NSMakeRange(0,0);
        QTEditingOptions chinesePairs = QTEditingOptionPairSymbols | QTEditingOptionChinesePunctuation;
        NSCAssert([QTTextClientBridge insertText:@"\"" client:c options:chinesePairs replacingMarked:NO] && [c.text isEqualToString:@"“”"] && c.selection.location == 1, @"Chinese raw quote creates pair and inner caret");
        NSCAssert([QTTextClientBridge insertText:@"\"" client:c options:chinesePairs replacingMarked:NO] && [c.text isEqualToString:@"“”"] && c.selection.location == 2, @"Next raw quote skips existing Chinese closer");
        c.selection = NSMakeRange(1,0);
        NSCAssert([QTTextClientBridge deleteBackwardInClient:c options:chinesePairs] && !c.text.length, @"Chinese pair deletes together");
        c.text = [@"1. 项目" mutableCopy]; c.selection = NSMakeRange(c.text.length,0);
        NSCAssert([QTTextClientBridge insertText:@"\n" client:c options:QTEditingOptionContinueList replacingMarked:NO], @"List continues");
        NSCAssert([c.text isEqualToString:@"1. 项目\n2. "], @"List result");
        c.text = [@"甲复盘乙" mutableCopy]; c.selection = NSMakeRange(1,2);
        NSCAssert([QTTextClientBridge convertSelectionInClient:c traditional:YES] && [c.text isEqualToString:@"甲復盤乙"], @"Selected conversion only");
        c.denyReads = YES; NSUInteger writes = c.writes;
        NSCAssert(![QTTextClientBridge insertText:@"(" client:c options:QTEditingOptionPairSymbols replacingMarked:NO] && c.writes == writes,
            @"Unsupported host causes no write and ordinary input can continue");
        puts("PASS: verified bounded client replacements, pair cursor/delete/skip, marked commit spacing, numbers/list, selected conversion, unsupported host fallback");
    }
    return 0;
}
