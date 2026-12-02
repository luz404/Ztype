// #81 整句多路解码（第一阶段）：librime 外的音节格 + 增量 beam。Original code, MIT.
// 词典直接 mmap librime 编好的 quiet_lexicon.table.bin（和 librime 共用页缓存，不复制 yaml），
// 词条文字用 librime 导出的 rime::StringTable 解；语法分调 librime-octagram 导出的 Octagram::Query。
// 分数和 librime 原生整句分同一尺度（词权重 = ln(词频) − ln(1e8)，加 octagram 语法分）。
// 只管全拼（含最后一段没打完的补全）；简拼、纠错、用户词库不进 beam。线程：一个解码器只在一个线程上用。
#ifndef QT_DECODER_H
#define QT_DECODER_H
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct QTDecoder QTDecoder;

typedef struct {
    const char *text;      // 整句
    const char *code;      // 音节（空格分隔，补全的末音节写补全后的）：学习用
    const char *preedit;   // 打的字母按音节切开（' 分隔，末段是打了的那几个字母）
    double g;              // 语法分（词权重 + octagram，含句尾项），和 librime Sentence.weight 同尺度
    int beam;              // beam 名次（1 起）
    int completion;        // 0 = 完整音节；1 = 末段没打完、补全出来的；2 = 末段已是完整音节、补成了更长的（ta → tai）
    int words;             // 词数
} QTDecoderItem;

typedef struct {
    double bmax, bmin, decay;  // beam 宽度：第 k 个音节边界处 max(bmin, bmax − decay·k)
    int single, multi;         // 每个单音节编码留几个字 / 多音节编码留几个词
    int topk;                  // 出池几条
    int compcap;               // 末音节补全每个起点最多几个词
    int compk;                 // 整串能切成完整音节时，补全路最多进池几条（切不成时补全路最多 topk 条）
} QTDecoderParams;

// 失败返回 NULL，error 里写原因。table_path：quiet_lexicon.table.bin；schema_path：带 grammar 段的方案 yaml。
QTDecoder *QTDecoderCreate(const char *table_path, const char *schema_path, char *error, size_t error_size);
void QTDecoderFree(QTDecoder *decoder);
void QTDecoderDefaults(QTDecoderParams *params);

// 解一串（只含 a-z）。和上一次的输入有公共前缀时只算新的部分（增量）。
// 返回池子条数（≥0）；-1 = 不是全拼（没有一条能覆盖整串的音节路）、参数不对。
// items 指向解码器自己的缓冲，下一次调用前有效。
// lib/nlib：另外要强制解码的文字（librime 的候选），lib_g 写它们在同一个音节格上的最好语法分（拼不出是 NaN）。
int QTDecoderRun(QTDecoder *decoder, const char *input, const QTDecoderParams *params,
                 const char *const *lib, int nlib, double *lib_g, const QTDecoderItem **items);

// 统计（给测试 / 内存报告）：缓存的编码数、语法查询次数。
void QTDecoderStats(const QTDecoder *decoder, long *cached_codes, long *queries);

#ifdef __cplusplus
}
#endif
#endif
