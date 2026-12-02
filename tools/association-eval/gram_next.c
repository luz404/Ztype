// #65 离线工具：从万象语法模型（wanxiang-lts-zh-hans.gram，CC BY 4.0，未修改）里查
// 「上文 C 后面接词 X」的分数，给 scripts/prepare_association_table.py 生成词库联想表用。
// 不进安装包，运行时不读 .gram（运行时用生成好的 lua 表）。
//
// 文件格式（只读）：32 字节格式名 "Rime::Grammar/1.0"、uint32 校验、uint32 双数组单元数、
// uint32 相对偏移，之后是 darts-clone 双数组。键是「上文 + 词」的字串，每个汉字编码成
// 两字节 [(码位 >> 8) + 0x40, 码位 & 0xFF]；叶子值 / 10000 - 18.42 是对数分数（越大越可能）。
//
// 用法：gram_next <gram> <候选词表：每行一个词> < 上文（每行一个） > 输出（上文\t词\t值）
// 候选词表先排成字节 trie，和双数组同步往下走，走不通就剪枝。
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>

static const uint32_t *units;
static uint32_t unit_count;

static inline uint32_t offset_of(uint32_t u) { return (u >> 10) << ((u & (1u << 9)) >> 6); }
static inline uint32_t label_of(uint32_t u) { return u & ((1u << 31) | 0xFF); }
static inline int has_leaf(uint32_t u) { return (u >> 8) & 1; }
static inline int step(uint32_t *id, uint8_t c) {
    uint32_t next = *id ^ offset_of(units[*id]) ^ c;
    if (next >= unit_count || label_of(units[next]) != c) return 0;
    *id = next;
    return 1;
}
static inline int leaf_value(uint32_t id, uint32_t *value) {
    if (!has_leaf(units[id])) return 0;
    *value = units[id ^ offset_of(units[id])] & 0x7FFFFFFF;
    return 1;
}

// 把 UTF-8 编成 gram 的字节；遇到非 BMP / 非汉字以外的字也照规则编（两字节）。
static int encode(const char *text, uint8_t *out, int capacity) {
    int n = 0;
    const unsigned char *p = (const unsigned char *)text;
    while (*p) {
        uint32_t c;
        if (*p < 0x80) c = *p++;
        else if ((*p & 0xE0) == 0xC0) { c = ((p[0] & 0x1F) << 6) | (p[1] & 0x3F); p += 2; }
        else if ((*p & 0xF0) == 0xE0) { c = ((p[0] & 0x0F) << 12) | ((p[1] & 0x3F) << 6) | (p[2] & 0x3F); p += 3; }
        else return -1;
        if (c < 0x80 || c > 0xBFFF) return -1;
        if (n + 2 > capacity) return -1;
        out[n++] = (uint8_t)((c >> 8) + 0x40);
        out[n++] = (uint8_t)(c & 0xFF);
    }
    return n;
}

// 候选词的字节 trie（孩子用链表，够用）。
typedef struct Node { uint8_t byte; int child, sibling; int word; } Node;
static Node *nodes; static int node_count, node_capacity;
static char **words; static int word_count, word_capacity;
static int new_node(uint8_t byte) {
    if (node_count == node_capacity) { node_capacity = node_capacity ? node_capacity * 2 : 1 << 16; nodes = realloc(nodes, sizeof(Node) * node_capacity); }
    nodes[node_count] = (Node){byte, -1, -1, -1};
    return node_count++;
}
static void insert(const uint8_t *key, int length, int word) {
    int at = 0;
    for (int i = 0; i < length; ++i) {
        int child = nodes[at].child, found = -1;
        for (; child >= 0; child = nodes[child].sibling) if (nodes[child].byte == key[i]) { found = child; break; }
        if (found < 0) { found = new_node(key[i]); nodes[found].sibling = nodes[at].child; nodes[at].child = found; }
        at = found;
    }
    nodes[at].word = word;
}

static void walk(const char *context, int at, uint32_t id, int depth) {
    if (depth && !(depth & 1) && nodes[at].word >= 0) {
        uint32_t value;
        if (leaf_value(id, &value)) printf("%s\t%s\t%u\n", context, words[nodes[at].word], value);
    }
    for (int child = nodes[at].child; child >= 0; child = nodes[child].sibling) {
        uint32_t next = id;
        if (step(&next, nodes[child].byte)) walk(context, child, next, depth + 1);
    }
}

int main(int argc, char **argv) {
    if (argc != 3) { fprintf(stderr, "usage: gram_next <gram> <words>\n"); return 2; }
    int fd = open(argv[1], O_RDONLY);
    struct stat st;
    if (fd < 0 || fstat(fd, &st)) { perror("gram"); return 1; }
    const uint8_t *base = mmap(NULL, st.st_size, PROT_READ, MAP_SHARED, fd, 0);
    if (base == MAP_FAILED || memcmp(base, "Rime::Grammar/", 14)) { fprintf(stderr, "not a gram db\n"); return 1; }
    uint32_t size, rel;
    memcpy(&size, base + 0x24, 4); memcpy(&rel, base + 0x28, 4);
    units = (const uint32_t *)(base + 0x28 + rel);
    unit_count = size;
    if ((uint64_t)0x28 + rel + (uint64_t)size * 4 > (uint64_t)st.st_size) { fprintf(stderr, "bad size\n"); return 1; }

    FILE *list = fopen(argv[2], "r");
    if (!list) { perror("words"); return 1; }
    new_node(0);
    char line[256]; uint8_t key[64];
    while (fgets(line, sizeof line, list)) {
        line[strcspn(line, "\t\r\n")] = 0;
        int length = encode(line, key, sizeof key);
        if (length <= 0) continue;
        if (word_count == word_capacity) { word_capacity = word_capacity ? word_capacity * 2 : 1 << 16; words = realloc(words, sizeof(char *) * word_capacity); }
        words[word_count] = strdup(line);
        insert(key, length, word_count++);
    }
    fclose(list);
    while (fgets(line, sizeof line, stdin)) {
        line[strcspn(line, "\r\n")] = 0;
        int length = encode(line, key, sizeof key);
        if (length <= 0) continue;
        uint32_t id = 0;
        int ok = 1;
        for (int i = 0; i < length && ok; ++i) ok = step(&id, key[i]);
        if (ok) walk(line, 0, id, 0);
    }
    return 0;
}
