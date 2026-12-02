// #81 离线原型：在 librime 外自己做「音节格 + beam 搜索」拼整句，打分 = 词频 + 万象 octagram 语法分（直接调
// librime-octagram 导出的 Octagram::Query），最后对候选池用 #59 的 8MB 神经模型打分。只给评测用，不进产品。
//
// 用法：decoder <engine/share> <临时用户目录> [选项] < 输入
//   输入每行：上文 \t 拼音 \t 金标准(可空) \t librime 候选(\x1f 分隔，可空)
//   输出每行一个 JSON：候选池（每条：文字、语法分 g、神经分 n、来源）、金标准的强制解码分、每键耗时。
// 选项：--bmax 25 --bmin 5 --decay 0.5（beam 宽度：前宽后窄，第 k 个音节边界处宽 max(bmin, bmax - decay*k)）
//       --single 20（每个单音节编码留几个字）--multi 8（多音节编码留几个词）--topk 16（beam 出几条进池）
//       --libmax 4（librime 前几个全汉字候选并进池子）--compcap 40（末音节补全最多几个词）
//       --nbeam λ（beam 里每步也用神经剪枝，微信式；0 = 不用）--prefix（每键都输出一次池子，给前缀评测）--noneural
// 评估页用的参数：--bmax 50 --bmin 10 --topk 32 --compcap 15（见 docs/技术评估/81-整句多路解码.md）。
// 金标准只用来算诊断量（gold_g / gold_n），挑首选的规则（analyze.py）不看金标准。
#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <map>
#include <new>
#include <set>
#include <sstream>
#include <string>
#include <unordered_map>
#include <unordered_set>
#include <vector>
#include "rime_api.h"
extern "C" {
#include "neural/QTNeuralModel.h"
}

namespace rime {
class path : public std::filesystem::path { public: path(const char* s) : std::filesystem::path(s) {} };
class Config { public: Config(); bool LoadFromFile(const path&); };
class Octagram { public: double Query(const std::string&, const std::string&, bool); };
class OctagramComponent { public: OctagramComponent(); Octagram* Create(Config*); };
}  // namespace rime

using namespace std;
static double now_ms() { return chrono::duration<double, milli>(chrono::steady_clock::now().time_since_epoch()).count(); }

// ---------- utf8 ----------
static vector<string> chars_of(const string& s) {
  vector<string> out;
  for (size_t i = 0; i < s.size();) {
    unsigned char c = s[i];
    size_t n = c < 0x80 ? 1 : c < 0xE0 ? 2 : c < 0xF0 ? 3 : 4;
    out.push_back(s.substr(i, n)); i += n;
  }
  return out;
}
static string last_chars(const string& s, int n) {
  size_t i = s.size(); int k = 0;
  while (i > 0 && k < n) { --i; while (i > 0 && ((unsigned char)s[i] & 0xC0) == 0x80) --i; ++k; }
  return s.substr(i);
}
static bool all_hanzi(const string& s) {
  for (auto& c : chars_of(s)) if (c.size() != 3 || (unsigned char)c[0] < 0xE3 || (unsigned char)c[0] > 0xE9) return false;
  return !s.empty();
}

// ---------- 词典（直接读 quiet_lexicon 导入的 yaml；产品里会换成 librime 的 Memory / 原生词典查询）----------
struct Ent { float w; string text; int nchar; };
struct Lexicon {
  unordered_map<string, vector<Ent>> by_code;  // "wo xiang" -> 词
  unordered_set<string> syllables;
  unordered_map<string, vector<string>> longer;  // 音节的真前缀 -> 以它开头的更长音节（末音节补全用）
  unordered_map<string, vector<pair<string, double>>> readings;  // 字 -> (音节, 频率)
  int max_syl_len = 6;

