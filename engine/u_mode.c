// #43 u 模式：u + 部件拼音 / 笔画，英文和中英混合词不被吃掉。Disposable profile.
#include <rime_api.h>
#include <stdio.h>
#include <string.h>
#include <time.h>

static RimeApi *api;
static int failures;
static void check(int ok, const char *label) {
  printf("%s %s\n", ok ? "PASS" : "FAIL", label);
  failures += !ok;
}
static double now_ms(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return ts.tv_sec * 1000.0 + ts.tv_nsec / 1e6;
}
static double type(RimeSessionId s, const char *text) {
  api->clear_composition(s);
  double slowest = 0;
  for (const unsigned char *p = (const unsigned char *)text; *p; ++p) {
    double start = now_ms();
    api->process_key(s, *p, 0);
    RimeCandidateListIterator it = {0};
    if (api->candidate_list_begin(s, &it)) { api->candidate_list_next(&it); api->candidate_list_end(&it); }
    double spent = now_ms() - start;
    if (spent > slowest) slowest = spent;
  }
  return slowest;
}
// 1-based rank among the first `limit` candidates, 0 when absent; copies the comment.
static int rank_of(RimeSessionId s, const char *text, int limit, char *comment, size_t size) {
  RimeCandidateListIterator it = {0};
  int rank = 0;
  if (api->candidate_list_begin(s, &it)) {
    while (api->candidate_list_next(&it) && it.index < limit)
      if (!strcmp(it.candidate.text, text)) {
        rank = it.index + 1;
        if (comment) snprintf(comment, size, "%s", it.candidate.comment ? it.candidate.comment : "");
        break;
      }
    api->candidate_list_end(&it);
  }
  return rank;
}
static void list(RimeSessionId s, const char *input, int limit) {
  RimeCandidateListIterator it = {0};
  printf("  %s:", input);
  if (api->candidate_list_begin(s, &it)) {
    while (api->candidate_list_next(&it) && it.index < limit)
      printf(" %s%s%s", it.candidate.text, it.candidate.comment && *it.candidate.comment ? "/" : "",
             it.candidate.comment ? it.candidate.comment : "");
    api->candidate_list_end(&it);
  }
  printf("\n");
}
static int commit_is(RimeSessionId s, const char *text) {
  RIME_STRUCT(RimeCommit, c);
  if (!api->get_commit(s, &c)) return 0;
  int ok = c.text && !strcmp(c.text, text);
  api->free_commit(&c);
  return ok;
}

int main(int argc, char **argv) {
  if (argc != 3) return 2;
  api = rime_get_api();
  RIME_STRUCT(RimeTraits, t);
  const char *modules[] = {"default", "lua", "octagram", NULL};
  t.shared_data_dir = argv[1]; t.user_data_dir = argv[2]; t.modules = modules;
  t.distribution_name = "QuietType"; t.distribution_code_name = "quiettype";
  t.distribution_version = "0.11.0"; t.app_name = "rime.quiettype-u-mode-test";
  t.log_dir = argv[2]; t.min_log_level = 2;
  api->setup(&t); api->initialize(&t);
  if (api->start_maintenance(1)) api->join_maintenance_thread();
  RimeSessionId s = api->create_session();
  if (!s || !api->select_schema(s, "quiet_pinyin")) return 3;
  api->set_option(s, "ascii_mode", False);
  char comment[256];
  double slowest = 0, spent;

  // 拆字：部件拼音。第一位，注释是读音。
  // 垚 = 土土土：utututu 第一；Issue 里写的 ututu（u + 土土）完整匹配是 圭，垚 作为补全在首页。
  spent = type(s, "utututu"); slowest = spent > slowest ? spent : slowest; list(s, "utututu", 9);
  check(rank_of(s, "垚", 9, comment, sizeof comment) == 1, "utututu -> 垚 first");
  check(!strcmp(comment, "yáo"), "垚 comment is its reading yáo");
  type(s, "ututu"); list(s, "ututu", 9);
  check(rank_of(s, "垚", 9, NULL, 0) > 0, "ututu shows 垚 on the first page");
  check(rank_of(s, "圭", 9, NULL, 0) == 1, "ututu -> 圭 (土土) first");
  spent = type(s, "ushijiu"); slowest = spent > slowest ? spent : slowest; list(s, "ushijiu", 9);
  check(rank_of(s, "尻", 9, comment, sizeof comment) == 1, "ushijiu -> 尻 first");
  check(!strcmp(comment, "kāo"), "尻 comment kāo");
  // 笔画：h s p n z，d 当点按 n。
  spent = type(s, "uhspn"); slowest = spent > slowest ? spent : slowest; list(s, "uhspn", 9);
  check(rank_of(s, "木", 9, comment, sizeof comment) == 1, "uhspn -> 木 first");
  check(!strcmp(comment, "mù"), "木 comment mù");
  type(s, "uhspd"); check(rank_of(s, "木", 9, NULL, 0) == 1, "uhspd (d = n) also gives 木");
  type(s, "unns"); check(rank_of(s, "忄", 9, NULL, 0) > 0, "unns -> 忄");
  type(s, "udds"); check(rank_of(s, "忄", 9, NULL, 0) > 0, "udds -> 忄");
  type(s, "umumu"); check(rank_of(s, "林", 9, NULL, 0) > 0, "umumu (木木) shows 林 on the first page");
  type(s, "umumumu"); check(rank_of(s, "森", 9, NULL, 0) == 1, "umumumu -> 森 first");
  type(s, "uhs"); list(s, "uhs", 9); check(rank_of(s, "十", 9, NULL, 0) > 0, "uhs (stroke prefix) shows 十");

  // 英文、中英混合词不被吃掉：完整英文词排第一。
  spent = type(s, "user"); slowest = spent > slowest ? spent : slowest; list(s, "user", 9);
  check(rank_of(s, "user", 9, NULL, 0) == 1, "user -> English user first");
  type(s, "update"); list(s, "update", 9);
  check(rank_of(s, "update", 9, NULL, 0) == 1, "update -> English update first");
  type(s, "under"); check(rank_of(s, "under", 9, NULL, 0) == 1, "under -> English under first");
  type(s, "upan"); list(s, "upan", 9);
  check(rank_of(s, "U盘", 9, NULL, 0) == 1, "upan -> U盘 first");
  type(s, "uhspn"); check(rank_of(s, "木", 9, NULL, 0) == 1, "u-mode still first after English inputs");
  // 只打 u：一个提示候选，选它上屏 u。
  type(s, "u"); list(s, "u", 20);
  check(rank_of(s, "u", 9, NULL, 0) == 1, "lone u: the u-mode hint is first and commits u");
  api->process_key(s, ' ', 0); check(commit_is(s, "u"), "space on lone u commits u");
  // 选中上屏的是字本身。
  type(s, "utututu"); api->process_key(s, ' ', 0);
  check(commit_is(s, "垚"), "space commits 垚");
  // 普通拼音不受影响。
  type(s, "nihao"); check(rank_of(s, "你好", 9, NULL, 0) == 1, "nihao unchanged");
  type(s, "lvse"); check(rank_of(s, "绿色", 9, NULL, 0) == 1, "lvse unchanged");
  printf("slowest u-mode key: %.1f ms\n", slowest);
  check(slowest < 200, "u-mode keys stay responsive (< 200 ms)");
  api->clear_composition(s);
  api->destroy_session(s);
  api->finalize();
  printf("u mode %s (%d failures)\n", failures ? "FAIL" : "PASS", failures);
  return failures != 0;
}
