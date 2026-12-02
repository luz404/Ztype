#define QT_NO_LEARNING_TEST_MAIN
#import "controller_learning_test.m"

@interface QTUndoClient : QTClient
@property BOOL denyReads;
@end
@implementation QTUndoClient
- (NSInteger)length { return self.committed.length + self.marked.length; }
- (NSRange)markedRange { return self.marked.length ? NSMakeRange(self.committed.length, self.marked.length) : NSMakeRange(NSNotFound, 0); }
- (NSAttributedString *)attributedSubstringFromRange:(NSRange)range { return self.denyReads ? nil : [super attributedSubstringFromRange:range]; }
- (void)insertText:(id)text replacementRange:(NSRange)range {
    if (range.location == NSNotFound) { [super insertText:text replacementRange:range]; return; }
    NSCAssert(NSMaxRange(range) <= self.committed.length, @"Explicit deletion range belongs to actual committed text");
    [self.committed replaceCharactersInRange:range withString:text]; self.marked = @""; self.inserts++;
}
@end
static NSDictionary *entries(QTRimeEngine *engine) {
    NSData *data = [NSData dataWithContentsOfFile:[engine.userDataDirectory stringByAppendingPathComponent:@"quiettype_choices.json"]];
    return data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL][@"entries"] : @{};
}
int main(int argc, const char **argv) { @autoreleasepool {
    NSCAssert(argc == 3, @"shared-dir isolated-profile"); NSError *error;
    QTRimeEngine *engine = QTRimeEngine.sharedEngine;
    NSCAssert([engine startWithSharedDirectory:@(argv[1]) userDirectory:@(argv[2]) error:&error], @"%@", error);
    QTUndoClient *client = [QTUndoClient new];
    QTInputController *controller = [[QTInputController alloc] initWithServer:nil delegate:nil client:client];
    [controller activateServer:client];
    [engine recordSelectedText:@"富潘" input:@"fupan"];
    NSDictionary *before = entries(engine);
    QTTestTypeText(controller, client, @"fupan"); NSCAssert(selectWord(controller, client, @"复盘", NO), @"Word selectable");
    // #66 起最近选择的键带切分（fupan|2,3），按文字找。
    NSCAssert([[[entries(engine) allValues] valueForKey:@"text"] containsObject:@"复盘"], @"Actual commit stores new preference %@", entries(engine));
    NSUInteger writes = client.inserts;
    NSCAssert(sendKey(controller, client, @"", kVK_Delete, 0), @"Verified immediate deletion handled once");
    NSCAssert([client.committed isEqualToString:@"复"] && client.inserts == writes + 1, @"Only last character deleted");
    NSCAssert([entries(engine) isEqual:before], @"Old preference and timestamp restored, not simply erased");
    QTTestTypeText(controller, client, @"pingyin"); NSCAssert(selectWord(controller, client, @"拼音", NO), @"Nasal word selectable");
    NSDictionary *after = entries(engine); client.denyReads = YES; writes = client.inserts;
    NSCAssert(!sendKey(controller, client, @"", kVK_Delete, 0) && client.inserts == writes, @"Unsupported reads leave deletion to host");
    NSCAssert([entries(engine) isEqual:after], @"Unverified host deletion does not restore JSON"); client.denyReads = NO;
    QTTestTypeText(controller, client, @"beijin"); NSCAssert(selectWord(controller, client, @"北京", NO), @"Correction selectable");
    // #92：窗口从 3 秒放宽到「下一次上屏之前、最多 1 小时」。超过 1 小时的凭证作废。
    [controller setValue:@(NSProcessInfo.processInfo.systemUptime - 3601) forKey:@"recentCommitTime"];
    after = entries(engine); writes = client.inserts;
    NSCAssert(!sendKey(controller, client, @"", kVK_Delete, 0) && client.inserts == writes && [entries(engine) isEqual:after], @"Expired token cannot perform host deletion or recency rollback");
    [controller deactivateServer:client]; [engine stop];
    puts("PASS: real controller immediate verified Backspace restores prior JSON and deletes only last grapheme once; unsupported host/expired (>1h) token fall through (mock IMK)");
    return 0;
} }