  static void body_lines(const string& path, const function<void(const string&)>& f) {
    ifstream in(path); string line; bool body = false;
    while (getline(in, line)) {
      if (!body) { if (line == "...") body = true; continue; }
      if (line.empty() || line[0] == '#') continue;
      f(line);
    }
  }
  void add(const string& text, const string& code, double freq) {
    float w = (float)(log(max(freq, 1.0)) - log(1e8));
    by_code[code].push_back({w, text, (int)chars_of(text).size()});
  }
  void load(const string& share) {
    // 8105：字的读音（给只有「词\t频率」两列的表注音）
    body_lines(share + "/cn_dicts/8105.dict.yaml", [&](const string& line) {
      auto a = line.find('\t'); if (a == string::npos) return;
      auto b = line.find('\t', a + 1);
      string text = line.substr(0, a), code = line.substr(a + 1, b == string::npos ? string::npos : b - a - 1);
      double f = b == string::npos ? 0 : atof(line.c_str() + b + 1);
      readings[text].push_back({code, f});
      syllables.insert(code);
    });
    // librime 造词只用占该字总频率 ≥5% 的读音（EntryCollector 的做法）
    for (auto& [ch, rs] : readings) {
      double total = 0; for (auto& r : rs) total += r.second;
      vector<pair<string, double>> keep;
      for (auto& r : rs) if (total <= 0 || r.second >= 0.05 * total) keep.push_back(r);
      rs = keep;
    }
    const char* files[] = {"quiet_terms", "cn_dicts/8105", "cn_dicts/base", "cn_dicts/ext", "cn_dicts/tencent", "quiet_domain", "quiet_colloquial"};
    for (auto f : files) {
      body_lines(share + "/" + f + ".dict.yaml", [&](const string& line) {
        vector<string> col; size_t p = 0;
        while (true) { auto q = line.find('\t', p); col.push_back(line.substr(p, q == string::npos ? string::npos : q - p)); if (q == string::npos) break; p = q + 1; }
        if (col.size() >= 3 && !col[1].empty() && isalpha((unsigned char)col[1][0])) { add(col[0], col[1], atof(col[2].c_str())); return; }
        if (col.size() >= 2 && (col[1].empty() || isdigit((unsigned char)col[1][0]))) {
          double freq = col.size() >= 2 ? atof(col[1].c_str()) : 0;
          auto cs = chars_of(col[0]); if (cs.size() < 2 || cs.size() > 12) return;
          vector<string> codes{""};
          for (auto& c : cs) {
            auto it = readings.find(c); if (it == readings.end()) return;
            vector<string> next;
            for (auto& pre : codes) for (auto& r : it->second) if (next.size() < 8) next.push_back(pre.empty() ? r.first : pre + " " + r.first);
            codes.swap(next);
          }
          for (auto& code : codes) add(col[0], code, freq);
        }
      });
    }
  }
  void index_prefixes() {
    for (auto& s : syllables) for (size_t k = 1; k < s.size(); ++k) longer[s.substr(0, k)].push_back(s);
  }
  void prune(int single, int multi) {
    for (auto& [code, v] : by_code) {
      sort(v.begin(), v.end(), [](const Ent& a, const Ent& b) { return a.w > b.w; });
      vector<Ent> out; unordered_set<string> seen;
      int cap = code.find(' ') == string::npos ? single : multi;
      for (auto& e : v) { if ((int)out.size() >= cap) break; if (seen.insert(e.text).second) out.push_back(e); }
      v.swap(out);
    }
  }
  // 输入里的音节写法 -> 词典里的写法（lue/nue、jv/qv/xv/yv）
  string canon(const string& s) const {
    if (syllables.count(s)) return s;
    if ((s == "lue" || s == "nue")) { string t = s.substr(0, 1) + "ve"; if (syllables.count(t)) return t; }
    if (s.size() >= 2 && strchr("jqxy", s[0]) && s[1] == 'v') { string t = s; t[1] = 'u'; if (syllables.count(t)) return t; }
    return "";
  }
};

