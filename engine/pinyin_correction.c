// Native Chinese spelling correction and learning contract. Pass a disposable
// profile: train and verify run in separate processes, never the installed DB.
#define _POSIX_C_SOURCE 200809L
#include <rime_api.h>
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static RimeApi *api;
static RimeSessionId session;

static void type(const char *input) {
  api->clear_composition(session);
  for (const unsigned char *key = (const unsigned char *)input; *key; ++key)
    assert(api->process_key(session, *key, 0));
}

static int rank_of(const char *expected) {
  RimeCandidateListIterator iterator = {0};
  int rank = 0;
  if (api->candidate_list_begin(session, &iterator)) {
    while (iterator.index < 100 && api->candidate_list_next(&iterator)) {
      if (!strcmp(iterator.candidate.text, expected)) {
        rank = (int)iterator.index + 1;
        break;
      }
    }
    api->candidate_list_end(&iterator);
  }
  return rank;
}

static int require_rank(const char *input, const char *expected, int maximum) {
  type(input);
  int rank = rank_of(expected);
  if (!rank || rank > maximum) {
    fprintf(stderr, "%s: expected %s within first %d, got rank %d\n",
            input, expected, maximum, rank);
    abort();
  }
  return rank;
}

// #44: comment of the first candidate with this text (NULL when absent).
static char *comment_of(const char *input, const char *expected) {
  type(input);
  char *found = NULL;
  RimeCandidateListIterator iterator = {0};
  if (api->candidate_list_begin(session, &iterator)) {
    while (iterator.index < 100 && api->candidate_list_next(&iterator)) {
      if (!strcmp(iterator.candidate.text, expected)) {
        found = strdup(iterator.candidate.comment ? iterator.candidate.comment : "");
        break;
      }
    }
    api->candidate_list_end(&iterator);
  }
  if (!found) {
    fprintf(stderr, "%s: candidate %s missing\n", input, expected);
    abort();
  }
  return found;
}

// The host-only marker written by lua/quiet_correction_hint.lua.
static void require_hint(const char *input, const char *text, const char *hint) {
  char *comment = comment_of(input, text);
  if (strncmp(comment, "\x1eQTP1\t", 6) || !strstr(comment, hint) || !strchr(comment, '\x1f')) {
    fprintf(stderr, "%s/%s: expected correction hint %s, got [%s]\n", input, text, hint, comment);
    abort();
  }
  free(comment);
}

static void require_no_hint(const char *input, const char *text) {
  char *comment = comment_of(input, text);
  if (strstr(comment, "QTP1")) {
    fprintf(stderr, "%s/%s: unexpected correction hint [%s]\n", input, text, comment);
    abort();
  }
  free(comment);
}

static void commit_at(int rank, const char *expected) {
  assert(api->select_candidate(session, (size_t)rank - 1));
  RIME_STRUCT(RimeCommit, commit);
  assert(api->get_commit(session, &commit));
  if (!commit.text || strcmp(commit.text, expected)) {
    fprintf(stderr, "Expected one complete commit %s, got %s\n", expected,
            commit.text ? commit.text : "<none>");
    abort();
  }
  api->free_commit(&commit);
  assert(!api->get_commit(session, &commit));
}

