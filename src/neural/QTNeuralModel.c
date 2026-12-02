// #59 本地神经重排：msime keystroke-reranker（Apache-2.0）lm_step.ort 的手写推理。Original code, MIT.
// 图的结构（6 层 pre-LN Transformer，见 docs/技术评估/59-本地神经重排.md）：
//   x = deq(chars[node]) + chars_bias + deq(positions[pos])
//   每层：x += proj(attn(ln1(x)))；x += mlp2(gelu_tanh(mlp0(ln2(x))))；h = ln_f(x)
//   注意力看「上文缓存 + 本次新节点」，visible 之外是 -inf；alpha = 1/sqrt(head_dim)。
//   分数 = 平均_k ( h[step_k] · deq(chars[cand_k]) )（模型自归一化，缓存的 z 恒为 0）。
// 线性层是 ORT 的 DynamicQuantizeMatMul：激活整批按 [min(0,min), max(0,max)] 量化成 uint8
// （round half to even），权重 uint8 按张量量化；这里用 float 存 (q - zp) 再走 cblas_sgemm，
// 整数乘积在 float 里是精确的，只有累加顺序和 ORT 不同。
#include "QTNeuralModel.h"
// 旧 CBLAS 接口在 macOS 13.0 起就有（新接口要 13.3），只是标了弃用。
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
#include <Accelerate/Accelerate.h>
#include <fcntl.h>
#include <math.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#define QTN_MAX_LAYERS 16

typedef struct {
    float *w;      // [k × n]，存的是 (q - zero_point)
    float scale;   // 权重 scale
    const float *bias; // [n]（指向 model 自己的拷贝）
    int k, n;
} QTNLinear;

typedef struct {
    float *ln1_w, *ln1_b, *ln2_w, *ln2_b;
    QTNLinear qkv, proj, mlp0, mlp2;
} QTNLayer;

struct QTNeuralModel {
    int layers, heads, head_dim, width, max_positions, vocab, hidden;
    QTNLayer layer[QTN_MAX_LAYERS];
    float *lnf_w, *lnf_b, *chars_bias;
    uint8_t *chars; float chars_scale; int chars_zp;      // [vocab × width]
    uint8_t *positions; float pos_scale; int pos_zp;      // [max_positions × width]
    size_t resident;
    void *arena; size_t arena_used, arena_size;           // 所有 float 权重放一块
};

struct QTNeuralCache {
    int length;      // M：缓存里的节点数（含 BOS）
    float *k, *v;    // [layers][heads][M][head_dim]
    float *h;        // [M × width]，ln_f 之后
};

// ---------------------------------------------------------------- flatbuffer（只读、带越界检查）
typedef struct { const uint8_t *base; size_t size; } FB;

static int fb_u32(const FB *fb, size_t pos, uint32_t *out) {
    if (pos > fb->size || fb->size - pos < 4) return 0;
    memcpy(out, fb->base + pos, 4); return 1;
}
static int fb_u16(const FB *fb, size_t pos, uint16_t *out) {
    if (pos > fb->size || fb->size - pos < 2) return 0;
    memcpy(out, fb->base + pos, 2); return 1;
}
// 表 table 的第 slot 个字段（vtable 里的字节偏移 4 + 2*slot）的位置；没有返回 0。
static size_t fb_field(const FB *fb, size_t table, int slot) {
    uint32_t raw; if (!fb_u32(fb, table, &raw)) return 0;
    int64_t vt = (int64_t)table - (int32_t)raw;
    if (vt < 0 || (size_t)vt >= fb->size) return 0;
    uint16_t vsize, off;
    if (!fb_u16(fb, (size_t)vt, &vsize)) return 0;
    size_t entry = 4 + 2 * (size_t)slot;
    if (entry + 2 > vsize || !fb_u16(fb, (size_t)vt + entry, &off) || !off) return 0;
    return table + off;
}
// 引用字段（表 / 向量 / 字符串）指向的位置。
static size_t fb_deref(const FB *fb, size_t pos) {
    uint32_t off; if (!pos || !fb_u32(fb, pos, &off)) return 0;
    size_t target = pos + off;
    return target < fb->size ? target : 0;
}
static size_t fb_table(const FB *fb, size_t table, int slot) { return fb_deref(fb, fb_field(fb, table, slot)); }
// 向量：返回长度，*data 是第一个元素的位置。
static uint32_t fb_vector(const FB *fb, size_t table, int slot, size_t *data, size_t elem) {
    size_t v = fb_table(fb, table, slot);
    uint32_t n; if (!v || !fb_u32(fb, v, &n)) return 0;
    if ((uint64_t)n * elem > fb->size - v - 4) return 0;
    *data = v + 4; return n;
}
static size_t fb_vector_table(const FB *fb, size_t data, uint32_t index) { return fb_deref(fb, data + 4 * (size_t)index); }
// 字符串（不以 0 结尾）。
static const char *fb_string_at(const FB *fb, size_t pos, uint32_t *len) {
    size_t s = fb_deref(fb, pos);
    uint32_t n; if (!s || !fb_u32(fb, s, &n) || n > fb->size - s - 4) return NULL;
    *len = n; return (const char *)fb->base + s + 4;
}
static int fb_string_is(const FB *fb, size_t pos, const char *want) {
    uint32_t n; const char *s = fb_string_at(fb, pos, &n);
    return s && n == strlen(want) && !memcmp(s, want, n);
}

