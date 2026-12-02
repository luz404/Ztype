#define main QTUnusedBridgeTestsMain
#import "text_client_bridge_test.m"
#undef main

static NSUInteger checks;
static void check(BOOL valid, NSString *label) { if (!valid) { fprintf(stderr,"FAIL: %s\n",label.UTF8String); exit(1); } ++checks; }
@interface QTRollbackClient : QTBridgeClient
@property BOOL throwAfterWrite, throwOnRead, wrongCaret, ignoreWrite, denyLength, moveCaretOnRead;
@end
@implementation QTRollbackClient
- (BOOL)respondsToSelector:(SEL)selector { if (_denyLength && selector == @selector(length)) return NO; return [super respondsToSelector:selector]; }
- (NSAttributedString *)attributedSubstringFromRange:(NSRange)range {
    if (_throwOnRead) @throw [NSException exceptionWithName:@"MockRead" reason:@"fixture" userInfo:nil];
    NSAttributedString *value = [super attributedSubstringFromRange:range];
    if (_moveCaretOnRead) { self.selection = NSMakeRange(0,0); _moveCaretOnRead = NO; }
    return value;
}
- (void)insertText:(id)text replacementRange:(NSRange)range {
    if (_ignoreWrite) { self.writes++; return; }
    NSRange before = self.selection; [super insertText:text replacementRange:range];
    if (_wrongCaret) self.selection = before;
    if (_throwAfterWrite) @throw [NSException exceptionWithName:@"MockWrite" reason:@"after mutation" userInfo:nil];
}
@end
@interface QTWrongActualRangeClient : QTRollbackClient
@end
@implementation QTWrongActualRangeClient
- (NSString *)stringFromRange:(NSRange)range actualRange:(NSRangePointer)actual {
    if (actual) *actual = NSMakeRange(0,0);
    return [super attributedSubstringFromRange:range].string;
}
@end
static QTRollbackClient *client(NSString *before, NSString *commit, NSString *after) {
    QTRollbackClient *c = [QTRollbackClient new];
    c.text = [[before stringByAppendingString:[commit stringByAppendingString:after]] mutableCopy];
    c.selection = NSMakeRange(before.length + commit.length,0); return c;
}
static QTTextCommitToken *capture(QTRollbackClient *c, NSString *text) {
    QTTextCommitToken *token = [QTTextClientBridge captureCommitForText:text client:c];
    check(token != nil, @"valid fixture captured"); check(c.writes == 0, @"capture never writes"); return token;
}
static void reject(QTTextCommitToken *token, QTRollbackClient *c, NSString *label) {
    BOOL confirmed = YES; NSUInteger writes = c.writes;
    check(![QTTextClientBridge deleteBackwardForCommit:token client:c confirmed:&confirmed] && !confirmed && c.writes == writes,label);
}
int main(void) { @autoreleasepool {
    QTRollbackClient *c = client(@"甲", @"复盘", @"乙"); QTTextCommitToken *token = capture(c,@"复盘"); BOOL confirmed = NO;
    check([QTTextClientBridge deleteBackwardForCommit:token client:c confirmed:&confirmed] && confirmed &&
        [c.text isEqualToString:@"甲复乙"] && c.selection.location == 2 && c.writes == 1,@"multi-character commit loses only final grapheme once");
    reject(token,c,@"token cannot delete again after the caret moves");
    NSMutableString *mutableCommit = [@"复盘" mutableCopy]; c=client(@"甲",mutableCommit,@"乙"); token=capture(c,mutableCommit);
    [mutableCommit setString:@"其他"];
    check([QTTextClientBridge deleteBackwardForCommit:token client:c confirmed:&confirmed] && confirmed && [c.text isEqualToString:@"甲复乙"],@"token owns immutable copies of commit evidence");
    for (NSString *last in @[@"𠀀", @"😀", @"👩🏽‍💻", @"e\u0301", @"🇨🇳", @"\r\n"]) {
        NSString *text = [@"前字" stringByAppendingString:last]; c=client(@"甲",text,@"乙"); token=capture(c,text); confirmed=NO;
        BOOL attempted = [QTTextClientBridge deleteBackwardForCommit:token client:c confirmed:&confirmed];
        check(attempted && confirmed && [c.text isEqualToString:@"甲前字乙"] && c.writes==1,
            [NSString stringWithFormat:@"whole grapheme %@: attempted=%d confirmed=%d result=%@ writes=%lu",last,attempted,confirmed,c.text,(unsigned long)c.writes]);
    }
    c=client(@"甲",@"复盘",@"乙"); token=capture(c,@"复盘"); c.selection=NSMakeRange(2,0); reject(token,c,@"changed caret rejected");
    c.selection=NSMakeRange(3,1); reject(token,c,@"nonempty selection rejected");
    c.selection=NSMakeRange(3,0); c.mark=NSMakeRange(1,2); reject(token,c,@"new marked composition rejected");
    c.mark=NSMakeRange(NSNotFound,0); c.text=[@"甲复判乙" mutableCopy]; reject(token,c,@"changed commit text rejected");
    c.text=[@"丙复盘乙" mutableCopy]; reject(token,c,@"changed preceding context rejected");
    c.text=[@"甲复盘丙" mutableCopy]; reject(token,c,@"changed following context rejected");
    QTRollbackClient *sameTextOther = client(@"甲",@"复盘",@"乙"); reject(token,sameTextOther,@"different client identity rejected");
    reject(nil,c,@"nil token does not write");
    c=client(@"甲",@"复盘",@"乙"); c.denyReads=YES; check(![QTTextClientBridge captureCommitForText:@"复盘" client:c],@"unsupported exact range capture rejected");
    c.denyReads=NO; c.denyLength=YES; check(![QTTextClientBridge captureCommitForText:@"复盘" client:c],@"unknown document length rejected"); c.denyLength=NO;
    c.selection=NSMakeRange(3,1); check(![QTTextClientBridge captureCommitForText:@"复盘" client:c],@"capture with selection rejected"); c.selection=NSMakeRange(3,0);
    c.mark=NSMakeRange(1,2); check(![QTTextClientBridge captureCommitForText:@"复盘" client:c],@"capture with mark rejected"); c.mark=NSMakeRange(NSNotFound,0);
    check(![QTTextClientBridge captureCommitForText:@"错误" client:c] && ![QTTextClientBridge captureCommitForText:@"" client:c],@"wrong or empty complete text rejected");
    NSString *longText=[@"字" stringByPaddingToLength:129 withString:@"字" startingAtIndex:0]; c=client(@"",longText,@""); check(![QTTextClientBridge captureCommitForText:longText client:c],@"129 UTF16-unit commit rejected");
    c=client(@"e",@"\u0301",@""); check(![QTTextClientBridge captureCommitForText:@"\u0301" client:c],@"cannot delete fragment joined to preceding text");
    c=client(@"甲",@"复盘",@"\u0301乙"); check(![QTTextClientBridge captureCommitForText:@"复盘" client:c],@"cannot delete fragment joined to following combining mark");
    QTWrongActualRangeClient *wrong = [QTWrongActualRangeClient new]; wrong.text=[@"复盘" mutableCopy]; wrong.selection=NSMakeRange(2,0);
    check(![QTTextClientBridge captureCommitForText:@"复盘" client:wrong],@"stringFromRange wrong actualRange rejected despite matching string");
    c=client(@"甲",@"复盘",@"乙"); token=capture(c,@"复盘"); c.moveCaretOnRead=YES; reject(token,c,@"caret changed during validation rejected");
    c=client(@"甲",@"复盘",@"乙"); token=capture(c,@"复盘"); c.throwOnRead=YES; reject(token,c,@"pre-write exception permits ordinary fallback without mutation");
    c=client(@"甲",@"复盘",@"乙"); token=capture(c,@"复盘"); c.throwAfterWrite=YES; confirmed=YES;
    BOOL attempted=[QTTextClientBridge deleteBackwardForCommit:token client:c confirmed:&confirmed];
    if (!attempted) [c insertText:@"" replacementRange:NSMakeRange(1,1)];
    check(attempted && !confirmed && c.writes==1 && [c.text isEqualToString:@"甲复乙"],@"post-write exception consumes key without duplicate fallback or learning confirmation");
    for (NSUInteger behavior=0; behavior<2; ++behavior) {
        c=client(@"甲",@"复盘",@"乙"); token=capture(c,@"复盘"); c.wrongCaret=behavior==0; c.ignoreWrite=behavior==1; confirmed=YES;
        check([QTTextClientBridge deleteBackwardForCommit:token client:c confirmed:&confirmed] && !confirmed && c.writes==1,@"unverified host result consumes attempted write but does not confirm");
    }
    __weak QTRollbackClient *weakClient; QTTextCommitToken *orphan;
    @autoreleasepool { QTRollbackClient *temporary=client(@"",@"复盘",@""); weakClient=temporary; orphan=capture(temporary,@"复盘"); }
    check(!weakClient,@"token does not retain text client"); reject(orphan,client(@"",@"复盘",@""),@"released client token never applies to a replacement client");
    printf("commit rollback: %lu checks passed; mock transport only, no real host or user text\n",(unsigned long)checks); return 0;
} }
