// #81 整句多路解码（第一阶段）：librime 外的音节格 + 增量 beam。Original code, MIT.
// 做法和 tools/decoder-proto/decoder.cpp（评估用的原型）一样，只把词典换成 librime 编好的 table.bin：
//   * 词典：mmap build/quiet_lexicon.table.bin（Rime::Table/4.0，只读，和 librime 自己的映射共用页缓存），
//     索引结构照 librime table.h（HeadIndex → TrunkIndex ×2 → TailIndex），词条文字用 librime 导出的
//     rime::StringTable（marisa，直接映射文件里那段，不复制）解。词权重 = 表里的 ln(词频) − ln(1e8)，和
//     librime DictEntryIterator 给 Poet 的一样。每个编码只留前 single / multi 个（按权重），按需查、按编码缓存。
//   * 语法分：librime-octagram 导出的 OctagramComponent / Octagram::Query（自己建一个实例，读方案里同一段
//     grammar 配置、同一个 .gram 文件）。和原型一样，拼出来的整句分和 librime 原生整句分逐位相同。
//   * beam：按输入字母位置推进，在 p 结束的路只依赖前 p 个字母，所以每来一个字母只算「正好在新长度结束」的路；
//     退格 / 改输入时保留公共前缀的状态。每个音节边界留 max(bmin, bmax − decay·第几个边界) 条。
//   * 末音节补全：最后一段没打完（或是更长音节的开头）时，补成以它开头的音节，每个起点取词频最高的 compcap 个词。
//   * 强制解码：给 librime 的候选在同一个音节格上算最好的语法分（拼不出是 NaN），和 beam 的分可以直接比。
// librime 的 C++ 接口没有公开头文件：下面只声明用到的几个导出符号（engine/lib 锁定 1.17，
// tests/decoder_test.mm 载入时核对：分数要和原型 / librime 原生整句分对上）。
#include "QTDecoder.h"

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <fstream>
#include <new>
#include <string>
#include <unordered_map>
#include <unordered_set>
#include <vector>

#include <fcntl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

namespace rime {
class Config {
 public:
  Config();
  bool LoadFromStream(std::istream&);
};
class Octagram {
 public:
  double Query(const std::string&, const std::string&, bool);
};
class OctagramComponent {
 public:
  OctagramComponent();
  Octagram* Create(Config*);
};
class StringTable {
 public:
  StringTable(const char*, size_t);
  std::string GetString(unsigned);
};
}  // namespace rime

namespace {

const double kLog1e8 = 18.420680743952367;  // librime DictEntryIterator：weight = 表里的 ln(词频) − ln(1e8)
const int kMaxSyllableLetters = 6;
const int kMaxWordSyllables = 8;
const size_t kMaxCachedCodes = 8192;         // 编码缓存上限（超过就在下一次从头解码时清空）

inline uint32_t U32(const char* p) { uint32_t v; memcpy(&v, p, 4); return v; }
inline float F32(const char* p) { float v; memcpy(&v, p, 4); return v; }
inline const char* Off(const char* p) { int32_t v; memcpy(&v, p, 4); return v ? p + v : nullptr; }

std::string LastChars(const std::string& s, int n) {
  size_t i = s.size(); int k = 0;
  while (i > 0 && k < n) { --i; while (i > 0 && ((unsigned char)s[i] & 0xC0) == 0x80) --i; ++k; }
  return s.substr(i);
}
int Utf8Count(const std::string& s) {
  int n = 0;
  for (unsigned char c : s) n += (c & 0xC0) != 0x80;
  return n;
}

struct Ent { float w; std::string text; int nchar; };

// ---------------------------------------------------------------- librime table.bin（只读映射）
struct Table {
  const char* base = nullptr;
  size_t size = 0;
  const char* index = nullptr;
  uint32_t head_count = 0;
  rime::StringTable* strings = nullptr;
  alignas(64) char strings_storage[512];
  std::vector<std::string> syllables;  // id -> 拼写

