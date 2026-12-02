#import "../src/QTOptionalServices.h"
#import "../src/QTPreferences.h"

static NSUInteger checks;
static void Check(BOOL condition, NSString *label) {
    if (!condition) { fprintf(stderr,"FAIL: %s\n",label.UTF8String); exit(1); }
    ++checks;
}
static NSData *JSON(id object) { return [NSJSONSerialization dataWithJSONObject:object options:0 error:NULL]; }
static void DrainMainQueue(void) {
    NSDate *until = [NSDate dateWithTimeIntervalSinceNow:0.025];
    while ([until timeIntervalSinceNow] > 0) [NSRunLoop.mainRunLoop runMode:NSDefaultRunLoopMode beforeDate:until];
}
@interface QTFakeCancellation : NSObject <QTOptionalCancellation>
@property(nonatomic) BOOL cancelled;
@end
@implementation QTFakeCancellation
- (void)cancel { self.cancelled = YES; }
@end
@interface QTFakeTransport : NSObject <QTAITransport>
@property(nonatomic) NSUInteger calls;
@property(nonatomic,strong) NSMutableArray<NSURLRequest *> *requests;
@property(nonatomic,strong) NSMutableArray<QTFakeCancellation *> *tokens;
@property(nonatomic,strong) NSMutableArray *callbacks;
@end
@implementation QTFakeTransport
- (instancetype)init { if ((self=[super init])) { _requests=[NSMutableArray array]; _tokens=[NSMutableArray array]; _callbacks=[NSMutableArray array]; } return self; }
- (id<QTOptionalCancellation>)sendRequest:(NSURLRequest *)request completion:(QTAITransportCompletion)completion {
    ++_calls; [_requests addObject:request]; [_callbacks addObject:[completion copy]];
    QTFakeCancellation *token=[QTFakeCancellation new]; [_tokens addObject:token]; return token;
}
@end
@interface QTSpyPreferences : QTPreferences
@property(nonatomic) NSUInteger keyReads;
@end
@implementation QTSpyPreferences
- (NSString *)APIKeyWithError:(NSError **)error { ++_keyReads; return @"fake-test-only"; }
@end

