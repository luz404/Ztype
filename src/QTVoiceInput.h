#import <Cocoa/Cocoa.h>

NS_ASSUME_NONNULL_BEGIN

// 长按快捷键说话、松开上屏（本地语音输入）。识别用系统端侧模型，见 QTVoiceRecognizer.swift。

// 识别器（真实实现是 Swift 的 QTVoiceRecognizer；测试里换成假的）。
@protocol QTVoiceRecognizing <NSObject>
// 识别中的文字：(已确定的部分, 还会变的部分)。
@property(nonatomic, copy, nullable) void (^onPartial)(NSString *done, NSString *pending);
// 麦克风音量 0…1，给声波动画用（可不实现）。
@property(nonatomic, copy, nullable) void (^onLevel)(float level);
@property(nonatomic, copy, nullable) void (^onPreparing)(void);
- (BOOL)startWithVocabulary:(NSArray<NSString *> *)vocabulary dictation:(BOOL)dictation
                 completion:(void (^)(NSString * _Nullable text, NSString * _Nullable error))completion;
- (void)stop;
- (void)cancel;
@end

// 可选的快捷键（偏好里存字符串）。
FOUNDATION_EXPORT NSString *const QTVoiceHotkeyFn;
FOUNDATION_EXPORT NSString *const QTVoiceHotkeyRightOption;
FOUNDATION_EXPORT NSString *const QTVoiceHotkeyRightCommand;
FOUNDATION_EXPORT NSString *const QTVoiceHotkeyRightControl;
FOUNDATION_EXPORT NSString *const QTVoiceHotkeyOff;
FOUNDATION_EXPORT NSArray<NSString *> *QTVoiceHotkeys(void);

typedef NS_ENUM(NSInteger, QTVoiceKeyAction) {
    QTVoiceKeyActionNone = 0,
    QTVoiceKeyActionPress,    // 快捷键单独按下
    QTVoiceKeyActionRelease,  // 快捷键松开
    QTVoiceKeyActionCancel    // 按住期间又按了别的键：是组合键，不是说话
};

// 纯状态机：只看 flagsChanged / keyDown，判断按下、松开、组合键。
@interface QTVoiceKeyTracker : NSObject
@property(nonatomic, copy) NSString *hotkey;
@property(nonatomic, readonly) BOOL held;
- (QTVoiceKeyAction)flagsChangedWithKeyCode:(unsigned short)keyCode flags:(NSEventModifierFlags)flags;
- (QTVoiceKeyAction)keyDown;
- (void)reset;
@end

// 识别结果用词库纠正同音错字：拼音（不带声调）一样、字不一样的片段，换成词库里的词。
FOUNDATION_EXPORT NSString *QTVoiceCorrectText(NSString *text, NSArray<NSString *> *lexicon);
// 去掉口头禅：嗯、呃、唔，和句首单独的 啊/啦/额/哈/哈啦/那个；句末、句中的语气词（好啊、走吧、对啦）保留。
FOUNDATION_EXPORT NSString *QTVoiceCleanFillers(NSString *text);
// Apple Intelligence 的整理结果是否可用（只接受小改动）。
FOUNDATION_EXPORT BOOL QTVoiceAcceptRefinement(NSString *original, NSString * _Nullable refined);
// 从本地学习记录（quiettype_choices.json）和自定义短语里取词库，常用的在前。
FOUNDATION_EXPORT NSArray<NSString *> *QTVoiceLexicon(NSString * _Nullable choicesPath,
    NSArray<NSDictionary *> *customPhrases, NSUInteger limit);

// 输入控制器实现，给语音输入提供光标位置、上屏等。
@protocol QTVoiceInputHost <NSObject>
- (void)voiceInputWillStart;
- (NSRect)voiceInputAnchorRect;
- (void)voiceInputInsertText:(NSString *)text;
- (NSArray<NSString *> *)voiceInputLexicon;
@end

@interface QTVoiceInput : NSObject
@property(class, nonatomic, readonly) QTVoiceInput *sharedInput;
// 系统有没有端侧识别（macOS 26+，且 Swift 模块在）。
@property(class, nonatomic, readonly) BOOL available;
@property(nonatomic, strong, nullable) id<QTVoiceRecognizing> recognizer;
// 能不能用：系统支持，或测试里换上了假的识别器。
@property(nonatomic, readonly) BOOL canRecord;
@property(nonatomic) NSTimeInterval holdDelay;
// 系统有 Apple Intelligence 时上屏前做语义整理（默认开）。
@property(nonatomic) BOOL refineEnabled;   // 按住多久才开始录音，默认 0.2 秒
@property(nonatomic, readonly) BOOL recording;
@property(nonatomic, readonly) BOOL busy;        // 录音中或正在出结果
// 返回 YES 表示这个事件属于语音输入，别再当 Shift 等处理。
- (BOOL)handleFlagsChanged:(NSEvent *)event hotkey:(NSString *)hotkey host:(id<QTVoiceInputHost>)host;
- (void)handleKeyDown;
- (void)hostDidDeactivate:(id<QTVoiceInputHost>)host;
- (void)prepare;
@end

NS_ASSUME_NONNULL_END
