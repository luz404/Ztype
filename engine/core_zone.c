// #48 金刚区：每个输入的前 4 位留给常用字词，学过的字词选够 3 次才能进前 4。
// 只用隔离的测试用户目录，不碰真实词库。用法：core_zone <share> <user> [legacy|counts]
//   legacy：先导入一份旧用户词库（仕 只选过 1 次、但已在词库里），确认也照新规则排。
//   counts：用户真实数据的形状（仕 5 次、是 28 次）：够 3 次也不能超过选得更多的常用词。
#define _POSIX_C_SOURCE 200809L
#include <rime_api.h>
#include <rime_levers_api.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static RimeApi *api;
static RimeSessionId sid;
static int failures;

#define CHECK(cond, ...) do { if (!(cond)) { failures++; printf("FAIL: "); printf(__VA_ARGS__); printf("\n"); } \
                              else { printf("PASS: "); printf(__VA_ARGS__); printf("\n"); } } while (0)

typedef struct { char text[9][256]; char comment[9][512]; int count; } Page;

static void type(const char *s) {
  api->clear_composition(sid);
  for (; *s; ++s) api->process_key(sid, *s, 0);
}

static Page page_of(const char *input) {
  type(input);
  Page page = {0};
  RimeCandidateListIterator it = {0};
  if (api->candidate_list_begin(sid, &it)) {
    while (page.count < 9 && api->candidate_list_next(&it)) {
      snprintf(page.text[page.count], 256, "%s", it.candidate.text);
      snprintf(page.comment[page.count], 512, "%s", it.candidate.comment ? it.candidate.comment : "");
      page.count++;
    }
    api->candidate_list_end(&it);
  }
  printf("  %s:", input);
  for (int i = 0; i < page.count; ++i) printf(" %s", page.text[i]);
  printf("\n");
  return page;
}

// 1-based position on the current menu, 0 when absent from the first 300.
static int position(const char *word) {
  RimeCandidateListIterator it = {0};
  int found = 0;
  if (api->candidate_list_begin(sid, &it)) {
    while (api->candidate_list_next(&it)) {
      if (!strcmp(it.candidate.text, word)) { found = it.index + 1; break; }
      if (it.index > 300) break;
    }
    api->candidate_list_end(&it);
  }
  return found;
}

static int rank_in(const char *input, const char *word) {
  type(input);
  return position(word);
}

static int same_top4(Page a, Page b) {
  if (a.count < 4 || b.count < 4) return 0;
  for (int i = 0; i < 4; ++i) if (strcmp(a.text[i], b.text[i])) return 0;
  return 1;
}

// Select a word on the current menu; expect a commit of `commit` (NULL: no commit yet).
static void pick(const char *word, const char *commit) {
  int at = position(word);
  CHECK(at > 0, "offered %s", word);
  if (!at) return;
  api->select_candidate(sid, (size_t)at - 1);
  RIME_STRUCT(RimeCommit, c);
  int committed = api->get_commit(sid, &c);
  if (commit) CHECK(committed && !strcmp(c.text, commit), "commit %s", commit);
  else CHECK(!committed, "partial %s does not commit", word);
  if (committed) api->free_commit(&c);
}

static void choose(const char *input, const char *word) {
  type(input);
  pick(word, word);
}

