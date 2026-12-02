#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// #56 汉字注音（多音字按词注）：先用多音字词表（Resources/Pinyin/phrase_readings.txt，
// tools/pinyin-readings/build.swift 生成）从左到右最长匹配查表，查不到的字退回系统
// CFStringTransform 逐字注音。例：银行 yin hang、重庆 chong qing、长大 zhang da。
// 只接受全是汉字的文字（基本区 + 扩展 A），其他字符或注不出音时返回 nil。
// 词表第一次注音时才加载（约 1 MB）；QTPinyinReadingPreload 可以先在后台加载。线程安全。

// 不带声调：小写，ü 写 v（略 lve），一个字一个音节。
FOUNDATION_EXPORT NSArray<NSString *> *_Nullable QTPinyinReadingSyllables(NSString *text);
// 带数字声调（yin2 hang2，轻声不带数字），其余同上。语音词库纠错用它匹配得更严。
FOUNDATION_EXPORT NSArray<NSString *> *_Nullable QTPinyinReadingTonedSyllables(NSString *text);

// 后台加载词表，不阻塞调用方。
FOUNDATION_EXPORT void QTPinyinReadingPreload(void);
// 测试和生成工具用：换词表文件；nil 表示不用词表、只用系统转写。下一次注音时生效。
FOUNDATION_EXPORT void QTPinyinReadingSetTablePath(NSString *_Nullable path);

NS_ASSUME_NONNULL_END