// ---------- 神经模型 ----------
struct Neural {
  QTNeuralModel* model = nullptr; unordered_map<string, int> vocab; int bos = 2, unk = 1;
  bool load(const string& dir) {
    char err[256] = {0};
    model = QTNeuralModelLoad((dir + "/lm_step.ort").c_str(), 6, 4, 64, 256, 256, err, sizeof err);
    if (!model) { fprintf(stderr, "neural: %s\n", err); return false; }
    ifstream in(dir + "/vocab.json"); stringstream ss; ss << in.rdbuf(); string s = ss.str();
    size_t p = s.find('['); int idx = 0;
    while ((p = s.find('"', p)) != string::npos) {
      string tok; ++p;
      while (p < s.size() && s[p] != '"') {
        if (s[p] == '\\') {
          ++p;
          if (s[p] == 'u') {
            unsigned cp = stoul(s.substr(p + 1, 4), nullptr, 16); p += 5;
            if (cp >= 0xD800 && cp < 0xDC00 && s[p] == '\\') { unsigned lo = stoul(s.substr(p + 2, 4), nullptr, 16); cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00); p += 6; }
            char buf[5] = {0};
            if (cp < 0x80) buf[0] = cp; else if (cp < 0x800) { buf[0] = 0xC0 | cp >> 6; buf[1] = 0x80 | (cp & 63); }
            else if (cp < 0x10000) { buf[0] = 0xE0 | cp >> 12; buf[1] = 0x80 | (cp >> 6 & 63); buf[2] = 0x80 | (cp & 63); }
            else { buf[0] = 0xF0 | cp >> 18; buf[1] = 0x80 | (cp >> 12 & 63); buf[2] = 0x80 | (cp >> 6 & 63); buf[3] = 0x80 | (cp & 63); }
            tok += buf; continue;
          }
          tok += s[p]; ++p; continue;
        }
        tok += s[p++];
      }
      ++p;
      if (!vocab.count(tok)) vocab[tok] = idx;
      ++idx;
      while (p < s.size() && (s[p] == ',' || s[p] == ' ' || s[p] == '\n')) ++p;
      if (p < s.size() && s[p] == ']') break;
    }
    return true;
  }
  int id(const string& c) const { auto it = vocab.find(c); return it == vocab.end() ? unk : it->second; }
  QTNeuralCache* context(const string& ctx) const {
    vector<int32_t> ids{bos};
    for (auto& c : chars_of(last_chars(ctx, 64))) ids.push_back(id(c));
    return QTNeuralContextCreate(model, ids.data(), (int)ids.size());
  }
  mutable int last_nodes = 0;
  vector<float> score(QTNeuralCache* cache, const vector<string>& texts) const {
    vector<vector<int32_t>> ids; vector<const int32_t*> ptr; vector<int> len;
    for (auto& t : texts) { vector<int32_t> v; for (auto& c : chars_of(t)) v.push_back(id(c)); ids.push_back(v); }
    for (auto& v : ids) { ptr.push_back(v.data()); len.push_back((int)v.size()); }
    vector<float> out(texts.size(), 0);
    if (!texts.empty()) QTNeuralScore(model, cache, ptr.data(), len.data(), (int)texts.size(), out.data(), &last_nodes);
    return out;
  }
};

// ---------- 解码器 ----------
struct Params { double bmax = 25, bmin = 5, decay = 0.5; int single = 20, multi = 8, topk = 16, maxwordsyl = 8, libmax = 4, compcap = 40; double nbeam = 0; bool prefix = false, neural = true; };
struct Word { int end; const Ent* e; bool completion; };
struct Line { double g; string text; int words, singles; size_t lastoff; };

struct Decoder {
  const Lexicon& lex; rime::Octagram* gram; const Params& P;
  const Neural* nn = nullptr; QTNeuralCache* cache = nullptr; double ms_nbeam = 0;
  string input; int L = 0;
  vector<vector<pair<int, string>>> syl;  // syl[p] = (终点, 规范音节)
  vector<vector<Line>> states;            // states[p] = 正好在 p 结束的路
  vector<int> boundary_rank;              // 第几个音节边界（beam 宽度用）
  long queries = 0;

  Decoder(const Lexicon& l, rime::Octagram* g, const Params& p) : lex(l), gram(g), P(p) {}
  double q(const string& ctx, const string& w, bool rear) { ++queries; return gram->Query(last_chars(ctx, 5), w, rear); }

  void reset() { input.clear(); L = 0; syl.assign(1, {}); states.assign(1, {}); states[0].push_back({0, "", 0, 0, 0}); boundary_rank.assign(1, 0); }

  // 从 p 出发、沿完整音节走、终点 == end 的词（end = 当前长度）；completion=true 时最后一个音节可以只打了开头
  void words_from(int p, int end, bool completion, vector<Word>& out) {
    // DFS 音节路径
    function<void(int, string, int)> go = [&](int pos, string code, int n) {
      if (n >= P.maxwordsyl) return;
      for (auto& [e, s] : syl[pos]) {
        string c = code.empty() ? s : code + " " + s;
        if (e == end) { auto it = lex.by_code.find(c); if (it != lex.by_code.end()) for (auto& w : it->second) out.push_back({end, &w, false}); }
        else if (e < end) go(e, c, n + 1);
      }
      if (completion && pos < end) {
        string tail = input.substr(pos, end - pos);
        if ((int)tail.size() <= lex.max_syl_len) {
          auto lt = lex.longer.find(tail);
          if (lt != lex.longer.end()) for (auto& s : lt->second) {
            string c = code.empty() ? s : code + " " + s;
            auto it = lex.by_code.find(c);
            if (it != lex.by_code.end()) for (auto& w : it->second) out.push_back({end, &w, true});
          }
        }
      }
    };
    go(p, "", 0);
  }