  bool Inside(const char* p, size_t n) const { return p && p >= base && n <= size && p - base <= (ptrdiff_t)(size - n); }

  bool Open(const char* path, std::string* error) {
    int fd = open(path, O_RDONLY);
    if (fd < 0) { *error = "table missing"; return false; }
    struct stat st;
    if (fstat(fd, &st) != 0 || st.st_size < 128) { close(fd); *error = "table too small"; return false; }
    void* map = mmap(nullptr, (size_t)st.st_size, PROT_READ, MAP_SHARED, fd, 0);
    close(fd);
    if (map == MAP_FAILED) { *error = "mmap failed"; return false; }
    base = (const char*)map; size = (size_t)st.st_size;
    if (strncmp(base, "Rime::Table/4.", 14) != 0) { *error = "unsupported table format"; return false; }
    uint32_t num_syllables = U32(base + 36);
    const char* syllabary = Off(base + 44);
    index = Off(base + 48);
    const char* string_table = Off(base + 60);
    uint32_t string_size = U32(base + 64);
    if (!Inside(syllabary, 4) || !Inside(index, 4) || !Inside(string_table, string_size) || string_size == 0) {
      *error = "table layout"; return false;
    }
    uint32_t syllable_count = U32(syllabary);
    head_count = U32(index);
    if (syllable_count != num_syllables || head_count != num_syllables || !Inside(syllabary + 4, 4 * (size_t)syllable_count) ||
        !Inside(index + 4, 12 * (size_t)head_count)) {
      *error = "table index"; return false;
    }
    strings = new (strings_storage) rime::StringTable(string_table, string_size);
    syllables.reserve(syllable_count);
    for (uint32_t i = 0; i < syllable_count; ++i) syllables.push_back(strings->GetString(U32(syllabary + 4 + 4 * i)));
    // 自检：音节表按字母序（librime 的 Syllabary 是有序集合）。
    for (size_t i = 1; i < syllables.size(); ++i) if (!(syllables[i - 1] < syllables[i])) { *error = "syllabary"; return false; }
    return true;
  }

  void List(const char* list, std::vector<std::pair<uint32_t, float>>& out) const {
    if (!Inside(list, 8)) return;
    uint32_t n = U32(list);
    const char* at = Off(list + 4);
    if (!n || !Inside(at, 8 * (size_t)n)) return;
    for (uint32_t i = 0; i < n; ++i) out.push_back({U32(at + 8 * i), F32(at + 8 * i + 4)});
  }

  // 编码 ids[0..n) 的全部词条（文字 id、表里的权重）。
  void Query(const int* ids, int n, std::vector<std::pair<uint32_t, float>>& out) const {
    if (n <= 0 || ids[0] < 0 || (uint32_t)ids[0] >= head_count) return;
    const char* node = index + 4 + 12 * (size_t)ids[0];
    if (n == 1) { List(node, out); return; }
    const char* next = Off(node + 8);
    for (int level = 1; level < 3 && level < n; ++level) {
      if (!Inside(next, 4)) return;
      uint32_t count = U32(next);
      const char* arr = next + 4;
      if (!Inside(arr, 16 * (size_t)count)) return;
      // TrunkIndexNode {key, List<Entry> entries, OffsetPtr next_level}，按 key 排好序。
      uint32_t lo = 0, hi = count;
      while (lo < hi) {
        uint32_t mid = (lo + hi) / 2;
        int32_t key = (int32_t)U32(arr + 16 * (size_t)mid);
        if (key < ids[level]) lo = mid + 1; else hi = mid;
      }
      if (lo >= count || (int32_t)U32(arr + 16 * (size_t)lo) != ids[level]) return;
      const char* trunk = arr + 16 * (size_t)lo;
      if (n == level + 1) { List(trunk + 4, out); return; }
      next = Off(trunk + 12);
    }
    // 4 个音节以上：TailIndex = Array<LongEntry {Code extra_code, Entry entry}>。
    if (!Inside(next, 4)) return;
    uint32_t count = U32(next);
    const char* arr = next + 4;
    if (!Inside(arr, 16 * (size_t)count)) return;
    for (uint32_t i = 0; i < count; ++i) {
      const char* e = arr + 16 * (size_t)i;
      uint32_t extra = U32(e);
      if ((int)extra != n - 3) continue;
      const char* code = Off(e + 4);
      if (!Inside(code, 4 * (size_t)extra)) continue;
      bool same = true;
      for (uint32_t k = 0; k < extra && same; ++k) same = (int32_t)U32(code + 4 * k) == ids[3 + k];
      if (same) out.push_back({U32(e + 8), F32(e + 12)});
    }
  }

