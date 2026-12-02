#import <Foundation/Foundation.h>
#import "../src/QTSelectionMemory.h"

static NSDictionary *SavedEntries(NSString *path) {
    return [NSJSONSerialization JSONObjectWithData:[NSData dataWithContentsOfFile:path] options:0 error:NULL][@"entries"];
}

static void TestSnapshots(NSString *directory) {
    NSString *path = [directory stringByAppendingPathComponent:@"snapshot-memory.json"];
    QTSelectionMemory *memory = [[QTSelectionMemory alloc] initWithPath:path];
    [memory recordText:@"微博" input:@"weibo"];
    [memory recordText:@"你" input:@"n"];
    NSDictionary *before = SavedEntries(path);
    QTSelectionMemorySnapshot *snapshot = [memory snapshot];
    [memory recordText:@"微波" input:@"wei'bo"];
    [memory recordText:@"驳" input:@"bo"];
    NSString *after = memory.revision;
    NSCAssert([memory restoreSnapshot:snapshot ifCurrentRevision:after], @"Restore the complete commit group");
    NSCAssert([SavedEntries(path) isEqual:before], @"Undo restores the prior choice and exact timestamp, removes only newly introduced preference");
    NSCAssert(![memory restoreSnapshot:snapshot ifCurrentRevision:after], @"Old expected revision cannot replay an undo");
    QTSelectionMemory *reopened = [[QTSelectionMemory alloc] initWithPath:path];
    NSCAssert([reopened.serializedChoices isEqual:memory.serializedChoices], @"Restored state persists across reopening");
    NSCAssert(![reopened restoreSnapshot:snapshot ifCurrentRevision:reopened.revision], @"Snapshots cannot be applied to another instance");

    snapshot = [memory snapshot]; [memory recordText:@"微薄" input:@"weibo"]; after = memory.revision;
    [memory recordText:@"怒" input:@"n"];
    NSDictionary *later = SavedEntries(path);
    NSCAssert(![memory restoreSnapshot:snapshot ifCurrentRevision:after] && [SavedEntries(path) isEqual:later], @"Intervening valid write preserves all later choices");
    snapshot = [memory snapshot]; [memory recordText:@"微波" input:@"weibo"]; after = memory.revision;
    [memory removeText:@"微波" input:@"weibo"];
    later = SavedEntries(path);
    NSCAssert(![memory restoreSnapshot:snapshot ifCurrentRevision:after] && [SavedEntries(path) isEqual:later], @"Explicit forget is not undone");

    NSMutableString *mutable = [@"可变" mutableCopy];
    [memory recordText:mutable input:@"kebian"]; [mutable appendString:@"污染"];
    NSCAssert([memory.serializedChoices containsString:@"kebian\t可变\n"] && ![memory.serializedChoices containsString:@"污染"], @"A caller's mutable text cannot alter saved state/checkpoints");

    NSMutableDictionary *full = [NSMutableDictionary dictionary];
    NSTimeInterval now = NSDate.date.timeIntervalSince1970;
    for (NSUInteger index = 0; index < 512; ++index) {
        NSString *key = [NSString stringWithFormat:@"test%c%c", (char)('a' + index / 26), (char)('a' + index % 26)];
        full[key] = @{@"text":@"旧词", @"time":@(now - 1000 - index)};
    }
    NSString *capacityPath = [directory stringByAppendingPathComponent:@"snapshot-capacity.json"];
    [[NSJSONSerialization dataWithJSONObject:@{@"version":@1,@"entries":full} options:0 error:NULL] writeToFile:capacityPath atomically:YES];
    QTSelectionMemory *capacity = [[QTSelectionMemory alloc] initWithPath:capacityPath];
    snapshot = [capacity snapshot]; [capacity recordText:@"新增" input:@"newentry"];
    NSCAssert(SavedEntries(capacityPath).count == 512, @"Bounded store evicts one old entry");
    NSCAssert([capacity restoreSnapshot:snapshot ifCurrentRevision:capacity.revision] && [SavedEntries(capacityPath) isEqual:full], @"Undo also restores capacity-evicted prior entries");

    NSString *failurePath = [directory stringByAppendingPathComponent:@"snapshot-write-failure.json"];
    QTSelectionMemory *failure = [[QTSelectionMemory alloc] initWithPath:failurePath];
    [failure recordText:@"正确" input:@"zhengque"]; snapshot = [failure snapshot];
    [failure recordText:@"错误" input:@"zhengque"]; after = failure.revision;
    NSString *current = failure.serializedChoices;
    [NSFileManager.defaultManager removeItemAtPath:failurePath error:NULL];
    [NSFileManager.defaultManager createDirectoryAtPath:failurePath withIntermediateDirectories:NO attributes:nil error:NULL];
    NSCAssert(![failure restoreSnapshot:snapshot ifCurrentRevision:after] && [failure.revision isEqual:after] &&
              [failure.serializedChoices isEqual:current], @"Failed atomic persistence leaves current memory untouched");
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        NSCAssert(argc == 2, @"Pass disposable directory");
        NSString *path = [@(argv[1]) stringByAppendingPathComponent:@"memory.json"];
        QTSelectionMemory *memory = [[QTSelectionMemory alloc] initWithPath:path];
        [memory recordText:@"韦伯" input:@"wei'bo"];
        [memory recordText:@"微博" input:@"weibo"];
        [memory recordText:@"你" input:@"n"];
        NSCAssert([memory.serializedChoices containsString:@"weibo\t微博\n"] &&
                  ![memory.serializedChoices containsString:@"韦伯"], @"Latest exact spelling choice replaces stale preference");
        NSString *before = memory.serializedChoices;
        [memory recordText:@"unsafe\nentry" input:@"abcd"];
        [memory recordText:@"文本" input:@"invalid123"];
        NSCAssert([before isEqualToString:memory.serializedChoices], @"Invalid serialized records ignored");
        memory = [[QTSelectionMemory alloc] initWithPath:path];
        NSCAssert([before isEqualToString:memory.serializedChoices], @"Choice survives reopening local storage");
        NSDictionary *attrs = [NSFileManager.defaultManager attributesOfItemAtPath:path error:NULL];
        NSCAssert([attrs[NSFilePosixPermissions] unsignedIntegerValue] == 0600, @"Only current user reads local preference file");
        NSDictionary *expired = @{@"entries": @{@"n": @{@"text": @"怒", @"time": @1}}};
        [[NSJSONSerialization dataWithJSONObject:expired options:0 error:NULL] writeToFile:path atomically:YES];
        memory = [[QTSelectionMemory alloc] initWithPath:path];
        NSCAssert(!memory.serializedChoices.length, @"Expired preference must not override frequency forever");
        [@"[1,2,3]" writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        memory = [[QTSelectionMemory alloc] initWithPath:path];
        NSCAssert(!memory.serializedChoices.length, @"Malformed shape fails open");
        // #48: consecutive picks of the same text are counted (third column only from 2 on);
        // a different pick restarts at 1; old files without a count read as 1.
        NSString *countPath = [@(argv[1]) stringByAppendingPathComponent:@"count-memory.json"];
        memory = [[QTSelectionMemory alloc] initWithPath:countPath];
        [memory recordText:@"仕" input:@"shi"];
        NSCAssert([memory.serializedChoices isEqualToString:@"shi\t仕\n"], @"One pick keeps the two-column record");
        [memory recordText:@"仕" input:@"shi"]; [memory recordText:@"仕" input:@"shi"];
        NSCAssert([memory.serializedChoices isEqualToString:@"shi\t仕\t3\n"], @"Repeated picks are counted");
        memory = [[QTSelectionMemory alloc] initWithPath:countPath];
        NSCAssert([memory.serializedChoices isEqualToString:@"shi\t仕\t3\n"], @"Count survives reopening");
        [memory recordText:@"是" input:@"shi"];
        NSCAssert([memory.serializedChoices isEqualToString:@"shi\t是\n"], @"A different pick restarts the count");
        NSNumber *recent = @(NSDate.date.timeIntervalSince1970 - 10);
        NSDictionary *legacy = @{@"version": @1, @"entries": @{@"ling": @{@"text": @"凌", @"time": recent},
                                                             @"lingshi": @{@"text": @"零食", @"time": recent, @"count": @2}}};
        [[NSJSONSerialization dataWithJSONObject:legacy options:0 error:NULL] writeToFile:countPath atomically:YES];
        memory = [[QTSelectionMemory alloc] initWithPath:countPath];
        NSCAssert([memory.serializedChoices isEqualToString:@"ling\t凌\nlingshi\t零食\t2\n"], @"Old records read as one pick");
        TestSnapshots(@(argv[1]));
        puts("PASS: exact-input memory, persistence, expiry, private mode, snapshot restoration, prior timestamps/capacity, intervening-write rejection and write-failure preservation");
    }
    return 0;
}
