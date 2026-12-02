#import "QTTextClientBridge.h"
#import <InputMethodKit/InputMethodKit.h>
#import <CoreFoundation/CoreFoundation.h>

@interface QTTextCommitToken : NSObject
@property(nonatomic, weak, readonly) id client;
@property(nonatomic, copy, readonly) NSString *text;
@property(nonatomic, copy, readonly) NSString *snapshot;
@property(nonatomic, readonly) NSRange selection;
@property(nonatomic, readonly) NSRange windowRange;
@property(nonatomic, readonly) NSRange deletionRange;
@property(nonatomic, readonly) NSUInteger documentLength;
- (instancetype)initWithClient:(id)client text:(NSString *)text snapshot:(NSString *)snapshot
    selection:(NSRange)selection windowRange:(NSRange)windowRange deletionRange:(NSRange)deletionRange documentLength:(NSUInteger)documentLength;
@end
@implementation QTTextCommitToken
- (instancetype)initWithClient:(id)client text:(NSString *)text snapshot:(NSString *)snapshot
    selection:(NSRange)selection windowRange:(NSRange)windowRange deletionRange:(NSRange)deletionRange documentLength:(NSUInteger)documentLength {
    if ((self = [super init])) {
        _client = client; _text = [text copy]; _snapshot = [snapshot copy];
        _selection = selection; _windowRange = windowRange; _deletionRange = deletionRange; _documentLength = documentLength;
    }
    return self;
}
@end

static BOOL QTCommitClientSupported(id client) {
    return client && [client respondsToSelector:@selector(selectedRange)] &&
        [client respondsToSelector:@selector(markedRange)] && [client respondsToSelector:@selector(length)] &&
        ([client respondsToSelector:@selector(stringFromRange:actualRange:)] ||
         [client respondsToSelector:@selector(attributedSubstringFromRange:)]) &&
        [client respondsToSelector:@selector(insertText:replacementRange:)];
}
static BOOL QTCommitClientUnmarked(id<IMKTextInput> client) { return [client markedRange].length == 0; }
static NSRange QTCommitGraphemeRange(NSString *text, NSUInteger index) {
    // NSString's composed-character API on macOS treats CR and LF separately,
    // while CRLF is one extended grapheme and must be removed together.
    if ([text characterAtIndex:index] == '\n' && index && [text characterAtIndex:index - 1] == '\r') return NSMakeRange(index - 1, 2);
    if ([text characterAtIndex:index] == '\r' && index + 1 < text.length && [text characterAtIndex:index + 1] == '\n') return NSMakeRange(index, 2);
    return [text rangeOfComposedCharacterSequenceAtIndex:index];
}

static NSString *QTRead(id<IMKTextInput, NSObject> client, NSRange range) {
    if (!range.length) return @"";
    if ([client respondsToSelector:@selector(stringFromRange:actualRange:)]) {
        NSRange actual = NSMakeRange(NSNotFound, 0);
        NSString *value = [client stringFromRange:range actualRange:&actual];
        return NSEqualRanges(actual, range) && value.length == range.length ? value : nil;
    }
    NSAttributedString *value = [client attributedSubstringFromRange:range];
    return value.length == range.length ? value.string : nil;
}