// ORT 格式的字段号（onnxruntime/core/flatbuffers/schema/ort.fbs）。
enum { SESSION_MODEL = 1, MODEL_GRAPH = 7, GRAPH_INITIALIZERS = 0, GRAPH_NODES = 2,
       TENSOR_NAME = 0, TENSOR_DIMS = 2, TENSOR_TYPE = 3, TENSOR_RAW = 4,
       NODE_OP_TYPE = 5, NODE_INPUTS = 8 };
enum { TYPE_FLOAT = 1, TYPE_UINT8 = 2 };

typedef struct {
    const FB *fb;
    size_t inits; uint32_t init_count;
    size_t nodes; uint32_t node_count;
} Graph;

typedef struct { const uint8_t *data; size_t bytes; int type; int64_t dims[4]; int rank; } Tensor;

static int find_tensor(const Graph *g, const char *name, Tensor *out) {
    for (uint32_t i = 0; i < g->init_count; i++) {
        size_t t = fb_vector_table(g->fb, g->inits, i);
        if (!t || !fb_string_is(g->fb, fb_field(g->fb, t, TENSOR_NAME), name)) continue;
        memset(out, 0, sizeof *out);
        size_t dims; uint32_t rank = fb_vector(g->fb, t, TENSOR_DIMS, &dims, 8);
        if (rank > 4) return 0;
        out->rank = (int)rank;
        for (uint32_t d = 0; d < rank; d++) memcpy(&out->dims[d], g->fb->base + dims + 8 * d, 8);
        size_t tp = fb_field(g->fb, t, TENSOR_TYPE);
        int32_t type = 0; if (tp) memcpy(&type, g->fb->base + tp, 4);
        out->type = type;
        size_t raw; uint32_t n = fb_vector(g->fb, t, TENSOR_RAW, &raw, 1);
        out->data = n ? g->fb->base + raw : NULL; out->bytes = n;
        return out->data != NULL;
    }
    return 0;
}
static int64_t tensor_elements(const Tensor *t) {
    int64_t n = 1; for (int d = 0; d < t->rank; d++) n *= t->dims[d];
    return n;
}

static int fail(char *error, size_t size, const char *format, ...) {
    if (error && size) { va_list args; va_start(args, format); vsnprintf(error, size, format, args); va_end(args); }
    return 0;
}

static float *arena_take(QTNeuralModel *m, size_t count) {
    size_t bytes = (count * sizeof(float) + 63) & ~(size_t)63;
    if (m->arena_used + bytes > m->arena_size) return NULL;
    float *p = (float *)((char *)m->arena + m->arena_used);
    m->arena_used += bytes; return p;
}
static float *copy_floats(QTNeuralModel *m, const Graph *g, const char *name, int64_t count, char *error, size_t size) {
    Tensor t;
    if (!find_tensor(g, name, &t) || t.type != TYPE_FLOAT || tensor_elements(&t) != count || t.bytes != (size_t)count * 4) {
        fail(error, size, "bad float tensor %s", name); return NULL;
    }
    float *p = arena_take(m, (size_t)count);
    if (!p) { fail(error, size, "arena full"); return NULL; }
    memcpy(p, t.data, (size_t)count * 4); return p;
}
static int scalar_quant(const Graph *g, const char *scale_name, const char *zp_name, float *scale, int *zp) {
    Tensor s, z;
    if (!find_tensor(g, scale_name, &s) || s.type != TYPE_FLOAT || s.bytes != 4) return 0;
    if (!find_tensor(g, zp_name, &z) || z.type != TYPE_UINT8 || z.bytes != 1) return 0;
    memcpy(scale, s.data, 4); *zp = z.data[0];
    return *scale > 0 && isfinite(*scale);
}

// 读一个 DynamicQuantizeMatMul 节点的权重。
static int load_linear(QTNeuralModel *m, const Graph *g, size_t node, QTNLinear *out, int k, int n,
                       char *error, size_t size) {
    size_t inputs; uint32_t count = fb_vector(g->fb, node, NODE_INPUTS, &inputs, 4);
    if (count != 5) return fail(error, size, "DynamicQuantizeMatMul needs 5 inputs");
    char names[5][160];
    for (int i = 0; i < 5; i++) {
        uint32_t len; const char *s = fb_string_at(g->fb, inputs + 4 * (size_t)i, &len);
        if (!s || len >= sizeof names[i]) return fail(error, size, "bad input name");
        memcpy(names[i], s, len); names[i][len] = 0;
    }
    Tensor w; int zp;
    if (!find_tensor(g, names[1], &w) || w.type != TYPE_UINT8 || w.rank != 2 || w.dims[0] != k || w.dims[1] != n ||
        w.bytes != (size_t)k * n) return fail(error, size, "bad weight %s", names[1]);
    if (!scalar_quant(g, names[2], names[3], &out->scale, &zp)) return fail(error, size, "bad quant %s", names[2]);
    out->w = arena_take(m, (size_t)k * n);
    if (!out->w) return fail(error, size, "arena full");
    for (size_t i = 0; i < (size_t)k * n; i++) out->w[i] = (float)((int)w.data[i] - zp);
    out->bias = copy_floats(m, g, names[4], n, error, size);
    out->k = k; out->n = n;
    return out->bias != NULL;
}