  int width(int p) const { return (int)max(P.bmin, P.bmax - P.decay * boundary_rank[p]); }

  void prune(int p) {
    auto& v = states[p];
    sort(v.begin(), v.end(), [](const Line& a, const Line& b) { return a.g > b.g; });
    if (P.nbeam > 0 && nn && cache && p > 0) {
      // 微信式：beam 里每条路也用神经模型打分（先按语法分取 2 倍宽，再按 语法分 + λ×神经总分 剪到宽度）
      double t0 = now_ms();
      vector<Line> top; unordered_set<string> seen;
      for (auto& l : v) { if ((int)top.size() >= 2 * width(p)) break; if (seen.insert(l.text).second) top.push_back(l); }
      vector<string> texts; for (auto& l : top) texts.push_back(l.text);
      auto ns = nn->score(cache, texts);
      vector<pair<double, int>> order;
      for (int i = 0; i < (int)top.size(); ++i) order.push_back({top[i].g + P.nbeam * ns[i] * chars_of(top[i].text).size(), i});
      sort(order.rbegin(), order.rend());
      vector<Line> out;
      for (auto& [sc, i] : order) { if ((int)out.size() >= width(p)) break; out.push_back(top[i]); }
      v.swap(out); ms_nbeam += now_ms() - t0;
      return;
    }
    vector<Line> out; unordered_set<string> seen;
    for (auto& l : v) { if ((int)out.size() >= width(p)) break; if (seen.insert(l.text).second) out.push_back(l); }
    v.swap(out);
  }

  void expand_into(int end, bool completion, vector<Line>& dst) {
    for (int p = 0; p < end; ++p) {
      if (states[p].empty()) continue;
      vector<Word> ws; words_from(p, end, completion, ws);
      if (completion) {
        ws.erase(remove_if(ws.begin(), ws.end(), [](const Word& w) { return !w.completion; }), ws.end());
        // 末音节补全只取词频最高的 compcap 个（「z」这种只打了声母的尾巴能连出几百个词）
        sort(ws.begin(), ws.end(), [](const Word& a, const Word& b) { return a.e->w > b.e->w; });
        if ((int)ws.size() > P.compcap) ws.resize(P.compcap);
      }
      for (auto& l : states[p]) for (auto& w : ws) {
        // 存的是不带句尾项的分；句尾（is_rear）在 pool() 里按当前长度补上，这样前面的状态可以跨键复用
        double g = l.g + w.e->w + q(l.text, w.e->text, completion);
        dst.push_back({g, l.text + w.e->text, l.words + 1, l.singles + (w.e->nchar == 1), completion ? string::npos : l.text.size()});
      }
    }
  }

  // 加一个字母：更新音节格；算出正好在新长度结束的路（只依赖前面已定的状态，所以是增量的）
  void push(char c) {
    input.push_back(c); ++L;
    syl.push_back({}); states.push_back({});
    for (int p = max(0, L - lex.max_syl_len); p < L; ++p) {
      string s = lex.canon(input.substr(p, L - p));
      if (!s.empty()) syl[p].push_back({L, s});
    }
    int rank = 0; for (int p = 0; p < L; ++p) rank += !states[p].empty();
    boundary_rank.push_back(rank);
    // 先把之前各位置剪好枝（在 p 结束的路此时已经齐了）
    for (int p = 0; p < L; ++p) if (!states[p].empty() && (int)states[p].size() > width(p)) prune(p);
    expand_into(L, false, states[L]);
    prune(L);
  }

  // 当前长度的整句池：完整音节路 + （前缀模式）末音节补全路
  vector<Line> pool() {
    vector<Line> v = states[L];
    for (auto& l : v) if (l.lastoff != string::npos) {
      string ctx = l.text.substr(0, l.lastoff), w = l.text.substr(l.lastoff);
      l.g += q(ctx, w, true) - q(ctx, w, false);
    }
    if (P.prefix) expand_into(L, true, v);
    sort(v.begin(), v.end(), [](const Line& a, const Line& b) { return a.g > b.g; });
    vector<Line> out; unordered_set<string> seen;
    for (auto& l : v) { if ((int)out.size() >= P.topk) break; if (seen.insert(l.text).second) out.push_back(l); }
    return out;
  }