@implementation QTTextClientBridge
+ (BOOL)applyInClient:(id<IMKTextInput, NSObject>)client text:(NSString *)text options:(QTEditingOptions)options
               marked:(BOOL)marked action:(NSInteger)action traditional:(BOOL)traditional {
    if (!client || ![client respondsToSelector:@selector(selectedRange)] ||
        ![client respondsToSelector:@selector(attributedSubstringFromRange:)] ||
        ![client respondsToSelector:@selector(insertText:replacementRange:)]) return NO;
    BOOL attemptedWrite = NO;
    @try {
        NSRange selection = [client selectedRange], replacement = selection;
        if (marked) {
            if (![client respondsToSelector:@selector(markedRange)]) return NO;
            replacement = [client markedRange];
        }
        if (selection.location == NSNotFound || selection.length == NSNotFound ||
            replacement.location == NSNotFound || replacement.length > 4096 ||
            replacement.location > NSUIntegerMax - replacement.length) return NO;
        NSUInteger start = replacement.location > 128 ? replacement.location - 128 : 0;
        NSString *before = QTRead(client, NSMakeRange(start, replacement.location - start));
        NSString *selected = QTRead(client, replacement);
        if (!before || !selected) return NO;
        // Two UTF-16 units cover a supplementary scalar. At a document end,
        // shorten the request without presuming any unreturned text exists.
        NSString *after = QTRead(client, NSMakeRange(NSMaxRange(replacement), 2));
        if (!after) after = QTRead(client, NSMakeRange(NSMaxRange(replacement), 1));
        if (!after) after = @"";
        if (!after.length && (options & QTEditingOptionContinueList)) {
            // An empty-list deletion must know that the line really ends here.
            if (![client respondsToSelector:@selector(length)] || [client length] != (NSInteger)NSMaxRange(replacement))
                options &= ~QTEditingOptionContinueList;
        }
        QTEditingPlan *plan = action == 1 ? [QTEditingHelpers planForBackwardDeleteBefore:before selected:selected after:after options:options] :
            action == 2 ? [QTEditingHelpers planForSelectedChineseBefore:before selected:selected after:after traditional:traditional] :
            [QTEditingHelpers planForBefore:before selected:selected after:after insertion:text windowStartsAtDocumentStart:start == 0 options:options];
        if (!plan) return NO;
        NSString *snapshot = [[before stringByAppendingString:selected] stringByAppendingString:after];
        NSRange window = NSMakeRange(start, snapshot.length);
        if (!NSEqualRanges(selection, [client selectedRange]) || ![QTRead(client, window) isEqualToString:snapshot]) return NO;
        if (marked && !NSEqualRanges(replacement, [client markedRange])) return NO;
        NSRange absolute = NSMakeRange(start + plan.replacementRange.location, plan.replacementRange.length);
        attemptedWrite = YES;
        [client insertText:plan.text replacementRange:absolute];
        NSUInteger end = start + plan.replacementRange.location + plan.text.length;
        NSUInteger caret = start + plan.caretOffset;
        if (caret != end) {
            // IMK has no general selection setter. An explicit zero-length
            // insertion relocates the caret through its supported replace API.
            // Verify the replacement first; never operate on a stale document.
            NSString *expected = [snapshot stringByReplacingCharactersInRange:plan.replacementRange withString:plan.text];
            if ([QTRead(client, NSMakeRange(start, expected.length)) isEqualToString:expected])
                [client insertText:@"" replacementRange:NSMakeRange(caret, 0)];
        }
        return YES;
    } @catch (NSException *exception) { return attemptedWrite; }
}
+ (BOOL)insertText:(NSString *)text client:(id)client options:(QTEditingOptions)options replacingMarked:(BOOL)marked {
    if (!options || !text.length) return NO;
    return [self applyInClient:client text:text options:options marked:marked action:0 traditional:NO];
}
+ (BOOL)deleteBackwardInClient:(id)client options:(QTEditingOptions)options {
    if (!(options & QTEditingOptionPairSymbols)) return NO;
    return [self applyInClient:client text:@"" options:options marked:NO action:1 traditional:NO];
}
+ (BOOL)convertSelectionInClient:(id)client traditional:(BOOL)traditional {
    return [self applyInClient:client text:@"" options:0 marked:NO action:2 traditional:traditional];
}
+ (QTTextCommitToken *)captureCommitForText:(NSString *)text client:(id<IMKTextInput, NSObject>)client {
    if (![text isKindOfClass:NSString.class] || !text.length || text.length > 128 ||
        ![text dataUsingEncoding:NSUTF8StringEncoding allowLossyConversion:NO] || !QTCommitClientSupported(client)) return nil;
    @try {
        NSRange selection = [client selectedRange];
        NSInteger documentLength = [client length];
        if (selection.location == NSNotFound || selection.length || selection.location < text.length ||
            documentLength < 0 || selection.location > (NSUInteger)documentLength || !QTCommitClientUnmarked(client)) return nil;
        NSRange committed = NSMakeRange(selection.location - text.length, text.length);
        if (![QTRead(client, committed) isEqualToString:text]) return nil;
        NSUInteger start = committed.location > 32 ? committed.location - 32 : 0;
        NSUInteger end = selection.location + MIN((NSUInteger)documentLength - selection.location, (NSUInteger)32);
        NSRange window = NSMakeRange(start, end - start);
        NSString *snapshot = QTRead(client, window);
        if (!snapshot.length) return nil;
        // Avoid artificial surrogate halves introduced by the bounded window.
        if (start && CFStringIsSurrogateLowCharacter([snapshot characterAtIndex:0])) ++start;
        if (end < (NSUInteger)documentLength && CFStringIsSurrogateHighCharacter([snapshot characterAtIndex:snapshot.length - 1])) --end;
        window = NSMakeRange(start, end - start); snapshot = QTRead(client, window);
        if (!snapshot.length || ![snapshot dataUsingEncoding:NSUTF8StringEncoding allowLossyConversion:NO]) return nil;
        if (![[snapshot substringWithRange:NSMakeRange(committed.location - start, committed.length)] isEqualToString:text]) return nil;
        // Regional-indicator pairing depends on the parity of the preceding
        // run. If that run may start outside our bounded view, do not guess.
        if (start && snapshot.length >= 2 && CFStringIsSurrogateHighCharacter([snapshot characterAtIndex:0]) &&
            CFStringIsSurrogateLowCharacter([snapshot characterAtIndex:1])) {
            UTF32Char first = CFStringGetLongCharacterForSurrogatePair([snapshot characterAtIndex:0], [snapshot characterAtIndex:1]);
            if (first >= 0x1f1e6 && first <= 0x1f1ff) return nil;
        }
        NSUInteger caret = selection.location - start;
        NSRange last = QTCommitGraphemeRange(snapshot, caret - 1);
        NSRange committedLast = QTCommitGraphemeRange(text, text.length - 1);
        NSRange deletion = NSMakeRange(start + last.location, last.length);
        if (NSMaxRange(last) != caret || deletion.location < committed.location ||
            deletion.location != committed.location + committedLast.location || deletion.length != committedLast.length) return nil;
        if ([client length] != documentLength || !NSEqualRanges(selection, [client selectedRange]) || !QTCommitClientUnmarked(client) ||
            ![QTRead(client, window) isEqualToString:snapshot]) return nil;
        return [[QTTextCommitToken alloc] initWithClient:client text:text snapshot:snapshot
            selection:selection windowRange:window deletionRange:deletion documentLength:(NSUInteger)documentLength];
    } @catch (NSException *exception) { return nil; }
}
+ (BOOL)deleteBackwardForCommit:(QTTextCommitToken *)token client:(id<IMKTextInput, NSObject>)client confirmed:(BOOL *)confirmed {
    if (confirmed) *confirmed = NO;
    if (![token isKindOfClass:QTTextCommitToken.class] || token.client != client || !QTCommitClientSupported(client)) return NO;
    BOOL attemptedWrite = NO;
    @try {
        if ([client length] != (NSInteger)token.documentLength || !NSEqualRanges(token.selection, [client selectedRange]) || !QTCommitClientUnmarked(client) ||
            ![QTRead(client, token.windowRange) isEqualToString:token.snapshot]) return NO;
        // A host may change selection while serving a range read.
        if (!NSEqualRanges(token.selection, [client selectedRange]) || !QTCommitClientUnmarked(client)) return NO;
        NSRange relative = NSMakeRange(token.deletionRange.location - token.windowRange.location, token.deletionRange.length);
        NSString *expected = [token.snapshot stringByReplacingCharactersInRange:relative withString:@""];
        NSRange afterWindow = NSMakeRange(token.windowRange.location, expected.length);
        NSRange afterSelection = NSMakeRange(token.deletionRange.location, 0);
        attemptedWrite = YES;
        [client insertText:@"" replacementRange:token.deletionRange];
        BOOL matches = [client length] == (NSInteger)(token.documentLength - token.deletionRange.length) &&
            NSEqualRanges(afterSelection, [client selectedRange]) && QTCommitClientUnmarked(client) &&
            [QTRead(client, afterWindow) isEqualToString:expected];
        if (matches) matches = [client length] == (NSInteger)(token.documentLength - token.deletionRange.length) &&
            NSEqualRanges(afterSelection, [client selectedRange]) && QTCommitClientUnmarked(client);
        if (confirmed) *confirmed = matches;
        return YES;
    } @catch (NSException *exception) { return attemptedWrite; }
}
@end