static int node_input_is(const Graph *g, size_t node, uint32_t index, const char *want) {
    size_t inputs; uint32_t count = fb_vector(g->fb, node, NODE_INPUTS, &inputs, 4);
    return index < count && fb_string_is(g->fb, inputs + 4 * (size_t)index, want);
}
static int node_input(const Graph *g, size_t node, uint32_t index, char *out, size_t size) {
    size_t inputs; uint32_t count = fb_vector(g->fb, node, NODE_INPUTS, &inputs, 4);
    uint32_t len; const char *s = index < count ? fb_string_at(g->fb, inputs + 4 * (size_t)index, &len) : NULL;
    if (!s || len >= size) return 0;
    memcpy(out, s, len); out[len] = 0; return 1;
}

static const char *const kAllowedOps[] = {
    "Mul", "Add", "Concat", "Unsqueeze", "Gather", "Reshape", "Transpose", "DynamicQuantizeMatMul",
    "LayerNormalization", "Shape", "Split", "Div", "Softmax", "MatMul", "Tanh", "FusedMatMul",
    "DequantizeLinear", "Cast", "ConstantOfShape", "ReduceSum", "Not", "Range", "Less", "Where", "Sub", NULL };

static int parse_model(QTNeuralModel *m, const FB *fb, char *error, size_t size) {
    uint32_t root;
    if (fb->size < 8 || !fb_u32(fb, 0, &root) || memcmp(fb->base + 4, "ORTM", 4)) return fail(error, size, "not an ORT model");
    size_t session = root, model = fb_table(fb, session, SESSION_MODEL), graph = model ? fb_table(fb, model, MODEL_GRAPH) : 0;
    if (!graph) return fail(error, size, "no graph");
    Graph g = { fb, 0, 0, 0, 0 };
    g.init_count = fb_vector(fb, graph, GRAPH_INITIALIZERS, &g.inits, 4);
    g.node_count = fb_vector(fb, graph, GRAPH_NODES, &g.nodes, 4);
    if (!g.init_count || !g.node_count) return fail(error, size, "empty graph");

    // 结构核对：只认这一种图（算子集合、每层 4 个量化线性层、每层 1 个注意力）。
    int dqmm = 0, fused = 0;
    for (uint32_t i = 0; i < g.node_count; i++) {
        size_t node = fb_vector_table(fb, g.nodes, i);
        uint32_t len; const char *op = node ? fb_string_at(fb, fb_field(fb, node, NODE_OP_TYPE), &len) : NULL;
        if (!op) return fail(error, size, "bad node");
        int known = 0;
        for (const char *const *a = kAllowedOps; *a; a++) if (strlen(*a) == len && !memcmp(*a, op, len)) { known = 1; break; }
        if (!known) return fail(error, size, "unexpected operator %.*s", (int)len, op);
        if (len == 21 && !memcmp(op, "DynamicQuantizeMatMul", 21)) dqmm++;
        if (len == 11 && !memcmp(op, "FusedMatMul", 11)) fused++;
    }
    if (dqmm != 4 * m->layers || fused != m->layers) return fail(error, size, "unexpected graph shape (%d/%d)", dqmm, fused);

    const int W = m->width, H = m->hidden;
    size_t floats = 0;
    floats += (size_t)m->layers * ((size_t)W * 3 * W + 3 * W + (size_t)W * W + W + (size_t)W * H + H + (size_t)H * W + W + 4 * W);
    floats += 3 * (size_t)W + 64 * 64;
    m->arena_size = floats * sizeof(float) + 4096 * 64;
    m->arena = malloc(m->arena_size);
    if (!m->arena) return fail(error, size, "out of memory");

    // 每个量化线性层按偏置名认层号和角色。
    for (uint32_t i = 0; i < g.node_count; i++) {
        size_t node = fb_vector_table(fb, g.nodes, i);
        if (!fb_string_is(fb, fb_field(fb, node, NODE_OP_TYPE), "DynamicQuantizeMatMul")) continue;
        char bias[160]; int layer = -1; char role[16] = {0};
        if (!node_input(&g, node, 4, bias, sizeof bias) || sscanf(bias, "model.blocks.%d.%15[^b]bias", &layer, role) != 2 ||
            layer < 0 || layer >= m->layers) return fail(error, size, "unexpected linear %s", bias);
        QTNLayer *L = &m->layer[layer];
        int ok = 0;
        if (!strcmp(role, "qkv.")) ok = load_linear(m, &g, node, &L->qkv, W, 3 * W, error, size);
        else if (!strcmp(role, "proj.")) ok = load_linear(m, &g, node, &L->proj, W, W, error, size);
        else if (!strcmp(role, "mlp.0.")) ok = load_linear(m, &g, node, &L->mlp0, W, H, error, size);
        else if (!strcmp(role, "mlp.2.")) ok = load_linear(m, &g, node, &L->mlp2, H, W, error, size);
        else return fail(error, size, "unexpected role %s", role);
        if (!ok) return 0;
    }
    char name[96];
    for (int l = 0; l < m->layers; l++) {
        QTNLayer *L = &m->layer[l];
        if (!L->qkv.w || !L->proj.w || !L->mlp0.w || !L->mlp2.w) return fail(error, size, "layer %d incomplete", l);
        snprintf(name, sizeof name, "model.blocks.%d.ln1.weight", l); if (!(L->ln1_w = copy_floats(m, &g, name, W, error, size))) return 0;
        snprintf(name, sizeof name, "model.blocks.%d.ln1.bias", l); if (!(L->ln1_b = copy_floats(m, &g, name, W, error, size))) return 0;
        snprintf(name, sizeof name, "model.blocks.%d.ln2.weight", l); if (!(L->ln2_w = copy_floats(m, &g, name, W, error, size))) return 0;
        snprintf(name, sizeof name, "model.blocks.%d.ln2.bias", l); if (!(L->ln2_b = copy_floats(m, &g, name, W, error, size))) return 0;
    }
    if (!(m->lnf_w = copy_floats(m, &g, "model.ln_f.weight", W, error, size))) return 0;
    if (!(m->lnf_b = copy_floats(m, &g, "model.ln_f.bias", W, error, size))) return 0;
    // 字嵌入之后加的那个向量：Add(/chars/Gather_output_0, <向量>)。
    for (uint32_t i = 0; i < g.node_count && !m->chars_bias; i++) {
        size_t node = fb_vector_table(fb, g.nodes, i);
        if (!fb_string_is(fb, fb_field(fb, node, NODE_OP_TYPE), "Add") || !node_input_is(&g, node, 0, "/chars/Gather_output_0")) continue;
        char vector[160];
        if (!node_input(&g, node, 1, vector, sizeof vector)) return fail(error, size, "bad chars add");
        if (!(m->chars_bias = copy_floats(m, &g, vector, W, error, size))) return 0;
    }
    if (!m->chars_bias) return fail(error, size, "no chars bias");

    Tensor chars, pos;
    if (!find_tensor(&g, "model.chars.weight_quantized", &chars) || chars.type != TYPE_UINT8 || chars.rank != 2 || chars.dims[1] != W)
        return fail(error, size, "bad chars table");
    if (!find_tensor(&g, "model.positions.weight_quantized", &pos) || pos.type != TYPE_UINT8 || pos.rank != 2 ||
        pos.dims[1] != W || pos.dims[0] < m->max_positions)
        return fail(error, size, "bad positions table");
    if (!scalar_quant(&g, "model.chars.weight_scale", "model.chars.weight_zero_point", &m->chars_scale, &m->chars_zp) ||
        !scalar_quant(&g, "model.positions.weight_scale", "model.positions.weight_zero_point", &m->pos_scale, &m->pos_zp))
        return fail(error, size, "bad embedding quant");
    m->vocab = (int)chars.dims[0];
    m->chars = malloc(chars.bytes); m->positions = malloc((size_t)m->max_positions * W);
    if (!m->chars || !m->positions) return fail(error, size, "out of memory");
    memcpy(m->chars, chars.data, chars.bytes);
    memcpy(m->positions, pos.data, (size_t)m->max_positions * W);
    m->resident = m->arena_used + chars.bytes + (size_t)m->max_positions * W;
    return 1;
}