  // 强制解码：给定文字在当前音节格上能拿到的最好语法分（拿不到 = 不在格里，返回 NAN）
  double force(const string& text) {
    auto cs = chars_of(text); int n = cs.size();
    vector<size_t> off(n + 1, 0); for (int i = 0; i < n; ++i) off[i + 1] = off[i] + cs[i].size();
    map<pair<int, int>, double> best; best[{0, 0}] = 0;
    for (int p = 0; p <= L; ++p) for (int ci = 0; ci <= n; ++ci) {
      auto it = best.find({p, ci}); if (it == best.end() || p == L) continue;
      double base = it->second; string ctx = text.substr(0, off[ci]);
      for (int end = p + 1; end <= L; ++end) {
        vector<Word> ws; words_from(p, end, P.prefix && end == L, ws);
        for (auto& w : ws) {
          int k = w.e->nchar; if (ci + k > n) continue;
          if (text.compare(off[ci], off[ci + k] - off[ci], w.e->text) != 0) continue;
          double g = base + w.e->w + q(ctx, w.e->text, end == L);
          auto key = make_pair(end, ci + k);
          auto jt = best.find(key); if (jt == best.end() || jt->second < g) best[key] = g;
        }
      }
    }
    auto it = best.find({L, n}); return it == best.end() ? NAN : it->second;
  }
};

static string jstr(const string& s) {
  string o = "\"";
  for (char c : s) { if (c == '"' || c == '\\') o += '\\'; if ((unsigned char)c < 0x20) { o += ' '; continue; } o += c; }
  return o + "\"";
}
static string jnum(double x) { if (std::isnan(x) || std::isinf(x)) return "null"; char b[32]; snprintf(b, sizeof b, "%.4f", x); return b; }

