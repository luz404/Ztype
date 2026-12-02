// 本地语音输入：按键判断、词库纠错、和输入控制器的衔接（假识别器，不开麦克风）。
#define main QTUnusedControllerMain
#import "../src/QTPinyinReading.h"
#import "controller_test.m"
#undef main

@interface QTFakeRecognizer : NSObject <QTVoiceRecognizing>
@property(nonatomic, copy, nullable) void (^onPartial)(NSString *done, NSString *pending);
@property(nonatomic, copy, nullable) void (^onLevel)(float level);
@property(nonatomic, copy, nullable) void (^onPreparing)(void);
@property(nonatomic) NSUInteger starts, stops, cancels;
@property(nonatomic, copy) void (^completion)(NSString *, NSString *);
@end
@implementation QTFakeRecognizer
- (BOOL)startWithVocabulary:(NSArray<NSString *> *)vocabulary dictation:(BOOL)dictation
                 completion:(void (^)(NSString *, NSString *))completion { ++_starts; _completion = completion; return YES; }
- (void)stop { ++_stops; }
- (void)cancel { ++_cancels; _completion = nil; }
@end

static NSEvent *QTFlags(unsigned short keyCode, NSEventModifierFlags flags) {
    return [NSEvent keyEventWithType:NSEventTypeFlagsChanged location:NSZeroPoint modifierFlags:flags timestamp:0
        windowNumber:0 context:nil characters:@"" charactersIgnoringModifiers:@"" isARepeat:NO keyCode:keyCode];
}
static void QTSpin(NSTimeInterval seconds) { [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:seconds]]; }