QTNeuralModel *QTNeuralModelLoad(const char *path, int layers, int heads, int head_dim, int width,
                                 int max_positions, char *error, size_t error_size) {
    if (layers <= 0 || layers > QTN_MAX_LAYERS || heads <= 0 || head_dim <= 0 || heads * head_dim != width ||
        max_positions <= 0 || max_positions > 4096) { fail(error, error_size, "bad config"); return NULL; }
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) { fail(error, error_size, "missing model file"); return NULL; }
    struct stat st;
    if (fstat(fd, &st) || st.st_size < 64 || st.st_size > (off_t)256 * 1024 * 1024) {
        close(fd); fail(error, error_size, "bad model size"); return NULL;
    }
    void *map = mmap(NULL, (size_t)st.st_size, PROT_READ, MAP_PRIVATE, fd, 0);
    close(fd);
    if (map == MAP_FAILED) { fail(error, error_size, "mmap failed"); return NULL; }
    QTNeuralModel *m = calloc(1, sizeof *m);
    if (!m) { munmap(map, (size_t)st.st_size); return NULL; }
    m->layers = layers; m->heads = heads; m->head_dim = head_dim; m->width = width;
    m->max_positions = max_positions; m->hidden = 4 * width;
    FB fb = { map, (size_t)st.st_size };
    int ok = parse_model(m, &fb, error, error_size);
    munmap(map, (size_t)st.st_size);
    if (!ok) { QTNeuralModelFree(m); return NULL; }
    return m;
}

void QTNeuralModelFree(QTNeuralModel *m) {
    if (!m) return;
    free(m->arena); free(m->chars); free(m->positions); free(m);
}
size_t QTNeuralModelResidentBytes(const QTNeuralModel *m) { return m ? m->resident : 0; }
int QTNeuralModelVocabSize(const QTNeuralModel *m) { return m ? m->vocab : 0; }

// ---------------------------------------------------------------- 计算
static void layer_norm(const float *x, const float *w, const float *b, float *y, int rows, int n) {
    for (int r = 0; r < rows; r++) {
        const float *xr = x + (size_t)r * n; float *yr = y + (size_t)r * n;
        float mean = 0, sq = 0;
        for (int i = 0; i < n; i++) { mean += xr[i]; sq += xr[i] * xr[i]; }
        mean /= n;
        float denom = sqrtf(sq / n - mean * mean + 1e-5f);
        for (int i = 0; i < n; i++) yr[i] = (xr[i] - mean) / denom * w[i] + b[i];
    }
}