  ~Table() { if (base) munmap((void*)base, size); }  // StringTable 只是映射，不析构（没有导出的析构函数）
};

// ---------------------------------------------------------------- 词典（按编码缓存）
struct Lexicon {
  Table table;
  std::unordered_map<std::string, int> ids;              // 拼写 -> 音节 id（librime 删掉的 m / n / ng / hm 不算）
  std::unordered_map<std::string, std::vector<int>> longer;  // 音节的真前缀 -> 以它开头的更长音节
  std::unordered_map<std::string, std::vector<Ent>> cache;   // 编码（音节 id 的字节）-> 词
  int single = 20, multi = 8;

  bool Open(const char* path, std::string* error) {
    if (!table.Open(path, error)) return false;
    static const std::unordered_set<std::string> erased{"m", "n", "ng", "hm"};
    for (size_t i = 0; i < table.syllables.size(); ++i) {
      const std::string& s = table.syllables[i];
      if (erased.count(s) || s.empty() || s.size() > kMaxSyllableLetters ||
          s.find_first_not_of("abcdefghijklmnopqrstuvwxyz") != std::string::npos) continue;
      ids[s] = (int)i;
      for (size_t k = 1; k < s.size(); ++k) longer[s.substr(0, k)].push_back((int)i);
    }
    return !ids.empty();
  }
  // 输入里的写法 -> 音节 id（lue/nue → lve/nve，jv/qv/xv/yv → ju…）；不是音节返回 -1。
  int Canon(const std::string& s) const {
    auto it = ids.find(s);
    if (it != ids.end()) return it->second;
    if (s == "lue" || s == "nue") { it = ids.find(s.substr(0, 1) + "ve"); if (it != ids.end()) return it->second; }
    if (s.size() >= 2 && strchr("jqxy", s[0]) && s[1] == 'v') {
      std::string t = s; t[1] = 'u';
      it = ids.find(t); if (it != ids.end()) return it->second;
    }
    return -1;
  }
  const std::vector<Ent>* Words(const std::string& key) {
    auto it = cache.find(key);
    if (it != cache.end()) return &it->second;
    int n = (int)(key.size() / sizeof(int));
    std::vector<int> code(n);
    memcpy(code.data(), key.data(), key.size());
    std::vector<std::pair<uint32_t, float>> raw;
    table.Query(code.data(), n, raw);
    std::stable_sort(raw.begin(), raw.end(), [](const auto& a, const auto& b) { return a.second > b.second; });
    std::vector<Ent> out;
    std::unordered_set<uint32_t> seen;
    int cap = n == 1 ? single : multi;
    for (auto& r : raw) {
      if ((int)out.size() >= cap) break;
      if (!seen.insert(r.first).second) continue;
      std::string text = table.strings->GetString(r.first);
      if (text.empty()) continue;
      out.push_back({(float)(r.second - kLog1e8), text, Utf8Count(text)});
    }
    return &cache.emplace(key, std::move(out)).first->second;
  }
};

std::string CodeKey(const int* ids, int n) { return std::string((const char*)ids, sizeof(int) * (size_t)n); }

// ---------------------------------------------------------------- 解码器
struct Word {
  const Ent* e;
  const std::string* key;  // 编码（缓存里的键，指针在缓存清空前有效）
  uint64_t cuts;           // 词内部的音节边界（相对起点的字母偏移，第 k 位 = 在 起点+k 处切）
  int completion;          // 0 = 完整音节；1 = 末段没打完（zh → zhong）；2 = 末段已是完整音节、补成更长的（ta → tai）
};
struct Line {
  double g;
  std::string text;
  int prev_pos, prev_idx;  // 上一段路：states[prev_pos][prev_idx]（-1 = 句首）
  int words;
  Word word;
  size_t lastoff;          // 最后一个词在 text 里的字节起点
};

}  // namespace