int main(int argc, const char **argv) { @autoreleasepool {
    QTPinyinReadingSetTablePath([[@(__FILE__) stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"../Resources/Pinyin/phrase_readings.txt"]); // #56
    // 1. 按键状态机
    QTVoiceKeyTracker *tracker = [QTVoiceKeyTracker new];
    NSCAssert([tracker flagsChangedWithKeyCode:kVK_Function flags:NSEventModifierFlagFunction] == QTVoiceKeyActionPress, @"Fn down");
    NSCAssert([tracker flagsChangedWithKeyCode:kVK_Function flags:0] == QTVoiceKeyActionRelease, @"Fn up");
    [tracker flagsChangedWithKeyCode:kVK_Function flags:NSEventModifierFlagFunction];
    NSCAssert([tracker keyDown] == QTVoiceKeyActionCancel && !tracker.held, @"Fn + 方向键是组合键");
    NSCAssert([tracker flagsChangedWithKeyCode:kVK_Function flags:0] == QTVoiceKeyActionNone, @"组合键松开不算说话");
    NSCAssert([tracker flagsChangedWithKeyCode:kVK_Function flags:NSEventModifierFlagFunction | NSEventModifierFlagShift] == QTVoiceKeyActionNone, @"Shift+Fn 不是说话");
    [tracker flagsChangedWithKeyCode:kVK_Function flags:NSEventModifierFlagFunction];
    NSCAssert([tracker flagsChangedWithKeyCode:kVK_Command flags:NSEventModifierFlagFunction | NSEventModifierFlagCommand] == QTVoiceKeyActionCancel, @"按住 Fn 再按 ⌘ 放弃");
    tracker.hotkey = QTVoiceHotkeyRightOption; [tracker reset];
    NSCAssert([tracker flagsChangedWithKeyCode:kVK_Option flags:NSEventModifierFlagOption] == QTVoiceKeyActionNone, @"左 Option 不算");
    [tracker flagsChangedWithKeyCode:kVK_Option flags:0];
    NSCAssert([tracker flagsChangedWithKeyCode:kVK_RightOption flags:NSEventModifierFlagOption] == QTVoiceKeyActionPress, @"右 Option");
    NSCAssert([tracker flagsChangedWithKeyCode:kVK_RightOption flags:0] == QTVoiceKeyActionRelease, @"右 Option 松开");
    tracker.hotkey = QTVoiceHotkeyOff; [tracker reset];
    NSCAssert([tracker flagsChangedWithKeyCode:kVK_Function flags:NSEventModifierFlagFunction] == QTVoiceKeyActionNone, @"关闭后不响应");

    // 2. 词库纠错：同音、落在词边界上、本身不是完整词才换
    NSArray *lexicon = @[@"会议纪要", @"李晓雯", @"试试", @"公元", @"候选词", @"申根", @"他们的"];
    NSDictionary *cases = @{@"麻烦把会议既要整理一下": @"麻烦把会议纪要整理一下", @"张明远和李晓文是新同事": @"张明远和李晓雯是新同事",
        @"输入法的后选词排序": @"输入法的候选词排序", @"申请深根签证": @"申请申根签证",
        @"格式是对的": @"格式是对的", @"去公园玩": @"去公园玩", @"她们的书": @"她们的书", @"Mac 上的会议既要": @"Mac 上的会议纪要"};
    for (NSString *input in cases) {
        NSString *output = QTVoiceCorrectText(input, lexicon);
        NSCAssert([output isEqualToString:cases[input]], @"纠错 %@ → %@（应为 %@）", input, output, cases[input]);
    }
    NSCAssert([QTVoiceCorrectText(@"会议既要", @[]) isEqualToString:@"会议既要"], @"没有词库不改");

    // 2b. 口头禅整理：嗯呃去掉，句首单独的啊哈去掉，正常语气词保留
    NSDictionary *fillers = @{@"嗯，我觉得这个方案可以。": @"我觉得这个方案可以。", @"嗯嗯，好的": @"好的", @"啊，我忘了带钥匙": @"我忘了带钥匙",
        @"啊我想说的是明天开会": @"我想说的是明天开会", @"那个，明天几点开会？": @"明天几点开会？", @"哈啦，我们开始吧": @"我们开始吧",
        @"我想嗯明天去北京": @"我想明天去北京", @"呃，这个呃问题比较复杂": @"这个问题比较复杂", @"额，这个嘛，再说吧": @"这个嘛，再说吧",
        @"嗯，啊，那个，我们开始吧。": @"我们开始吧。",
        // 保留的
        @"好啊，那就这么定了": @"好啊，那就这么定了", @"我们走吧。": @"我们走吧。", @"对啦，就是这样": @"对啦，就是这样",
        @"你吃饭了吗？": @"你吃饭了吗？", @"这个额度不够": @"这个额度不够", @"哈哈哈，太好笑了": @"哈哈哈，太好笑了",
        @"他啊，是个好人": @"他啊，是个好人", @"那个人是谁": @"那个人是谁", @"你说呢？": @"你说呢？", @"天哪，好美啊！": @"天哪，好美啊！",
        @"呀，下雨了": @"呀，下雨了", @"这是真的呀": @"这是真的呀", @"哦，原来如此": @"哦，原来如此", @"嗯。": @"嗯。"};
    for (NSString *input in fillers) {
        NSString *output = QTVoiceCleanFillers(input);
        NSCAssert([output isEqualToString:fillers[input]], @"口头禅 %@ → %@（应为 %@）", input, output, fillers[input]);
    }

    // 2c. 大模型整理结果只接受小改动
    NSCAssert(QTVoiceAcceptRefinement(@"麻烦把会议既要整理一下", @"麻烦把会议纪要整理一下"), @"改一个同音字可以");
    NSCAssert(QTVoiceAcceptRefinement(@"嗯那个我们明天开会吧", @"我们明天开会吧"), @"去口头禅可以");
    NSCAssert(!QTVoiceAcceptRefinement(@"你吃饭了吗", @"我是语音输入助手，无法回答这个问题。"), @"回答问题不行");
    NSCAssert(!QTVoiceAcceptRefinement(@"今天天气不错", @"今日气候宜人"), @"改写不行");
    NSCAssert(!QTVoiceAcceptRefinement(@"今天天气不错", nil) && !QTVoiceAcceptRefinement(@"今天天气不错", @""), @"空的不行");

    // 3. 词库来源：自定义短语在前，学习记录按次数排
    NSString *choices = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSUUID UUID].UUIDString];
    [@"{\"version\":1,\"entries\":{\"a\":{\"text\":\"设计\",\"time\":5},\"b\":{\"text\":\"了\",\"count\":60},\"c\":{\"text\":\"复盘会议\",\"count\":4,\"time\":1}}}"
        writeToFile:choices atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    NSArray *words = QTVoiceLexicon(choices, @[@{@"code": @"zmy", @"text": @"张明远", @"priority": @0}], 10);
    NSCAssert([words isEqualToArray:(@[@"张明远", @"复盘会议", @"设计"])], @"词库顺序 %@", words);
    [NSFileManager.defaultManager removeItemAtPath:choices error:NULL];

    // 4. 接进输入控制器：长按 Fn 说话、松开上屏；短按、组合键不录音
    NSCAssert(argc == 3, @"shared-dir isolated-profile"); NSError *error;
    QTRimeEngine *engine = QTRimeEngine.sharedEngine;
    NSCAssert([engine startWithSharedDirectory:@(argv[1]) userDirectory:@(argv[2]) error:&error], @"%@", error);
    [QTGlossary setSharedGlossary:[[QTGlossary alloc] initWithEntries:@{}]];
    QTClient *client = [QTClient new];
    QTInputController *controller = [[QTInputController alloc] initWithServer:nil delegate:nil client:client];
    [controller activateServer:client];
    QTFakeRecognizer *fake = [QTFakeRecognizer new];
    QTVoiceInput *voice = QTVoiceInput.sharedInput;
    voice.recognizer = fake; voice.holdDelay = 0.05;
    NSCAssert(voice.canRecord && [QTPreferences.sharedPreferences.voiceHotkey isEqualToString:@"fn"], @"默认 Fn");

    [controller handleEvent:QTFlags(kVK_Function, NSEventModifierFlagFunction) client:client];
    [controller handleEvent:QTFlags(kVK_Function, 0) client:client];
    QTSpin(0.15);
    NSCAssert(fake.starts == 0, @"短按 Fn 不录音");

    [controller handleEvent:QTFlags(kVK_Function, NSEventModifierFlagFunction) client:client];
    sendKey(controller, client, @"", kVK_LeftArrow, NSEventModifierFlagFunction);
    QTSpin(0.15);
    NSCAssert(fake.starts == 0, @"Fn+方向键不录音");
    [controller handleEvent:QTFlags(kVK_Function, 0) client:client];

    // 打了一半拼音再长按 Fn：先把拼音原样上屏，再录音
    QTTestTypeText(controller, client, @"ni");
    client.committed = [@"" mutableCopy];
    [controller handleEvent:QTFlags(kVK_Function, NSEventModifierFlagFunction) client:client];
    QTSpin(0.15);
    NSCAssert(fake.starts == 1 && voice.recording, @"长按开始录音");
    NSCAssert(!client.marked.length, @"录音前结束组合：%@", client.marked);
    NSString *before = [client.committed copy];
    [controller handleEvent:QTFlags(kVK_Function, 0) client:client];
    NSCAssert(fake.stops == 1 && voice.busy && !voice.recording, @"松开停止录音");
    __block NSUInteger partialCalls = 0;
    NSCAssert(fake.onPartial && fake.onLevel, @"边说边出字、声波都接上了");
    fake.onLevel(0.6f); fake.onPartial(@"嗯，麻烦把", @"会议"); ++partialCalls;
    fake.completion(@"嗯，麻烦把会议既要整理一下。", nil);
    NSCAssert(!voice.busy, @"出结果后空闲");
    NSString *inserted = [client.committed substringFromIndex:before.length];
    NSCAssert([inserted isEqualToString:@"麻烦把会议既要整理一下。"], @"上屏前去掉口头禅（这个词库里没有会议纪要）：%@", inserted);

    // 按住时切走：放弃
    [controller handleEvent:QTFlags(kVK_Function, NSEventModifierFlagFunction) client:client];
    QTSpin(0.15);
    NSCAssert(fake.starts == 2, @"第二次录音");
    [controller deactivateServer:client];
    NSCAssert(fake.cancels >= 1 && !voice.busy, @"切走时放弃录音");
    [engine stop];
    printf("PASS: voice input key tracker, lexicon correction, filler cleanup, refinement guard, lexicon source, controller hold-to-talk with partial text + level (fake recognizer)\n");
}}