// y[rows × n] = DynamicQuantizeMatMul(x[rows × k])。q 是 rows × k 的临时区。
static void quant_linear(const QTNLinear *L, const float *x, float *q, float *y, int rows) {
    size_t total = (size_t)rows * L->k;
    float lo = 0, hi = 0;
    vDSP_minv(x, 1, &lo, total); vDSP_maxv(x, 1, &hi, total);
    if (lo > 0) lo = 0;
    if (hi < 0) hi = 0;
    float scale = hi == lo ? 1.0f : (hi - lo) / 255.0f;
    float zp_f = 0.0f - lo / scale;
    if (zp_f < 0) zp_f = 0;
    if (zp_f > 255) zp_f = 255;
    float zp = nearbyintf(zp_f);
    for (size_t i = 0; i < total; i++) {
        float v = nearbyintf(x[i] / scale) + zp;
        if (v < 0) v = 0;
        if (v > 255) v = 255;
        q[i] = v - zp;
    }
    cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasNoTrans, rows, L->n, L->k, 1.0f, q, L->k, L->w, L->n, 0.0f, y, L->n);
    float mult = scale * L->scale;
    for (int r = 0; r < rows; r++) {
        float *yr = y + (size_t)r * L->n;
        for (int i = 0; i < L->n; i++) yr[i] = yr[i] * mult + L->bias[i];
    }
}

// gelu_tanh 用 vForce 整段算（逐个 tanhf 是这里最慢的一步）；t 是同样大小的临时区。
static void gelu_tanh(float *x, float *t, size_t n) {
    for (size_t i = 0; i < n; i++) { float v = x[i]; t[i] = 0.7978846f * (v + 0.044715f * (v * (v * v))); }
    int count = (int)n;
    vvtanhf(t, t, &count);
    for (size_t i = 0; i < n; i++) x[i] = 0.5f * (x[i] * (1.0f + t[i]));
}

static void embed(const QTNeuralModel *m, int32_t id, int32_t position, float *out) {
    const uint8_t *c = m->chars + (size_t)id * m->width, *p = m->positions + (size_t)position * m->width;
    for (int i = 0; i < m->width; i++) {
        float a = (float)((int)c[i] - m->chars_zp) * m->chars_scale;
        float b = (float)((int)p[i] - m->pos_zp) * m->pos_scale;
        out[i] = (a + m->chars_bias[i]) + b;
    }
}

// 跑 N 个新节点。前面已算好的 M 个节点的 K / V 在 past_k / past_v（[layers][heads][stride][head_dim]，
// 只用前 M 行；M 可以为 0）。visible：N × (M + N)，按行。
// k_out / v_out（可空）：[layers][heads][N][head_dim]；h_out：[N × width]。
static int forward_past(const QTNeuralModel *m, const float *past_k, const float *past_v, int M, int stride, int N,
                        const int32_t *ids, const int32_t *positions, const uint8_t *visible, float *k_out, float *v_out, float *h_out) {
    const int W = m->width, Hd = m->hidden, D = m->head_dim, heads = m->heads;
    int T = M + N;
    float *x = malloc(sizeof(float) * (size_t)N * W), *t = malloc(sizeof(float) * (size_t)N * W);
    float *q = malloc(sizeof(float) * (size_t)N * Hd), *big = malloc(sizeof(float) * (size_t)N * Hd);
    float *att = malloc(sizeof(float) * (size_t)N * W), *s = malloc(sizeof(float) * (size_t)N * T);
    int ok = x && t && q && big && att && s;
    if (ok) {
        for (int i = 0; i < N; i++) embed(m, ids[i], positions[i], x + (size_t)i * W);
        const float alpha = 1.0f / sqrtf((float)D);
        for (int l = 0; l < m->layers; l++) {
            const QTNLayer *L = &m->layer[l];
            layer_norm(x, L->ln1_w, L->ln1_b, t, N, W);
            quant_linear(&L->qkv, t, q, big, N);                 // big: N × 3W（q | k | v）
            for (int h = 0; h < heads; h++) {
                const float *qh = big + h * D, *kh = big + W + h * D, *vh = big + 2 * W + h * D;
                const float *ck = M ? past_k + ((size_t)l * heads + h) * (size_t)stride * D : NULL;
                const float *cv = M ? past_v + ((size_t)l * heads + h) * (size_t)stride * D : NULL;
                if (M) cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasTrans, N, M, D, alpha, qh, 3 * W, ck, D, 0.0f, s, T);
                cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasTrans, N, N, D, alpha, qh, 3 * W, kh, 3 * W, 0.0f, s + M, T);
                for (int i = 0; i < N; i++) {
                    float *row = s + (size_t)i * T; const uint8_t *vis = visible + (size_t)i * T;
                    float mx = -INFINITY;
                    for (int j = 0; j < T; j++) if (vis[j] && row[j] > mx) mx = row[j];
                    for (int j = 0; j < T; j++) row[j] = vis[j] ? row[j] - mx : -INFINITY;
                    vvexpf(row, row, &T);
                    float sum = 0;
                    for (int j = 0; j < T; j++) sum += row[j];
                    float inv = 1.0f / sum;
                    for (int j = 0; j < T; j++) row[j] *= inv;
                }
                float *out = att + h * D;
                if (M) cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasNoTrans, N, D, M, 1.0f, s, T, cv, D, 0.0f, out, W);
                cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasNoTrans, N, D, N, 1.0f, s + M, T, vh, 3 * W, M ? 1.0f : 0.0f, out, W);
                if (k_out) for (int i = 0; i < N; i++) {
                    size_t dst = (((size_t)l * heads + h) * N + i) * D;
                    memcpy(k_out + dst, kh + (size_t)i * 3 * W, sizeof(float) * D);
                    memcpy(v_out + dst, vh + (size_t)i * 3 * W, sizeof(float) * D);
                }
            }
            quant_linear(&L->proj, att, q, t, N);
            vDSP_vadd(x, 1, t, 1, x, 1, (vDSP_Length)N * W);
            layer_norm(x, L->ln2_w, L->ln2_b, t, N, W);
            quant_linear(&L->mlp0, t, q, big, N);
            gelu_tanh(big, q, (size_t)N * Hd);
            quant_linear(&L->mlp2, big, q, t, N);
            vDSP_vadd(x, 1, t, 1, x, 1, (vDSP_Length)N * W);
        }
        layer_norm(x, m->lnf_w, m->lnf_b, h_out, N, W);
    }
    free(x); free(t); free(q); free(big); free(att); free(s);
    return ok;
}
static int forward(const QTNeuralModel *m, const QTNeuralCache *cache, int N, const int32_t *ids, const int32_t *positions,
                   const uint8_t *visible, float *k_out, float *v_out, float *h_out) {
    int M = cache ? cache->length : 0;
    return forward_past(m, cache ? cache->k : NULL, cache ? cache->v : NULL, M, M, N, ids, positions, visible, k_out, v_out, h_out);
}