struct QTDecoder {
  Lexicon lex;
  rime::Octagram* gram = nullptr;
  alignas(64) char config_storage[8192];
  alignas(64) char component_storage[8192];
  QTDecoderParams P;
  std::string input;
  int L = 0;
  std::vector<std::vector<std::pair<int, int>>> syl;   // syl[p] = (终点, 音节 id)
  std::vector<std::vector<Line>> states;               // states[p] = 正好在 p 结束的路（push 之后不再变）
  std::vector<int> boundary_rank;
  struct Slot { bool done = false; std::vector<Word> words; };
  std::vector<std::vector<Slot>> memo;                 // memo[end][p] = 跨 [p, end) 的完整音节词
  long queries = 0;
  // 输出缓冲
  std::vector<std::string> out_text, out_code, out_preedit;
  std::vector<QTDecoderItem> out_items;

  double Q(const std::string& ctx, const std::string& w, bool rear) { ++queries; return gram->Query(LastChars(ctx, 5), w, rear); }

  int Width(int p) const { return (int)std::max(P.bmin, P.bmax - P.decay * boundary_rank[p]); }

  void Reset() {
    input.clear(); L = 0;
    syl.assign(1, {}); states.assign(1, {}); boundary_rank.assign(1, 0); memo.assign(1, {});
    states[0].push_back({0, "", -1, -1, 0, {nullptr, nullptr, 0, 0}, 0});
    if (lex.cache.size() > kMaxCachedCodes) lex.cache.clear();
  }
  void Truncate(int n) {
    input.resize(n); L = n;
    syl.resize(n + 1); states.resize(n + 1); boundary_rank.resize(n + 1); memo.resize(n + 1);
    for (int p = 0; p <= n; ++p) {
      auto& v = syl[p];
      v.erase(std::remove_if(v.begin(), v.end(), [&](const std::pair<int, int>& s) { return s.first > n; }), v.end());
    }
  }

  // 跨 [p, end) 的完整音节词（沿音节格 DFS），带缓存。
  const std::vector<Word>& Span(int p, int end) {
    auto& row = memo[end];
    if ((int)row.size() < end) row.resize(end);
    Slot& slot = row[p];
    if (!slot.done) {
      std::vector<int> code, cuts;
      Dfs(p, end, p, code, cuts, slot.words);
      slot.done = true;
    }
    return slot.words;
  }
  void Dfs(int start, int end, int pos, std::vector<int>& code, std::vector<int>& cuts, std::vector<Word>& out) {
    if ((int)code.size() >= kMaxWordSyllables) return;
    for (const auto& es : syl[pos]) {
      int e = es.first, s = es.second;
      if (e > end) continue;
      code.push_back(s);
      if (e == end) {
        std::string key = CodeKey(code.data(), (int)code.size());
        const std::vector<Ent>* ws = lex.Words(key);
        const std::string* k = &lex.cache.find(key)->first;
        uint64_t mask = 0;
        for (int c : cuts) mask |= 1ull << (c - start);
        for (auto& w : *ws) out.push_back({&w, k, mask, 0});
      } else {
        cuts.push_back(e);
        Dfs(start, end, e, code, cuts, out);
        cuts.pop_back();
      }
      code.pop_back();
    }
  }
  // 末音节补全：从 p 出发、前面是完整音节、最后一段 [q, L) 是某个更长音节的开头。按词频取前 compcap 个。
  void Completions(int p, std::vector<Word>& out) {
    std::vector<int> code, cuts;
    CompDfs(p, p, code, cuts, out);
    std::sort(out.begin(), out.end(), [](const Word& a, const Word& b) { return a.e->w > b.e->w; });
    if ((int)out.size() > P.compcap) out.resize(P.compcap);
  }
  void CompDfs(int start, int pos, std::vector<int>& code, std::vector<int>& cuts, std::vector<Word>& out) {
    if ((int)code.size() >= kMaxWordSyllables) return;
    if (pos < L && L - pos <= kMaxSyllableLetters) {
      auto lt = lex.longer.find(input.substr(pos, L - pos));
      if (lt != lex.longer.end()) {
        uint64_t mask = 0;
        for (int c : cuts) mask |= 1ull << (c - start);
        int kind = lex.Canon(input.substr(pos, L - pos)) >= 0 ? 2 : 1;
        for (int s : lt->second) {
          code.push_back(s);
          std::string key = CodeKey(code.data(), (int)code.size());
          const std::vector<Ent>* ws = lex.Words(key);
          const std::string* k = &lex.cache.find(key)->first;
          for (auto& w : *ws) out.push_back({&w, k, mask, kind});
          code.pop_back();
        }
      }
    }
    for (const auto& es : syl[pos]) {
      int e = es.first, s = es.second;
      if (e >= L) continue;
      code.push_back(s); cuts.push_back(e);
      CompDfs(start, e, code, cuts, out);
      cuts.pop_back(); code.pop_back();
    }
  }