int main(int argc, char **argv) {
  if (argc != 3 && argc != 4) return 2;
  int legacy = argc == 4 && !strcmp(argv[3], "legacy");
  int counts = argc == 4 && !strcmp(argv[3], "counts");
  if (argc == 4 && !legacy && !counts) return 2;
  api = rime_get_api();
  RIME_STRUCT(RimeTraits, traits);
  traits.shared_data_dir = argv[1];
  traits.user_data_dir = argv[2];
  traits.log_dir = argv[2];
  traits.min_log_level = 2;
  traits.app_name = "rime.quiettype-core-zone-test";
  const char *modules[] = {"default", "lua", "octagram", "levers", NULL};
  traits.modules = modules;
  api->setup(&traits);
  api->initialize(&traits);
  if (api->start_maintenance(0)) api->join_maintenance_thread();
  if (legacy) {
    // Old data: entries already in the user dictionary before #48, picked once
    // (仕, 凌) or 4 times (十). The import goes through the native user DB.
    char path[4096];
    snprintf(path, sizeof path, "%s/legacy.txt", argv[2]);
    FILE *file = fopen(path, "w");
    if (!file) return 4;
    fputs("仕\tshi\t1\n凌\tling\t1\n十\tshi\t4\n", file);
    fclose(file);
    RimeLeversApi *levers = (RimeLeversApi *)api->find_module("levers")->get_api();
    CHECK(levers->import_user_dict("quiet_pinyin", path) == 3, "imported 3 legacy entries");
  }
  if (counts) {
    char path[4096];
    snprintf(path, sizeof path, "%s/counts.txt", argv[2]);
    FILE *file = fopen(path, "w");
    if (!file) return 4;
    // shi: 仕 5, 是 28 (the user's data). ling: 凌 3, 令 3, 灵 0.
    fputs("仕\tshi\t5\n是\tshi\t28\n凌\tling\t3\n令\tling\t3\n", file);
    fclose(file);
    RimeLeversApi *levers = (RimeLeversApi *)api->find_module("levers")->get_api();
    CHECK(levers->import_user_dict("quiet_pinyin", path) == 4, "imported 4 counted entries");
  }
  sid = api->create_session();
  if (!sid || !api->select_schema(sid, "quiet_pinyin")) return 3;
  api->set_option(sid, "ascii_mode", False);

  if (legacy) {
    Page page = page_of("shi");
    CHECK(position("仕") == 5 && position("十") >= 1 && position("十") <= 4,
          "legacy 仕 (1 pick) 5th, 十 (4 picks) in the first 4");
    CHECK(!strcmp(page.text[0], "是") || !strcmp(page.text[0], "十"), "legacy shi first is 是 or 十: %s", page.text[0]);
    page = page_of("ling");
    CHECK(position("凌") == 5 && !strcmp(page.text[0], "令"), "legacy 凌 (1 pick) 5th, 令 first");
    api->clear_composition(sid);
    api->destroy_session(sid);
    api->finalize();
    printf("core zone legacy %s (%d failures)\n", failures ? "FAIL" : "PASS", failures);
    return failures ? 1 : 0;
  }

  if (counts) {
    type("shi");
    int shi = position("是"), shi4 = position("仕"), shi2 = position("时"), shi3 = position("事");
    CHECK(shi == 1 && shi4 == 2 && shi2 > shi4 && shi3 > shi4,
          "仕 5 picks / 是 28 picks: 是 first, 仕 second, ahead of the unpicked 时 事 (是 %d 仕 %d 时 %d 事 %d)",
          shi, shi4, shi2, shi3);
    page_of("shi");
    type("ling");
    int ling = position("令"), ling4 = position("凌");
    CHECK(ling == 1 && ling4 > 1 && ling4 <= 4,
          "凌 3 picks / 令 3 picks: equal count keeps 令 first, 凌 still in the first 4 (令 %d 凌 %d)", ling, ling4);
    page_of("ling");
    api->clear_composition(sid);
    api->destroy_session(sid);
    api->finalize();
    printf("core zone counts %s (%d failures)\n", failures ? "FAIL" : "PASS", failures);
    return failures ? 1 : 0;
  }

  // Cold profile: the static first pages.
  Page shi = page_of("shi"), ling = page_of("ling"), ang = page_of("ang");
  CHECK(!strcmp(shi.text[0], "是") && rank_in("shi", "仕") > 5, "cold shi starts with 是, 仕 not in the first 5");
  Page composed = page_of("lingshijie");
  CHECK(strcmp(composed.text[0], "凌仕杰") != 0, "cold lingshijie starts with the composed %s", composed.text[0]);
  int name_before = rank_in("lizhenglin", "李政霖");
  CHECK(name_before == 2 || name_before == 3, "cold lizhenglin: 李政霖 at %d (2-3)", name_before);

  // Host recent choices (quiet_recent_choices): fewer than 3 picks stay out of the first 4.
  api->set_property(sid, "quiet_recent_choices", "ling\t凌\n");
  Page page = page_of("ling");
  CHECK(same_top4(page, ling) && position("凌") == 5, "recent 凌 picked once (old 2-column record): first 4 unchanged, 凌 5th");
  api->set_property(sid, "quiet_recent_choices", "ling\t凌\t2\n");
  page = page_of("ling");
  CHECK(same_top4(page, ling) && position("凌") == 5, "recent 凌 picked twice: 凌 5th");
  api->set_property(sid, "quiet_recent_choices", "ling\t凌\t3\n");
  CHECK(rank_in("ling", "凌") == 1, "recent 凌 picked 3 times: first");
  api->set_property(sid, "quiet_recent_choices", "");

  // #45 English words follow the same rule.
  api->set_property(sid, "quiet_english_learned", "W\tshift\tshift\t2\t0\n");
  page = page_of("shi");
  CHECK(same_top4(page, shi) && position("shift") == 5, "English shift chosen twice: shi first 4 unchanged, shift 5th");
  api->set_property(sid, "quiet_english_learned", "W\tshift\tshift\t3\t0\n");
  CHECK(rank_in("shi", "shift") == 2, "English shift chosen 3 times: 2nd (#45 slot)");
  api->set_property(sid, "quiet_english_learned", "");

  // Rime user dictionary: 仕 once → 5th; 3 times → may enter the first 4.
  choose("shi", "仕");
  page = page_of("shi");
  CHECK(same_top4(page, shi) && position("仕") == 5, "仕 chosen once: shi first 4 unchanged (是 first), 仕 5th");
  choose("shi", "仕");
  CHECK(rank_in("shi", "仕") == 5, "仕 chosen twice: still 5th");
  choose("shi", "仕");
  int shi3 = rank_in("shi", "仕");
  CHECK(shi3 >= 1 && shi3 <= 4 && shi3 < position("时"), "仕 chosen 3 times: in the first 4 (at %d), ahead of the unpicked 时", shi3);

  choose("ling", "凌");
  page = page_of("ling");
  CHECK(same_top4(page, ling) && position("凌") == 5, "凌 chosen once: ling first 4 unchanged, 凌 5th");

  // ang's first four include reading alternatives (按 安 暗); a learned first
  // candidate must not shift them in front of 昂 (quiet_phonetic_merge).
  choose("ang", "肮");
  page = page_of("ang");
  CHECK(same_top4(page, ang) && position("肮") == 5, "肮 chosen once: ang first 4 unchanged (昂 按 安 暗), 肮 5th");

  // Fragment learning teaches 凌仕杰 in a separate session (as QTFragmentLearning
  // does after confirming the adjacent commits); the long input has no common
  // static word in its first 4 (令世界 / 零食界 are composed), so it leads at once.
  RimeSessionId typing = sid;
  sid = api->create_session();
  if (!sid || !api->select_schema(sid, "quiet_pinyin")) return 3;
  type("ling'shi'jie");
  pick("凌", NULL);
  pick("仕", NULL);
  pick("杰", "凌仕杰");
  api->destroy_session(sid);
  sid = typing;
  page = page_of("lingshijie");
  CHECK(!strcmp(page.text[0], "凌仕杰"), "lingshijie after learning 凌仕杰 once: first");
  page = page_of("ling");
  CHECK(same_top4(page, ling), "ling first 4 still unchanged after 凌仕杰");

  // A word chosen many times keeps its learned place; #44 hint still there.
  for (int i = 0; i < 5; ++i) choose("zhengji", "政绩");
  int zhengji = rank_in("zhengji", "政绩");
  CHECK(zhengji >= 1 && zhengji <= 3, "zhengji: 政绩 (chosen 5 times) at %d (<= 3)", zhengji);
  page = page_of("zhenji");
  int hinted = 0;
  for (int i = 0; i < page.count; ++i)
    if (!strcmp(page.text[i], "政绩") && strstr(page.comment[i], "\x1eQTP1") && strstr(page.comment[i], "zhen'ji\tzheng'ji"))
      hinted = 1;
  CHECK(hinted, "zhenji: 政绩 on the first page with the #44 correction marker");

  // #38 person name: a long input, not protected; one pick makes it first.
  choose("lizhenglin", "李政霖");
  CHECK(rank_in("lizhenglin", "李政霖") == 1, "lizhenglin after choosing 李政霖 once: first");

  api->clear_composition(sid);
  api->destroy_session(sid);
  api->finalize();
  printf("core zone %s (%d failures)\n", failures ? "FAIL" : "PASS", failures);
  return failures ? 1 : 0;
}