QTNeuralCache *QTNeuralContextCreate(const QTNeuralModel *m, const int32_t *ids, int count) {
    if (!m || !ids || count <= 0 || count > m->max_positions) return NULL;
    for (int i = 0; i < count; i++) if (ids[i] < 0 || ids[i] >= m->vocab) return NULL;
    QTNeuralCache *c = calloc(1, sizeof *c);
    int32_t *pos = malloc(sizeof(int32_t) * (size_t)count);
    uint8_t *vis = calloc((size_t)count * count, 1);
    size_t kv = (size_t)m->layers * m->heads * count * m->head_dim;
    if (c) { c->k = malloc(sizeof(float) * kv); c->v = malloc(sizeof(float) * kv); c->h = malloc(sizeof(float) * (size_t)count * m->width); }
    int ok = c && pos && vis && c->k && c->v && c->h;
    if (ok) {
        for (int i = 0; i < count; i++) { pos[i] = i; for (int j = 0; j <= i; j++) vis[(size_t)i * count + j] = 1; }
        ok = forward(m, NULL, count, ids, pos, vis, c->k, c->v, c->h);
        c->length = count;
    }
    free(pos); free(vis);
    if (!ok) { QTNeuralCacheFree(c); return NULL; }
    return c;
}
void QTNeuralCacheFree(QTNeuralCache *c) {
    if (!c) return;
    free(c->k); free(c->v); free(c->h); free(c);
}
int QTNeuralCacheLength(const QTNeuralCache *c) { return c ? c->length : 0; }

int QTNeuralScore(const QTNeuralModel *m, const QTNeuralCache *cache, const int32_t *const *cands, const int *lengths,
                  int count, float *scores, int *nodes_out) {
    if (nodes_out) *nodes_out = 0;
    if (!m || !cache || cache->length <= 0 || count <= 0) return -1;
    const int M = cache->length, W = m->width;
    int capacity = 0;
    for (int b = 0; b < count; b++) {
        if (lengths[b] <= 0 || M - 1 + lengths[b] >= m->max_positions) return -1;
        for (int k = 0; k < lengths[b]; k++) if (cands[b][k] < 0 || cands[b][k] >= m->vocab) return -1;
        capacity += lengths[b] - 1;
    }
    // 前缀树：节点 = (父节点, 字)。父节点 -1 是上文的最后一个节点。
    int *parent = malloc(sizeof(int) * (size_t)(capacity + 1)), *depth = malloc(sizeof(int) * (size_t)(capacity + 1));
    int32_t *ids = malloc(sizeof(int32_t) * (size_t)(capacity + 1)), *pos = malloc(sizeof(int32_t) * (size_t)(capacity + 1));
    int **step = calloc((size_t)count, sizeof(int *));
    int ok = parent && depth && ids && pos && step, N = 0;
    for (int b = 0; ok && b < count; b++) {
        step[b] = malloc(sizeof(int) * (size_t)lengths[b]);
        if (!step[b]) { ok = 0; break; }
        int at = -1;
        step[b][0] = -1;
        for (int k = 1; k < lengths[b]; k++) {
            int found = -1;
            for (int n = 0; n < N; n++) if (parent[n] == at && ids[n] == cands[b][k - 1]) { found = n; break; }
            if (found < 0) {
                found = N++;
                parent[found] = at; ids[found] = cands[b][k - 1]; depth[found] = k; pos[found] = M - 1 + k;
            }
            at = found; step[b][k] = found;
        }
    }
    float *h = NULL; uint8_t *vis = NULL;
    if (ok && N) {
        int T = M + N;
        h = malloc(sizeof(float) * (size_t)N * W); vis = calloc((size_t)N * T, 1);
        ok = h && vis;
        if (ok) {
            for (int i = 0; i < N; i++) {
                uint8_t *row = vis + (size_t)i * T;
                memset(row, 1, (size_t)M);
                for (int a = i; a >= 0; a = parent[a]) row[M + a] = 1;
            }
            ok = forward(m, cache, N, ids, pos, vis, NULL, NULL, h);
        }
    }
    if (ok) {
        float *emb = malloc(sizeof(float) * (size_t)W);
        ok = emb != NULL;
        for (int b = 0; ok && b < count; b++) {
            double total = 0;
            for (int k = 0; k < lengths[b]; k++) {
                int st = step[b][k];
                const float *hv = st < 0 ? cache->h + (size_t)(M - 1) * W : h + (size_t)st * W;
                const uint8_t *c = m->chars + (size_t)cands[b][k] * W;
                for (int i = 0; i < W; i++) emb[i] = (float)((int)c[i] - m->chars_zp) * m->chars_scale;
                float dot; vDSP_dotpr(hv, 1, emb, 1, &dot, (vDSP_Length)W);
                total += dot;
            }
            scores[b] = (float)(total / lengths[b]);
        }
        free(emb);
    }
    if (nodes_out) *nodes_out = N;
    if (step) for (int b = 0; b < count; b++) free(step[b]);
    free(step); free(parent); free(depth); free(ids); free(pos); free(h); free(vis);
    return ok ? 0 : -1;
}