  void Prune(int p) {
    auto& v = states[p];
    std::stable_sort(v.begin(), v.end(), [](const Line& a, const Line& b) { return a.g > b.g; });
    std::vector<Line> out;
    std::unordered_set<std::string> seen;
    for (auto& l : v) {
      if ((int)out.size() >= Width(p)) break;
      if (seen.insert(l.text).second) out.push_back(std::move(l));
    }
    v.swap(out);
  }

  void Extend(int p, const Word& w, int idx, std::vector<Line>& dst, bool rear) {
    const Line& l = states[p][idx];
    double g = l.g + w.e->w + Q(l.text, w.e->text, rear);
    dst.push_back({g, l.text + w.e->text, p, idx, l.words + 1, w, l.text.size()});
  }

  void Push(char c) {
    input.push_back(c); ++L;
    syl.push_back({}); states.push_back({}); memo.push_back({});
    for (int p = std::max(0, L - kMaxSyllableLetters); p < L; ++p) {
      int s = lex.Canon(input.substr(p, L - p));
      if (s >= 0) syl[p].push_back({L, s});
    }
    int rank = 0;
    for (int p = 0; p < L; ++p) rank += !states[p].empty();
    boundary_rank.push_back(rank);
    for (int p = 0; p < L; ++p) {
      if (states[p].empty()) continue;
      const auto& ws = Span(p, L);
      for (int i = 0; i < (int)states[p].size(); ++i) for (auto& w : ws) Extend(p, w, i, states[L], false);
    }
    Prune(L);
  }

  void SetInput(const std::string& s) {
    size_t common = 0;
    while (common < s.size() && common < input.size() && s[common] == input[common]) ++common;
    if (L == 0 || common == 0) Reset();
    else if ((int)common < L) Truncate((int)common);
    for (size_t i = input.size(); i < s.size(); ++i) Push(s[i]);
  }