int main(void) { @autoreleasepool {
    NSError *error=nil;
    NSString *secret=@"fake-secret-not-a-real-key";
    NSString *text=@"复盘\n原文中的引号：\"你好\"；$USER 和反引号只是文本。";
    NSURLRequest *request=QTCreateAIRequest(@"https://api.example.test/v1/",@"example-model",secret,QTAIActionPolish,text,&error);
    Check(request != nil && !error,@"valid request");
    Check([request.URL.absoluteString isEqual:@"https://api.example.test/v1/chat/completions"],@"base URL join");
    Check([request.HTTPMethod isEqual:@"POST"] && request.timeoutInterval == 45,@"POST and bounded timeout");
    Check([[request valueForHTTPHeaderField:@"Authorization"] isEqual:[@"Bearer " stringByAppendingString:secret]],@"key only in authorization");
    NSDictionary *body=[NSJSONSerialization JSONObjectWithData:request.HTTPBody options:0 error:NULL];
    Check([body[@"model"] isEqual:@"example-model"] && [body[@"messages"] count]==2 && ![body[@"stream"] boolValue],@"minimal nonstream request");
    Check([body[@"messages"][1][@"content"] isEqual:text],@"original text JSON roundtrip");
    Check(![body.description containsString:secret],@"key absent from body");
    Check([QTCreateAIRequest(@"https://a.test",@"m",secret,QTAIActionTranslateEnglish,@"你好",NULL).URL.path isEqual:@"/v1/chat/completions"],@"root URL defaults v1");
    Check([QTCreateAIRequest(@"https://a.test/custom/chat/completions",@"m",secret,QTAIActionTranslateChinese,@"Hello",NULL).URL.path isEqual:@"/custom/chat/completions"],@"complete endpoint is not duplicated");
    for (NSString *url in @[@"http://localhost:1234/v1",@"http://127.0.0.1:1234/v1",@"http://[::1]:1234/v1"])
        Check(QTCreateAIRequest(url,@"m",secret,0,@"hi",NULL)!=nil,@"loopback HTTP allowed");
    for (NSString *url in @[@"http://api.example.test/v1",@"file:///tmp/x",@"https://u:p@a.test",@"https://a.test?token=x",@"https://a.test/#x",@"http://localhost.evil.test",@"",@"https://"])
        Check(!QTCreateAIRequest(url,@"m",secret,0,@"hi",&error) && error!=nil,@"unsafe/invalid endpoint rejected");
    for (NSString *key in @[@"",@"abc\r\nX-Token: leak",@"with space",@"密钥"])
        Check(!QTCreateAIRequest(@"https://a.test",@"m",key,0,@"hi",&error),@"invalid header key rejected");
    Check(!QTCreateAIRequest(@"https://a.test",@"",secret,0,@"hi",NULL),@"missing model rejected");
    Check(!QTCreateAIRequest(@"https://a.test",@"m",secret,0,@" \n ",NULL),@"empty input rejected");
    Check(!QTCreateAIRequest(@"https://a.test",@"m",secret,99,@"hi",NULL),@"unknown action rejected");
    NSString *longText=[@"x" stringByPaddingToLength:20001 withString:@"x" startingAtIndex:0];
    Check(!QTCreateAIRequest(@"https://a.test",@"m",secret,0,longText,NULL),@"input upper bound");
    NSDictionary *success=@{@"choices":@[@{@"message":@{@"content":@"retrospective"},@"finish_reason":@"stop"}]};
    Check([QTParseAIResponse(JSON(success),200,&error) isEqual:@"retrospective"] && !error,@"text response parsed");
    NSDictionary *parts=@{@"choices":@[@{@"message":@{@"content":@[@{@"type":@"text",@"text":@"one"},@{@"type":@"text",@"text":@"two"}]}}]};
    Check([QTParseAIResponse(JSON(parts),200,NULL) isEqual:@"one\ntwo"],@"compatible text blocks parsed");
    Check(!QTParseAIResponse(JSON(@{@"choices":@[@{@"message":@{@"content":@"partial"},@"finish_reason":@"length"}]}),200,&error),@"truncated response not silently accepted");
    for (id invalid in @[@{},@[],@{@"choices":@[]},@{@"choices":@[@1]},@{@"choices":@[@{@"message":NSNull.null}]},@{@"choices":@[@{@"message":@{@"content":NSNull.null}}]}])
        Check(!QTParseAIResponse(JSON(invalid),200,&error),@"malformed response handled");
    NSData *secretBody=[secret dataUsingEncoding:NSUTF8StringEncoding];
    Check(!QTParseAIResponse(secretBody,401,&error) && ![error.description containsString:secret],@"server errors never echo response body");
    Check(!QTParseAIResponse([NSMutableData dataWithLength:1024*1024+1],200,&error),@"response upper bound");

    QTFakeTransport *transport=[QTFakeTransport new];
    QTAIClient *client=[[QTAIClient alloc] initWithTransport:transport];
    NSString *directory=[NSTemporaryDirectory() stringByAppendingPathComponent:[@"quiettype-service-test-" stringByAppendingString:NSUUID.UUID.UUIDString]];
    QTSpyPreferences *prefs=[[QTSpyPreferences alloc] initWithDirectory:directory keychainAccount:@"unread-test-account" error:NULL];
    QTOptionalServices *ui=[[QTOptionalServices alloc] initWithPreferences:prefs transport:transport];
    Check(!ui.isWindowLoaded && prefs.keyReads==0 && transport.calls==0,@"constructing optional service is inert");
    Check(![NSFileManager.defaultManager fileExistsAtPath:directory],@"no data file created by service init");
    __block NSUInteger completions=0;
    __block NSString *lastResult=nil;
    void (^done)(NSString *,NSError *)=^(NSString *result,NSError *failure) { ++completions; lastResult=result; };
    Check(![client performAction:0 text:@"" baseURL:@"https://a.test" model:@"m" APIKey:secret completion:done error:NULL] && transport.calls==0,@"invalid explicit action never calls transport");
    Check([client performAction:0 text:@"你好" baseURL:@"https://a.test" model:@"m" APIKey:secret completion:done error:NULL] && transport.calls==1 && client.busy,@"one explicit action sends once");
    QTAITransportCompletion first=transport.callbacks[0];
    [client cancel]; Check(transport.tokens[0].cancelled && !client.busy,@"cancel propagates to transport");
    first(JSON(success),200,nil); DrainMainQueue(); Check(completions==0,@"late completion after cancel suppressed");
    [client performAction:0 text:@"第二次" baseURL:@"https://a.test" model:@"m" APIKey:secret completion:done error:NULL];
    QTAITransportCompletion second=transport.callbacks[1];
    [client performAction:1 text:@"第三次" baseURL:@"https://a.test" model:@"m" APIKey:secret completion:done error:NULL];
    Check(transport.tokens[1].cancelled && transport.calls==3,@"new request cancels former request");
    second(JSON(success),200,nil); DrainMainQueue(); Check(completions==0,@"superseded completion suppressed");
    QTAITransportCompletion third=transport.callbacks[2]; third(JSON(success),200,nil); DrainMainQueue();
    Check(completions==1 && [lastResult isEqual:@"retrospective"] && !client.busy,@"current completion delivered once");
    third(JSON(success),200,nil); DrainMainQueue(); Check(completions==1,@"duplicate transport completion suppressed");
    Check(prefs.keyReads==0,@"tests never access Keychain");
    printf("optional services: %lu checks passed; fake transport only, no network, no microphone, no permission prompts\n",(unsigned long)checks);
    return 0;
} }