// ---------------------------------------------------------------- #81 跨键前缀缓存
// 同一个上文下，候选文字的每个前缀（字序列）只跑一次：节点的 K / V / h 存在一棵前缀树里，跨键、跨组合复用。
// 上文的 K / V 拷进同一块缓冲的前 M0 行，新节点只看上文 + 自己在树里的祖先。容量满了整棵清空重来。
struct QTNeuralTrie {
    int context_length;      // M0
    int capacity, count;     // 树节点容量 / 已用
    int stride;              // M0 + capacity
    float *k, *v;            // [layers][heads][stride][head_dim]
    float *h;                // [capacity × width]（树节点）；上文最后一行的 h 单独存
    float *h0;               // [width]
    int32_t *id, *parent, *depth, *first_child, *next_sibling;
    int root_first;          // 根（上文末尾）的第一个孩子
    long computed, reused, resets;
};

QTNeuralTrie *QTNeuralTrieCreate(const QTNeuralModel *m, const QTNeuralCache *context, int capacity) {
    if (!m || !context || context->length <= 0 || capacity <= 0) return NULL;
    QTNeuralTrie *t = calloc(1, sizeof *t);
    if (!t) return NULL;
    const int M0 = context->length, D = m->head_dim, heads = m->heads, W = m->width;
    t->context_length = M0; t->capacity = capacity; t->stride = M0 + capacity; t->root_first = -1;
    size_t kv = (size_t)m->layers * heads * t->stride * D;
    t->k = malloc(sizeof(float) * kv); t->v = malloc(sizeof(float) * kv);
    t->h = malloc(sizeof(float) * (size_t)capacity * W); t->h0 = malloc(sizeof(float) * (size_t)W);
    t->id = malloc(sizeof(int32_t) * (size_t)capacity); t->parent = malloc(sizeof(int32_t) * (size_t)capacity);
    t->depth = malloc(sizeof(int32_t) * (size_t)capacity); t->first_child = malloc(sizeof(int32_t) * (size_t)capacity);
    t->next_sibling = malloc(sizeof(int32_t) * (size_t)capacity);
    if (!t->k || !t->v || !t->h || !t->h0 || !t->id || !t->parent || !t->depth || !t->first_child || !t->next_sibling) {
        QTNeuralTrieFree(t); return NULL;
    }
    for (int l = 0; l < m->layers; l++) for (int hh = 0; hh < heads; hh++) {
        size_t src = ((size_t)l * heads + hh) * (size_t)M0 * D, dst = ((size_t)l * heads + hh) * (size_t)t->stride * D;
        memcpy(t->k + dst, context->k + src, sizeof(float) * (size_t)M0 * D);
        memcpy(t->v + dst, context->v + src, sizeof(float) * (size_t)M0 * D);
    }
    memcpy(t->h0, context->h + (size_t)(M0 - 1) * W, sizeof(float) * (size_t)W);
    return t;
}

void QTNeuralTrieFree(QTNeuralTrie *t) {
    if (!t) return;
    free(t->k); free(t->v); free(t->h); free(t->h0); free(t->id); free(t->parent); free(t->depth);
    free(t->first_child); free(t->next_sibling); free(t);
}

size_t QTNeuralTrieBytes(const QTNeuralTrie *t, const QTNeuralModel *m) {
    if (!t || !m) return 0;
    return sizeof(float) * ((size_t)2 * m->layers * m->heads * t->stride * m->head_dim + (size_t)(t->capacity + 1) * m->width) +
           sizeof(int32_t) * 5 * (size_t)t->capacity;
}

void QTNeuralTrieStats(const QTNeuralTrie *t, long *nodes, long *computed, long *reused, long *resets) {
    if (nodes) *nodes = t ? t->count : 0;
    if (computed) *computed = t ? t->computed : 0;
    if (reused) *reused = t ? t->reused : 0;
    if (resets) *resets = t ? t->resets : 0;
}

static int trie_child(const QTNeuralTrie *t, int parent, int32_t id) {
    for (int c = parent < 0 ? t->root_first : t->first_child[parent]; c >= 0; c = t->next_sibling[c])
        if (t->id[c] == id) return c;
    return -1;
}

