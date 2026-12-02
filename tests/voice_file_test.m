// 真识别器（系统端侧模型）走一遍同样的流式流程：音频文件代替麦克风。需要 macOS 26+。
#import <Cocoa/Cocoa.h>
#import <objc/message.h>
int main(int argc, const char **argv) { @autoreleasepool {
    NSCAssert(argc == 3, @"audio expected-substring");
    Class type = NSClassFromString(@"QTVoiceRecognizer");
    NSCAssert(type, @"Swift 识别模块没链接进来");
    if (![[type valueForKey:@"isSupported"] boolValue]) { printf("SKIP: 系统低于 macOS 26\n"); return 0; }
    id recognizer = [type new];
    __block NSString *result, *failure; __block BOOL done = NO; __block NSUInteger partials = 0;
    NSDate *begin = NSDate.date; __block NSTimeInterval firstPartial = -1;
    [recognizer setValue:^(NSString *done, NSString *pending) { ++partials; if (firstPartial < 0 && (done.length || pending.length)) firstPartial = -begin.timeIntervalSinceNow;
        if (getenv("QT_VOICE_REALTIME")) printf("%.1fs 已定[%s] 未定[%s]\n", -begin.timeIntervalSinceNow, done.UTF8String, pending.UTF8String); } forKey:@"onPartial"];
    __block NSUInteger levels = 0;
    [recognizer setValue:^(float level) { ++levels; } forKey:@"onLevel"];
    BOOL (*start)(id, SEL, NSString *, void (^)(NSString *, NSString *)) = (void *)objc_msgSend;
    NSCAssert(start(recognizer, NSSelectorFromString(@"transcribeFile:completion:"), @(argv[1]), ^(NSString *text, NSString *error) {
        result = text; failure = error; done = YES;
    }), @"start");
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:60];
    while (!done && deadline.timeIntervalSinceNow > 0) [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
    NSCAssert(done, @"超时");
    NSCAssert(!failure && [result containsString:@(argv[2])], @"识别结果 %@ 错误 %@", result, failure);
    // 按真人语速喂（4 秒的句子）：说到一半就该出字，不能等说完。
    if (getenv("QT_VOICE_REALTIME")) NSCAssert(firstPartial >= 0 && firstPartial < 3.0, @"第一批字 %.1f 秒才出来", firstPartial);
    printf("PASS: on-device recognizer streamed file → %s (%lu partial updates)\n", result.UTF8String, (unsigned long)partials);
}}