  // 当前长度的池子：完整音节路（补句尾项）取前 topk 条；末音节补全路另取，整串能切成完整音节时最多 compk 条
  // （不然「我想和提案的冷 / 雷 / 类…」这种把最后一个完整音节补长的变体会挤掉别的整句），切不成时（打字中途）
  // 全给补全路。同文字只留最好的。按语法分排好。
  std::vector<Line> Pool() {
    auto best_unique = [](std::vector<Line>& v, int cap, std::unordered_set<std::string>& seen, std::vector<Line>& out) {
      std::stable_sort(v.begin(), v.end(), [](const Line& a, const Line& b) { return a.g > b.g; });
      int taken = 0;
      for (auto& l : v) {
        if (taken >= cap) break;
        if (seen.insert(l.text).second) { out.push_back(std::move(l)); ++taken; }
      }
    };
    std::vector<Line> full = states[L];
    for (auto& l : full) {
      std::string ctx = l.text.substr(0, l.lastoff), w = l.text.substr(l.lastoff);
      l.g += Q(ctx, w, true) - Q(ctx, w, false);
    }
    std::vector<Line> comp;
    for (int p = 0; p < L; ++p) {
      if (states[p].empty()) continue;
      std::vector<Word> ws;
      Completions(p, ws);
      for (int i = 0; i < (int)states[p].size(); ++i) for (auto& w : ws) Extend(p, w, i, comp, true);
    }
    std::vector<Line> out;
    std::unordered_set<std::string> seen;
    best_unique(full, P.topk, seen, out);
    best_unique(comp, full.empty() ? P.topk : std::min(P.topk, P.compk), seen, out);
    std::stable_sort(out.begin(), out.end(), [](const Line& a, const Line& b) { return a.g > b.g; });
    return out;
  }

  // 一条路的音节编码（空格分隔）和 preedit（打的字母按音节切开，' 分隔）。
  void Describe(const Line& last, std::string* code, std::string* preedit) {
    std::vector<const Line*> chain;
    for (const Line* l = &last; l->prev_pos >= 0; l = &states[l->prev_pos][l->prev_idx]) chain.push_back(l);
    std::reverse(chain.begin(), chain.end());
    code->clear(); preedit->clear();
    std::vector<int> cuts;
    for (const Line* l : chain) {
      const std::string& key = *l->word.key;
      int n = (int)(key.size() / sizeof(int));
      for (int k = 0; k < n; ++k) {
        int id; memcpy(&id, key.data() + sizeof(int) * k, sizeof(int));
        if (!code->empty()) *code += ' ';
        *code += lex.table.syllables[id];
      }
      int start = l->prev_pos;
      if (start > 0) cuts.push_back(start);
      for (int k = 1; k < 64; ++k) if (l->word.cuts >> k & 1ull) cuts.push_back(start + k);
    }
    std::sort(cuts.begin(), cuts.end());
    int prev = 0;
    for (int c : cuts) {
      if (c <= prev || c >= L) continue;
      *preedit += input.substr(prev, c - prev); *preedit += '\'';
      prev = c;
    }
    *preedit += input.substr(prev);
  }

  // 强制解码：text 在当前音节格上的最好语法分（含末音节补全），拼不出返回 NaN。
  double Force(const std::string& text) {
    std::vector<size_t> off{0};
    for (size_t i = 0; i < text.size();) {
      unsigned char c = text[i];
      size_t n = c < 0x80 ? 1 : c < 0xE0 ? 2 : c < 0xF0 ? 3 : 4;
      i += n; off.push_back(i);
    }
    int n = (int)off.size() - 1;
    if (n == 0) return NAN;
    // best[p][ci]
    std::vector<std::vector<double>> best(L + 1, std::vector<double>(n + 1, -INFINITY));
    best[0][0] = 0;
    for (int p = 0; p < L; ++p) {
      bool any = false;
      for (int ci = 0; ci < n; ++ci) any = any || best[p][ci] > -INFINITY;
      if (!any) continue;
      std::vector<Word> comp;
      std::vector<int> code, cuts;
      CompDfs(p, p, code, cuts, comp);
      for (int ci = 0; ci < n; ++ci) {
      double base = best[p][ci];
      if (base == -INFINITY) continue;
      std::string ctx = text.substr(0, off[ci]);
      auto try_word = [&](const Word& w, int end) {
        int k = w.e->nchar;
        if (ci + k > n) return;
        if (text.compare(off[ci], off[ci + k] - off[ci], w.e->text) != 0) return;
        double g = base + w.e->w + Q(ctx, w.e->text, end == L);
        if (g > best[end][ci + k]) best[end][ci + k] = g;
      };
      for (int end = p + 1; end <= L; ++end) for (auto& w : Span(p, end)) try_word(w, end);
      for (auto& w : comp) try_word(w, L);
      }
    }
    double g = best[L][n];
    return g == -INFINITY ? NAN : g;
  }
};

