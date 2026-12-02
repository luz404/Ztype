#import <Cocoa/Cocoa.h>

NS_ASSUME_NONNULL_BEGIN

// 控制器给候选里的注释段打这个标签（#27）：值 @"gloss" 是英文释义，@"tool" 是 v 开头本地工具注释，
// @"wechat" 是微信表情预览后面的「微信」标记（#42）。
// 面板据此统一定注释字号（候选字号 − 4，最小 10），英文释义再按宽度截断。
// 定义在头文件里：控制器测试用模拟面板、不链接 QTCandidatePanel.m。
static NSAttributedStringKey const QTCandidateAnnotationAttribute = @"QuietTypeCandidateAnnotation";
// #44：纠错候选整段挂这个属性，值是这个候选被高亮时拼音行要显示的 NSAttributedString。
// 没挂的候选被高亮时，拼音行显示 showCandidates: 传进来的 preedit。
static NSAttributedStringKey const QTCandidatePinyinAttribute = @"QuietTypeCandidatePinyin";
// #44：拼音行里的纠错标签，只打语义，颜色和线由面板定：
// @"wrong" = 多打 / 打错的字母（红色 + 删除线），@"missing" = 漏打、补出来的字母（红色 + 下划线）。
static NSAttributedStringKey const QTPinyinMarkAttribute = @"QuietTypePinyinMark";
// 候选整段挂这个属性时，旁白和鼠标停住的提示读它，不读显示出来的字（#42：「😊 微信」读「微笑，微信表情」）。
static NSAttributedStringKey const QTCandidateSpokenAttribute = @"QuietTypeCandidateSpoken";

// #42（11-05 用户定）：微信里的表情代码候选（上屏「[微笑]」）在候选框里画对应的系统 Emoji 当预览，
// 后面隔两个空格跟一个注释段「微信」（QTCandidateAnnotationAttribute = @"wechat"，面板按英文释义的
// 字号和颜色画：候选字号 − 4、secondaryLabelColor，高亮时白 85%）。微信的表情图片不随包。
// attributes 加在整段上（控制器放序号和上屏文字）。放在头文件里：控制器、截图、测试共用同一个样子。
static inline NSMutableAttributedString *QTWeChatEmojiLabel(NSString *preview, NSString *code, NSDictionary *attributes) {
    NSString *name = code.length > 2 && [code hasPrefix:@"["] && [code hasSuffix:@"]"] ? [code substringWithRange:NSMakeRange(1, code.length - 2)] : code;
    NSMutableAttributedString *label = [[NSMutableAttributedString alloc] initWithString:preview attributes:attributes];
    NSMutableDictionary *mark = [attributes mutableCopy];
    mark[QTCandidateAnnotationAttribute] = @"wechat";
    mark[NSForegroundColorAttributeName] = NSColor.secondaryLabelColor;
    [label appendAttributedString:[[NSAttributedString alloc] initWithString:@"  微信" attributes:mark]];
    [label addAttribute:QTCandidateSpokenAttribute value:[name stringByAppendingString:@"，微信表情"] range:NSMakeRange(0, label.length)];
    return label;
}

typedef NS_ENUM(NSInteger, QTPanelDirection) {
    QTPanelDirectionLeft,
    QTPanelDirectionRight,
    QTPanelDirectionUp,
    QTPanelDirectionDown
};

typedef NS_ENUM(NSInteger, QTPanelMove) {
    QTPanelMoveDone,
    // The move leaves the displayed candidates; the controller scrolls.
    QTPanelMoveBeforeStart,
    QTPanelMovePastEnd
};

// WeChat-style candidate UI: a single compact row, or a grid of rows (first row
// keeps the leading candidates, later rows snap to fixed-width cells). Keyboard
// input stays with the IMK controller, which drives highlight via moveHighlight:.
@interface QTCandidatePanel : NSObject
@property(nonatomic) CGFloat candidateFontSize;
@property(nonatomic, copy) NSString *theme;
// Set before showCandidates:; the grid shows up to `gridRows` rows.
@property(nonatomic) BOOL gridMode;
// #43 v 模式：数字键是继续输入，候选不画 1～9 编号；编号的位置照留，字不跳（#19）。
@property(nonatomic) BOOL hidesNumbers;
// #65 联想态：不画高亮块（按 Tab 进入选择前，数字、空格、回车都不选联想词），拼音行显示传进来的提示。
@property(nonatomic) BOOL hidesHighlight;
// #27 G8：为真时面板水平以锚点中线居中（App 不给光标位置时的兜底），否则左边对齐锚点。
@property(nonatomic) BOOL centersOnAnchor;
@property(nonatomic, readonly) NSInteger highlightedIndex;
// Number of leading candidates that fit after the last layout.
@property(nonatomic, readonly) NSUInteger visibleCount;
// Number of candidates in the first grid row (or visibleCount when compact).
@property(nonatomic, readonly) NSUInteger firstRowCount;
@property(nonatomic, copy, nullable) void (^ruleHandler)(NSUInteger index, NSString *action);
@property(nonatomic, copy, nullable) void (^selectionHandler)(NSUInteger index);
@property(nonatomic, copy, nullable) void (^pageHandler)(NSInteger delta);
@property(nonatomic, copy, nullable) void (^gridHandler)(BOOL grid);
- (void)showCandidates:(NSArray<NSAttributedString *> *)candidates
      highlightedIndex:(NSInteger)highlighted
               preedit:(NSString *)preedit
            anchorRect:(NSRect)anchor
                  page:(NSInteger)page
           hasNextPage:(BOOL)hasNext;
- (void)setHighlightedIndex:(NSInteger)index;
- (QTPanelMove)moveHighlight:(QTPanelDirection)direction;
// Indices that number keys 1–9 select: the highlighted row.
- (NSArray<NSNumber *> *)numberedIndices;
- (void)hide;
@end

NS_ASSUME_NONNULL_END