int main(int argc, char** argv) {
  if (argc < 3) { fprintf(stderr, "usage: decoder share userdir [options]\n"); return 2; }
  string share = argv[1]; Params P;
  for (int i = 3; i < argc; ++i) {
    string a = argv[i];
    auto num = [&]() { return atof(argv[++i]); };
    if (a == "--bmax") P.bmax = num(); else if (a == "--bmin") P.bmin = num(); else if (a == "--decay") P.decay = num();
    else if (a == "--single") P.single = num(); else if (a == "--multi") P.multi = num(); else if (a == "--topk") P.topk = num(); else if (a == "--libmax") P.libmax = num(); else if (a == "--nbeam") P.nbeam = num(); else if (a == "--compcap") P.compcap = num();
    else if (a == "--prefix") P.prefix = true; else if (a == "--noneural") P.neural = false;
  }
  RimeApi* api = rime_get_api();
  RIME_STRUCT(RimeTraits, traits);
  traits.shared_data_dir = argv[1]; traits.user_data_dir = argv[2]; traits.app_name = "rime.d81"; traits.min_log_level = 3;
  static const char* modules[] = {"default", "octagram", NULL}; traits.modules = modules;
  api->setup(&traits); api->initialize(&traits);
  alignas(64) static char cbuf[8192], kbuf[8192];
  auto* cfg = new (cbuf) rime::Config();
  if (!cfg->LoadFromFile(rime::path((share + "/quiet_pinyin.schema.yaml").c_str()))) { fprintf(stderr, "config\n"); return 3; }
  rime::Octagram* gram = (new (kbuf) rime::OctagramComponent())->Create(cfg);
  double t0 = now_ms();
  Lexicon lex; lex.load(share); lex.prune(P.single, P.multi); lex.index_prefixes();
  fprintf(stderr, "lexicon %zu codes, %zu syllables, %.0fms\n", lex.by_code.size(), lex.syllables.size(), now_ms() - t0);
  Neural nn; if (P.neural && !nn.load(share + "/quiet_neural")) return 4;

  static char buf[1 << 20];
  Decoder d(lex, gram, P);
  while (fgets(buf, sizeof buf, stdin)) {
    string line(buf); while (!line.empty() && (line.back() == '\n' || line.back() == '\r')) line.pop_back();
    vector<string> col; size_t p = 0;
    while (true) { auto q = line.find('\t', p); col.push_back(line.substr(p, q == string::npos ? string::npos : q - p)); if (q == string::npos) break; p = q + 1; }
    while (col.size() < 4) col.push_back("");
    string ctx = col[0], inp = col[1], gold = col[2];
    vector<string> lib; { size_t a = 0; string& s = col[3]; while (!s.empty()) { auto b = s.find('\x1f', a); lib.push_back(s.substr(a, b == string::npos ? string::npos : b - a)); if (b == string::npos) break; a = b + 1; } }
    // 前缀模式：col[3] 是每个前缀的 librime 候选，用 \x1e 分前缀
    QTNeuralCache* cache = P.neural ? nn.context(ctx) : nullptr;
    unordered_set<string> seen_prefix;
    d.reset(); d.nn = P.neural ? &nn : nullptr; d.cache = cache;
    string out = "{\"input\":" + jstr(inp) + ",\"steps\":[";
    vector<string> golds; if (P.prefix) { size_t a = 0; while (true) { auto b = gold.find('\x1e', a); golds.push_back(gold.substr(a, b == string::npos ? string::npos : b - a)); if (b == string::npos) break; a = b + 1; } }
    vector<string> libsets; if (P.prefix) { size_t a = 0; string s = col[3]; while (true) { auto b = s.find('\x1e', a); libsets.push_back(s.substr(a, b == string::npos ? string::npos : b - a)); if (b == string::npos) break; a = b + 1; } }
    for (int k = 0; k < (int)inp.size(); ++k) {
      double ta = now_ms();
      d.ms_nbeam = 0;
      d.push(inp[k]);
      bool emit = P.prefix || k + 1 == (int)inp.size();
      if (!emit) { out += "{\"ms\":" + jnum(now_ms() - ta) + ",\"ms_nbeam\":" + jnum(d.ms_nbeam) + "},"; continue; }
      auto lines = d.pool();
      double tb = now_ms();
      vector<string> libc;
      if (P.prefix) { string s = k < (int)libsets.size() ? libsets[k] : ""; size_t a = 0; while (!s.empty()) { auto b = s.find('\x1f', a); libc.push_back(s.substr(a, b == string::npos ? string::npos : b - a)); if (b == string::npos) break; a = b + 1; } }
      else libc = lib;
      // 池子 = beam 前 topk ∪ librime 前 4 个全汉字候选
      vector<string> texts; vector<double> gs; vector<int> brank, lrank, words, singles;
      for (int i = 0; i < (int)lines.size(); ++i) { texts.push_back(lines[i].text); gs.push_back(lines[i].g); brank.push_back(i + 1); lrank.push_back(0); words.push_back(lines[i].words); singles.push_back(lines[i].singles); }
      for (int i = 0, used = 0; i < (int)libc.size() && used < P.libmax; ++i) {
        if (!all_hanzi(libc[i])) continue; ++used;
        auto it = find(texts.begin(), texts.end(), libc[i]);
        if (it != texts.end()) { lrank[it - texts.begin()] = i + 1; continue; }
        texts.push_back(libc[i]); gs.push_back(d.force(libc[i])); brank.push_back(0); lrank.push_back(i + 1); words.push_back(0); singles.push_back(0);
      }
      double tc = now_ms();
      vector<float> ns = P.neural ? nn.score(cache, texts) : vector<float>(texts.size(), 0);
      double td = now_ms();
      // 估算「跨键复用神经缓存」能省多少：这一键的池子里，之前各键从没算过的前缀节点数
      int nodes = P.neural ? nn.last_nodes : 0, fresh = 0;
      for (auto& t : texts) { string pre; for (auto& c : chars_of(t)) { pre += c; if (seen_prefix.insert(pre).second) ++fresh; } }
      string g = P.prefix ? (k < (int)golds.size() ? golds[k] : "") : gold;
      double gforce = g.empty() ? NAN : d.force(g);
      double gn = (P.neural && !g.empty()) ? nn.score(cache, {g})[0] : NAN;  // 只给诊断：金标准的神经分
      out += "{\"ms\":" + jnum(tb - ta) + ",\"ms_nbeam\":" + jnum(d.ms_nbeam) + ",\"ms_neural\":" + jnum(td - tc) + ",\"nodes\":" + to_string(nodes) + ",\"fresh\":" + to_string(fresh) + ",\"gold_g\":" + jnum(gforce) + ",\"gold_n\":" + jnum(gn) + ",\"pool\":[";
      for (size_t i = 0; i < texts.size(); ++i)
        out += string(i ? "," : "") + "[" + jstr(texts[i]) + "," + jnum(gs[i]) + "," + jnum(ns[i]) + "," + to_string(brank[i]) + "," + to_string(lrank[i]) + "," + to_string(words[i]) + "," + to_string(singles[i]) + "]";
      out += "]},";
    }
    if (out.back() == ',') out.pop_back();
    out += "],\"queries\":" + to_string(d.queries) + "}";
    d.queries = 0;
    if (cache) QTNeuralCacheFree(cache);
    puts(out.c_str()); fflush(stdout);
  }
  return 0;
}