int QTNeuralTrieScore(const QTNeuralModel *m, QTNeuralTrie *t, const int32_t *const *cands, const int *lengths, int count,
                      float *scores, int *fresh_out) {
    if (fresh_out) *fresh_out = 0;
    if (!m || !t || count <= 0) return -1;
    const int M0 = t->context_length, W = m->width, D = m->head_dim, heads = m->heads;
    int need = 0;
    for (int b = 0; b < count; b++) {
        if (lengths[b] <= 0 || M0 - 1 + lengths[b] >= m->max_positions) return -1;
        for (int k = 0; k < lengths[b]; k++) if (cands[b][k] < 0 || cands[b][k] >= m->vocab) return -1;
        need += lengths[b] - 1;
    }
    if (need > t->capacity) return -1;
    for (int attempt = 0; attempt < 2; attempt++) {
        // 先数新节点（不在树里的前缀），装不下就清空整棵树再来一次。
        int fresh = 0;
        int *pending_parent = malloc(sizeof(int) * (size_t)(need + 1));
        int32_t *pending_id = malloc(sizeof(int32_t) * (size_t)(need + 1));
        if (!pending_parent || !pending_id) { free(pending_parent); free(pending_id); return -1; }
        // 新节点在树里的编号先占好（count + i），父节点可能也是新的。
        for (int b = 0; b < count; b++) {
            int at = -1;
            for (int k = 1; k < lengths[b]; k++) {
                int32_t c = cands[b][k - 1];
                // 父节点是这次新加的（还没进树）时只在待加的里找。
                int found = at < t->count ? trie_child(t, at, c) : -1;
                if (found < 0) {
                    for (int i = 0; i < fresh; i++) if (pending_parent[i] == at && pending_id[i] == c) { found = t->count + i; break; }
                }
                if (found < 0) {
                    if (t->count + fresh >= t->capacity) { found = -2; }
                    else { pending_parent[fresh] = at; pending_id[fresh] = c; found = t->count + fresh; fresh++; }
                }
                if (found == -2) { fresh = -1; break; }
                at = found;
            }
            if (fresh < 0) break;
        }
        if (fresh < 0) {
            free(pending_parent); free(pending_id);
            if (attempt == 0) { t->count = 0; t->root_first = -1; t->resets++; continue; }
            return -1;
        }
        if (fresh) {
            const int base = t->count, Mp = M0 + base, T = Mp + fresh;
            int32_t *pos = malloc(sizeof(int32_t) * (size_t)fresh);
            uint8_t *vis = calloc((size_t)fresh * T, 1);
            float *kout = malloc(sizeof(float) * (size_t)m->layers * heads * fresh * D);
            float *vout = malloc(sizeof(float) * (size_t)m->layers * heads * fresh * D);
            float *hout = malloc(sizeof(float) * (size_t)fresh * W);
            int ok = pos && vis && kout && vout && hout;
            if (ok) {
                for (int i = 0; i < fresh; i++) {
                    int node = base + i, par = pending_parent[i];
                    int dep = par < 0 ? 1 : (par >= base ? 0 : t->depth[par] + 1);
                    if (par >= base) {  // 父节点也是这次新加的
                        int d = 1;
                        for (int a = par; a >= 0; a = a >= base ? pending_parent[a - base] : t->parent[a]) d++;
                        dep = d;
                    }
                    pos[i] = M0 - 1 + dep;
                    uint8_t *row = vis + (size_t)i * T;
                    memset(row, 1, (size_t)M0);
                    row[Mp + i] = 1;
                    for (int a = par; a >= 0; a = a >= base ? pending_parent[a - base] : t->parent[a]) {
                        if (a >= base) row[Mp + (a - base)] = 1; else row[M0 + a] = 1;
                    }
                    (void)node;
                }
                // forward_past 的过去节点 = 上文 M0 行 + 树里已有的 base 行（同一块缓冲，连续）。
                ok = forward_past(m, t->k, t->v, Mp, t->stride, fresh, pending_id, pos, vis, kout, vout, hout);
            }
            if (ok) {
                for (int i = 0; i < fresh; i++) {
                    int node = base + i, par = pending_parent[i];
                    t->id[node] = pending_id[i]; t->parent[node] = par; t->depth[node] = pos[i] - (M0 - 1);
                    t->first_child[node] = -1;
                    if (par < 0) { t->next_sibling[node] = t->root_first; t->root_first = node; }
                    else { t->next_sibling[node] = t->first_child[par]; t->first_child[par] = node; }
                    memcpy(t->h + (size_t)node * W, hout + (size_t)i * W, sizeof(float) * (size_t)W);
                    for (int l = 0; l < m->layers; l++) for (int hh = 0; hh < heads; hh++) {
                        size_t src = (((size_t)l * heads + hh) * fresh + i) * D;
                        size_t dst = (((size_t)l * heads + hh) * t->stride + (M0 + node)) * D;
                        memcpy(t->k + dst, kout + src, sizeof(float) * (size_t)D);
                        memcpy(t->v + dst, vout + src, sizeof(float) * (size_t)D);
                    }
                }
                t->count = base + fresh;
                t->computed += fresh;
            }
            free(pos); free(vis); free(kout); free(vout); free(hout);
            if (!ok) { free(pending_parent); free(pending_id); return -1; }
        }
        t->reused += need - fresh;
        if (fresh_out) *fresh_out = fresh;
        free(pending_parent); free(pending_id);
        // 打分：第 k 个字用「前 k−1 个字」那个节点的 h（k = 1 用上文末尾的 h）。
        float *emb = malloc(sizeof(float) * (size_t)W);
        if (!emb) return -1;
        for (int b = 0; b < count; b++) {
            double total = 0;
            int at = -1;
            for (int k = 0; k < lengths[b]; k++) {
                if (k > 0) at = trie_child(t, at, cands[b][k - 1]);
                const float *hv = at < 0 ? t->h0 : t->h + (size_t)at * W;
                const uint8_t *c = m->chars + (size_t)cands[b][k] * W;
                for (int i = 0; i < W; i++) emb[i] = (float)((int)c[i] - m->chars_zp) * m->chars_scale;
                float dot; vDSP_dotpr(hv, 1, emb, 1, &dot, (vDSP_Length)W);
                total += dot;
            }
            scores[b] = (float)(total / lengths[b]);
        }
        free(emb);
        return 0;
    }
    return -1;
}
