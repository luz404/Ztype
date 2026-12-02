// #59 手写推理和 ONNX Runtime 1.32 逐池对分（golden 由 tools/neural-eval/make_golden.py 用 ORT 生成）。
// 用法：neural-model-test <lm_step.ort> <golden.tsv>
// golden 每行：上文 ids（含 BOS）\t 候选1 ids;候选2 ids;...\t ORT 分数,...
// 激活是按整批动态量化成 uint8 的，浮点上一点差别就会让某个值量化到相邻一格，所以和 ORT
// 不可能逐位一致（同一算法的 numpy 版本和 ORT 也差到 0.01 级）。合格线：
// 每个分数和 ORT 差 ≤ 0.1；每池最高分的候选和 ORT 一致（ORT 里并列差 < 0.1 的不算）；
// 门控用的分差（最高分 - 原首选分）和 ORT 差 ≤ 0.1；p50 差 ≤ 0.01（防系统性偏差）。
#include "../src/neural/QTNeuralModel.h"
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static double now_ms(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec * 1e3 + t.tv_nsec / 1e6; }
static int parse_ids(char *s, int32_t *out, int cap) {
    int n = 0; char *save = NULL;
    for (char *tok = strtok_r(s, " ", &save); tok && n < cap; tok = strtok_r(NULL, " ", &save)) out[n++] = atoi(tok);
    return n;
}
static int cmp_double(const void *a, const void *b) { double x = *(const double *)a, y = *(const double *)b; return x < y ? -1 : x > y; }

int main(int argc, char **argv) {
    if (argc != 3) { fprintf(stderr, "usage: neural-model-test model.ort golden.tsv\n"); return 2; }
    char error[256] = {0};
    double t0 = now_ms();
    QTNeuralModel *model = QTNeuralModelLoad(argv[1], 6, 4, 64, 256, 256, error, sizeof error);
    double load_ms = now_ms() - t0;
    if (!model) { fprintf(stderr, "FAIL: load %s\n", error); return 1; }
    // 缺文件 / 坏文件要失败而不是崩。
    char e2[256];
    if (QTNeuralModelLoad("/nonexistent/lm_step.ort", 6, 4, 64, 256, 256, e2, sizeof e2)) { fprintf(stderr, "FAIL: missing file loaded\n"); return 1; }
    if (QTNeuralModelLoad(argv[2], 6, 4, 64, 256, 256, e2, sizeof e2)) { fprintf(stderr, "FAIL: non-model file loaded\n"); return 1; }
    if (QTNeuralModelLoad(argv[1], 6, 4, 64, 512, 256, e2, sizeof e2)) { fprintf(stderr, "FAIL: wrong config loaded\n"); return 1; }

    FILE *f = fopen(argv[2], "r");
    if (!f) { fprintf(stderr, "FAIL: golden\n"); return 1; }
    static char line[1 << 16];
    int pools = 0, argmax_diff = 0; double max_diff = 0, max_margin_diff = 0;
    double *times = malloc(sizeof(double) * 4096); int nt = 0;
    double *diffs = malloc(sizeof(double) * 65536); int nd = 0;
    while (fgets(line, sizeof line, f)) {
        char *a = strtok(line, "\t"), *b = strtok(NULL, "\t"), *c = strtok(NULL, "\t\n");
        if (!a || !b || !c) continue;
        int32_t ctx[300]; int nctx = parse_ids(a, ctx, 300);
        int32_t cand_ids[16][64]; const int32_t *cands[16]; int lens[16], count = 0;
        char *save = NULL;
        for (char *tok = strtok_r(b, ";", &save); tok && count < 16; tok = strtok_r(NULL, ";", &save)) {
            lens[count] = parse_ids(tok, cand_ids[count], 64); cands[count] = cand_ids[count]; count++;
        }
        float want[16]; int nw = 0;
        for (char *tok = strtok_r(c, ",", &save); tok && nw < 16; tok = strtok_r(NULL, ",", &save)) want[nw++] = (float)atof(tok);
        if (nw != count) { fprintf(stderr, "FAIL: golden row\n"); return 1; }
        QTNeuralCache *cache = QTNeuralContextCreate(model, ctx, nctx);
        if (!cache) { fprintf(stderr, "FAIL: context\n"); return 1; }
        float got[16]; int nodes = 0;
        double s0 = now_ms();
        if (QTNeuralScore(model, cache, cands, lens, count, got, &nodes)) { fprintf(stderr, "FAIL: score\n"); return 1; }
        if (nt < 4096) times[nt++] = now_ms() - s0;
        int ga = 0, wa = 0;
        for (int i = 0; i < count; i++) {
            double d = fabs(got[i] - want[i]); if (d > max_diff) max_diff = d;
            if (nd < 65536) diffs[nd++] = d;
            if (got[i] > got[ga]) ga = i;
            if (want[i] > want[wa]) wa = i;
        }
        if (ga != wa && fabs(want[ga] - want[wa]) >= 0.1) argmax_diff++;
        double md = fabs((got[ga] - got[0]) - (want[wa] - want[0]));
        if (md > max_margin_diff) max_margin_diff = md;
        QTNeuralCacheFree(cache);
        pools++;
    }
    fclose(f);
    qsort(times, (size_t)nt, sizeof(double), cmp_double);
    qsort(diffs, (size_t)nd, sizeof(double), cmp_double);
    double p50_diff = nd ? diffs[nd / 2] : 1;
    printf("{\"pools\":%d,\"p50_abs_diff\":%.6f,\"max_abs_diff\":%.6f,\"max_margin_diff\":%.6f,\"argmax_disagree\":%d,\"load_ms\":%.1f,"
           "\"resident_mb\":%.1f,\"score_p50_ms\":%.3f,\"score_p95_ms\":%.3f,\"score_max_ms\":%.3f}\n",
           pools, p50_diff, max_diff, max_margin_diff, argmax_diff, load_ms, QTNeuralModelResidentBytes(model) / 1048576.0,
           nt ? times[nt / 2] : 0, nt ? times[(int)(nt * 0.95)] : 0, nt ? times[nt - 1] : 0);
    QTNeuralModelFree(model);
    if (pools < 50 || max_diff > 0.1 || max_margin_diff > 0.1 || p50_diff > 0.01 || argmax_diff) { fprintf(stderr, "FAIL: differs from ONNX Runtime\n"); return 1; }
    printf("neural model golden: PASS\n");
    return 0;
}