extern "C" {

void QTDecoderDefaults(QTDecoderParams* p) {
  p->bmax = 50; p->bmin = 10; p->decay = 0.5;
  p->single = 20; p->multi = 8; p->topk = 32; p->compcap = 15; p->compk = 8;
}

QTDecoder* QTDecoderCreate(const char* table_path, const char* schema_path, char* error, size_t error_size) {
  auto fail = [&](const std::string& why) -> QTDecoder* {
    if (error && error_size) snprintf(error, error_size, "%s", why.c_str());
    return nullptr;
  };
  if (!table_path || !schema_path) return fail("args");
  auto* d = new (std::nothrow) QTDecoder();
  if (!d) return fail("memory");
  QTDecoderDefaults(&d->P);
  std::string why;
  if (!d->lex.Open(table_path, &why)) { delete d; return fail(why); }
  struct stat st;
  if (stat(schema_path, &st) != 0) { delete d; return fail("schema missing"); }
  auto* config = new (d->config_storage) rime::Config();
  std::ifstream schema(schema_path);
  if (!schema || !config->LoadFromStream(schema)) { delete d; return fail("schema"); }
  auto* component = new (d->component_storage) rime::OctagramComponent();
  d->gram = component->Create(config);
  if (!d->gram) { delete d; return fail("grammar"); }
  d->Reset();
  return d;
}

void QTDecoderFree(QTDecoder* d) { delete d; }  // Config / Octagram 实例不析构（没有导出的析构函数；进程里只建一次）

int QTDecoderRun(QTDecoder* d, const char* input, const QTDecoderParams* params, const char* const* lib, int nlib,
                 double* lib_g, const QTDecoderItem** items) {
  if (items) *items = nullptr;
  if (!d || !input || !params) return -1;
  std::string s(input);
  if (s.empty() || s.size() > 60) return -1;
  for (char c : s) if (c < 'a' || c > 'z') return -1;
  bool changed = params->bmax != d->P.bmax || params->bmin != d->P.bmin || params->decay != d->P.decay ||
                 params->single != d->P.single || params->multi != d->P.multi;
  if (changed) { d->lex.cache.clear(); d->lex.single = params->single; d->lex.multi = params->multi; d->P = *params; d->Reset(); }
  d->P = *params;
  d->SetInput(s);
  std::vector<Line> pool = d->Pool();
  if (pool.empty()) {
    for (int i = 0; i < nlib; ++i) if (lib_g) lib_g[i] = NAN;
    return -1;
  }
  d->out_text.assign(pool.size(), ""); d->out_code.assign(pool.size(), ""); d->out_preedit.assign(pool.size(), "");
  d->out_items.assign(pool.size(), QTDecoderItem{});
  for (size_t i = 0; i < pool.size(); ++i) {
    d->out_text[i] = pool[i].text;
    d->Describe(pool[i], &d->out_code[i], &d->out_preedit[i]);
  }
  for (size_t i = 0; i < pool.size(); ++i) {
    d->out_items[i] = {d->out_text[i].c_str(), d->out_code[i].c_str(), d->out_preedit[i].c_str(), pool[i].g, (int)i + 1,
                       pool[i].word.completion, pool[i].words};
  }
  for (int i = 0; i < nlib; ++i) {
    if (!lib_g) break;
    const char* t = lib && lib[i] ? lib[i] : "";
    // 在池子里的直接用池子的分（同一条最优路）。
    double g = NAN;
    for (auto& l : pool) if (l.text == t) { g = l.g; break; }
    lib_g[i] = std::isnan(g) ? d->Force(t) : g;
  }
  if (items) *items = d->out_items.data();
  return (int)pool.size();
}

void QTDecoderStats(const QTDecoder* d, long* cached, long* queries) {
  if (cached) *cached = d ? (long)d->lex.cache.size() : 0;
  if (queries) *queries = d ? d->queries : 0;
}

}  // extern "C"