int main(int argc, char **argv) {
  assert(argc == 4);
  int train = !strcmp(argv[3], "train");
  assert(train || !strcmp(argv[3], "verify"));
  api = rime_get_api();
  RIME_STRUCT(RimeTraits, traits);
  static const char *modules[] = {"default", "lua", "octagram", NULL};
  traits.shared_data_dir = argv[1];
  traits.user_data_dir = argv[2];
  traits.modules = modules;
  traits.app_name = "rime.quiettype-pinyin-correction-test";
  traits.min_log_level = 2;
  traits.log_dir = argv[2];
  api->setup(&traits);
  api->initialize(&traits);
  if (api->start_maintenance(True)) api->join_maintenance_thread();
  session = api->create_session();
  assert(session && api->select_schema(session, "quiet_pinyin"));
  api->set_option(session, "ascii_mode", False);

  if (train) {
    const char *exact[][2] = {
      {"pinyin", "拼音"}, {"weixin", "微信"}, {"weibo", "微博"},
      {"women", "我们"}, {"zhongguo", "中国"}, {"shurufa", "输入法"},
      {"erpu", "二铺"}, {"wuan", "武安"}, {"quna", "去哪"},
      {"huia", "会啊"}, {"x'ai", "喜爱"}, {"xi'an", "西安"},
      {"nue", "虐"}, {"lue", "略"}, {"obsidian", "Obsidian"},
      {"obsiadian", "Obsidian"}, {"meiyoufenxiwan", "没有分析完"},
      {"woxianzaiyongweixin", "我现在用微信"},
      {"zaihouxuancihoumianxianshiyingwen", "在候选词后面显示英文"},
    };
    for (size_t i = 0; i < sizeof(exact) / sizeof(exact[0]); ++i)
      require_rank(exact[i][0], exact[i][1], 1);

    // Exchange, same-row neighboring key, omitted noninitial key, and doubled
    // key errors across independent words. No production word-specific aliases.
    const char *typos[][2] = {
      {"pinyim", "拼音"}, {"pinyn", "拼音"}, {"piniyn", "拼音"},
      {"pinyiin", "拼音"}, {"hsurufa", "输入法"}, {"shurufs", "输入法"},
      {"wiexin", "微信"}, {"weixni", "微信"}, {"weixib", "微信"},
      {"womne", "我们"}, {"womem", "我们"}, {"woemn", "我们"},
      {"zhnogguo", "中国"}, {"zhongugo", "中国"}, {"zhonngguo", "中国"},
      {"meiyoufenxiwna", "没有分析完"}, {"meiyoufenxiwam", "没有分析完"},
    };
    for (size_t i = 0; i < sizeof(typos) / sizeof(typos[0]); ++i)
      require_rank(typos[i][0], typos[i][1], 9);

    // Choose an initially nondefault homophone via a typo. Its native code
    // must be learned as wei xin, not persisted as a fabricated typo alias.
    int initial = require_rank("weixin", "唯心", 9);
    assert(initial > 1);
    int corrected = require_rank("wiexin", "唯心", 9);
    commit_at(corrected, "唯心");
    // #48: chosen once, it stays behind weixin's common first four (微信 and the
    // reading alternatives 卫星 微型 微星) on place 5; after 3 picks it may lead.
    int once = require_rank("weixin", "唯心", 5);
    assert(once == 5);
    for (int pick = 1; pick < 3; ++pick) commit_at(require_rank("wiexin", "唯心", 9), "唯心");
  }

  // #44: candidates reached through a keyboard or reading correction carry the
  // canonical syllables for the host's pinyin row; clean spellings do not.
  // User's acceptance case: zhenji reaches 政绩 through the n/ng reading
  // correction on the first page; zhengji is its standard spelling (no hint).
  require_rank("zhenji", "政绩", 9);
  // #40: reading alternatives are placed by dictionary weight, not in fixed
  // slots 2-5, so the correct-spelling common words stay on top.
  require_rank("zhengji", "政绩", 3);
  require_rank("shiyan", "试验", 3);
  require_hint("zhenji", "政绩", "\t0\t6\tzhen'ji\tzheng'ji\t-\x1f");
  require_hint("zhenggji", "政绩", "\tzhengg'ji\tzheng'ji\t");
  require_hint("wiexin", "微信", "\t0\t6\twie'xin\twei'xin\t");
  require_hint("meiyoufenxiwna", "没有分析完", "\tmei'you'fen'xi'wna\tmei'you'fen'xi'wan\t");
  require_hint("zongguo", "中国", "\tzong'guo\tzhong'guo\t-\x1f");
  require_no_hint("weixin", "微信");
  require_no_hint("zhengji", "政绩");
  require_no_hint("zhengj", "政绩");
  require_no_hint("zhenji", "真迹");
  require_no_hint("lvse", "绿色");
  api->clear_composition(session);

  // Native user-dictionary learning survives both the typo path and restart.
  require_rank("weixin", "唯心", 1);
  require_rank("wiexin", "唯心", 9);
  // The host's existing exact-input recent-selection map restores immediate
  // typo preference without replacing the candidate or its native phonetics.
  api->set_property(session, "quiet_recent_choices", "wiexin\t唯心\n");
  int recent = require_rank("wiexin", "唯心", 1);
  commit_at(recent, "唯心");
  require_rank("weixin", "唯心", 1);
  api->set_property(session, "quiet_recent_choices", "");
  api->clear_composition(session);
  api->destroy_session(session);
  api->finalize();
  printf("PASS: pinyin correction %s, clean spellings, native commit/learning and exact-input recency, #44 correction hints\n", argv[3]);
  return 0;
}
