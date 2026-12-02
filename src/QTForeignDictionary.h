#import <Cocoa/Cocoa.h>

NS_ASSUME_NONNULL_BEGIN

// 一次性导入其他输入法的个人词库（只读对方的文件，不改动它们）。
// 读出来的词转成 Rime 文本词库，走 Ztype 已有的「导入词库」合并（合并前自动备份）。

FOUNDATION_EXPORT NSString *const QTForeignSourceWeType;   // 微信输入法
FOUNDATION_EXPORT NSString *const QTForeignSourceSogou;    // 搜狗输入法

@interface QTForeignWord : NSObject
@property(nonatomic, copy, readonly) NSString *text;
@property(nonatomic, copy, readonly) NSString *code;   // 拼音，音节用空格分开，ü 写作 v
@property(nonatomic, readonly) NSUInteger count;   // 对方记录里的次数：只用来挑词，不写进 Ztype 词库（#91）
- (instancetype)initWithText:(NSString *)text code:(NSString *)code count:(NSUInteger)count;
@end

@interface QTForeignDictionary : NSObject
// 本机装了哪些输入法（看 /Library/Input Methods 和 ~/Library/Input Methods）。
+ (NSArray<NSString *> *)installedSourcesWithInputMethodDirectories:(NSArray<NSString *> *)directories;
+ (NSArray<NSString *> *)installedSources;
+ (NSString *)displayNameForSource:(NSString *)source;
// 能不能直接读本机数据（不能的要用户先在对方设置里导出文件）。
+ (BOOL)canReadDirectly:(NSString *)source;

// 微信输入法：~/Library/Application Support/WeType 下的个人词库（LevelDB，值做了逐字节 +6 的混淆）。
+ (nullable NSArray<QTForeignWord *> *)wordsFromWeTypeDirectory:(NSString *)directory
                                                          error:(NSError * _Nullable * _Nullable)error;
// 同上，带进度（0…1，在调用的线程上回调）。可以在后台线程调用。
+ (nullable NSArray<QTForeignWord *> *)wordsFromWeTypeDirectory:(NSString *)directory
                                                       progress:(nullable void (^)(double fraction))progress
                                                          error:(NSError * _Nullable * _Nullable)error;
+ (NSString *)defaultWeTypeDirectory;
// 其他输入法导出的文本词库（搜狗 'ni'hao 你好、词<Tab>拼音<Tab>次数 等）。
// 没写拼音的按汉字自动注音。UTF-8 / UTF-16 / GB18030。
+ (nullable NSArray<QTForeignWord *> *)wordsFromTextData:(NSData *)data error:(NSError * _Nullable * _Nullable)error;
// 转成 Ztype「导入词库」用的三列文本：词、拼音、次数。次数一律写 1（#91：别的输入法的次数不当成在 Ztype 里选过的次数）。
+ (NSString *)rimeTSVForWords:(NSArray<QTForeignWord *> *)words;
@end

// 分批合并：在后台排序、切成小块，主线程上一批一批合并（第一批 1000 个词，之后按耗时调整到每批约 40 毫秒；批间让出主线程 0.05 秒），
// 第一批合并前整体备份一次。用户正在打拼音时等打完再继续。
@interface QTForeignImportJob : NSObject
- (instancetype)initWithWords:(NSArray<QTForeignWord *> *)words backupDirectory:(NSString *)backupDirectory;
@property(nonatomic) NSUInteger batchSize;
@property(nonatomic) NSTimeInterval pause;
@property(nonatomic, readonly) NSUInteger wordCount;
@property(nonatomic, copy, nullable, readonly) NSArray<QTForeignWord *> *words;
// 测试用：替换真正的合并（参数：这一批的文本、要不要先备份）。返回合并条数，-1 失败。
@property(nonatomic, copy, nullable) NSInteger (^merge)(NSString *tsv, BOOL backup, NSError * _Nullable * _Nullable error);
- (void)startWithProgress:(void (^)(NSUInteger merged, NSUInteger total))progress
               completion:(void (^)(NSUInteger merged, NSError * _Nullable error, BOOL cancelled))completion;
- (void)cancel;
@end

// 弹窗和执行导入（输入法进程里用）。提示和进度都在屏幕右上角的小窗里，不抢焦点、不挡打字。
@interface QTForeignImport : NSObject
// 引擎就绪后调用：本机装了还没问过的输入法就问一次（等 offerDelay 秒，默认 15）。状态存在 stateDirectory 里。
+ (void)offerImportIfNeededWithStateDirectory:(NSString *)stateDirectory backupDirectory:(NSString *)backupDirectory;
@property(class, nonatomic) NSTimeInterval offerDelay;
// 设置里的按钮：选来源再导入。
+ (void)runImportFlowWithBackupDirectory:(NSString *)backupDirectory window:(nullable NSWindow *)window;
@end

NS_ASSUME_NONNULL_END
