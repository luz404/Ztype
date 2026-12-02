// #59 本地神经重排：msime keystroke-reranker 的手写推理（纯 C + Accelerate，不带 ONNX Runtime）。
// 直接读上游原样的 lm_step.ort（flatbuffer），权重反量化成 float 常驻；数值做法照 ORT 的
// DynamicQuantizeMatMul（激活按整批动态量化成 uint8），分数和 ORT 只差浮点求和顺序。
// 线程：模型加载后只读，可以多线程同时打分；QTNeuralCache 归调用方，不要并发改同一个。
#ifndef QT_NEURAL_MODEL_H
#define QT_NEURAL_MODEL_H
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct QTNeuralModel QTNeuralModel;
typedef struct QTNeuralCache QTNeuralCache;

// ort_path：lm_step.ort；layers/heads/head_dim/width/max_positions 取自 model.json，和图对不上就失败。
// 失败返回 NULL，error 里写原因（英文短句，给日志用）。
QTNeuralModel *QTNeuralModelLoad(const char *ort_path, int layers, int heads, int head_dim, int width,
                                 int max_positions, char *error, size_t error_size);
void QTNeuralModelFree(QTNeuralModel *model);
// 常驻字节数（反量化后的权重 + 字表嵌入），给内存报告用。
size_t QTNeuralModelResidentBytes(const QTNeuralModel *model);
int QTNeuralModelVocabSize(const QTNeuralModel *model);

// 上文缓存：BOS + 上文的字 id（ids[0] 必须是 BOS），一次跑完。失败返回 NULL。
QTNeuralCache *QTNeuralContextCreate(const QTNeuralModel *model, const int32_t *ids, int count);
void QTNeuralCacheFree(QTNeuralCache *cache);
int QTNeuralCacheLength(const QTNeuralCache *cache);

// 每键打分：count 个候选（字 id 序列），在上文缓存之上建前缀树，只跑候选前缀（不含末字）。
// scores[b] = 候选 b 按字平均的对数概率。缓存不会被修改。成功返回 0。
// nodes_out（可空）：这次新跑的节点数，用来做限时统计。
int QTNeuralScore(const QTNeuralModel *model, const QTNeuralCache *cache,
                  const int32_t *const *candidates, const int *lengths, int count,
                  float *scores, int *nodes_out);

// #81 跨键前缀缓存：同一上文下，候选的每个前缀只跑一次（跨键、跨组合复用）。capacity = 最多存几个前缀节点，
// 满了整棵清空。分数和 QTNeuralScore 一样（只差动态量化的批次不同带来的舍入）。不加锁，调用方保证单线程。
typedef struct QTNeuralTrie QTNeuralTrie;
QTNeuralTrie *QTNeuralTrieCreate(const QTNeuralModel *model, const QTNeuralCache *context, int capacity);
void QTNeuralTrieFree(QTNeuralTrie *trie);
// 成功返回 0；fresh_out（可空）= 这次新跑的节点数。
int QTNeuralTrieScore(const QTNeuralModel *model, QTNeuralTrie *trie, const int32_t *const *candidates, const int *lengths,
                      int count, float *scores, int *fresh_out);
size_t QTNeuralTrieBytes(const QTNeuralTrie *trie, const QTNeuralModel *model);
void QTNeuralTrieStats(const QTNeuralTrie *trie, long *nodes, long *computed, long *reused, long *resets);

#ifdef __cplusplus
}
#endif
#endif
