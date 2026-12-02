// #40 professional-domain dictionaries: always-on domain words and the
// default-off taxon-name switch (option quiet_taxonomy). Disposable profile.
#include <rime_api.h>
#include <stdio.h>
#include <string.h>

static RimeApi *api;
static int failures;
static void check(int ok, const char *label) {
  printf("%s %s\n", ok ? "PASS" : "FAIL", label);
  failures += !ok;
}
static void type(RimeSessionId s, const char *text) {
  api->clear_composition(s);
  for (const unsigned char *p = (const unsigned char *)text; *p; ++p) api->process_key(s, *p, 0);
}
// 1-based rank among the first `limit` candidates, 0 when absent.
static int rank_of(RimeSessionId s, const char *text, int limit) {
  RimeCandidateListIterator it = {0};
  int rank = 0;
  if (api->candidate_list_begin(s, &it)) {
    while (api->candidate_list_next(&it) && it.index < limit)
      if (!strcmp(it.candidate.text, text)) { rank = it.index + 1; break; }
    api->candidate_list_end(&it);
  }
  return rank;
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
  t.distribution_version = "0.10.0"; t.app_name = "rime.quiettype-domain-test";
  t.log_dir = argv[2]; t.min_log_level = 2;
  api->setup(&t); api->initialize(&t);
  if (api->start_maintenance(1)) api->join_maintenance_thread();
  RimeSessionId s = api->create_session();
  if (!s || !api->select_schema(s, "quiet_pinyin")) return 3;
  api->set_option(s, "ascii_mode", False);

  // Always-on domain words (user's acceptance words) are the first choice.
  type(s, "tierbotai"); check(rank_of(s, "替尔泊肽", 9) == 1, "tierbotai -> 替尔泊肽 first");
  type(s, "kabofenjing"); check(rank_of(s, "卡泊芬净", 9) == 1, "kabofenjing -> 卡泊芬净 (added bo reading)");

  // Taxon names: absent by default, on the first page once the option is on.
  type(s, "youke");
  check(rank_of(s, "鼬科", 100) == 0, "taxon name 鼬科 is off by default");
  api->clear_composition(s);
  api->set_option(s, "quiet_taxonomy", True);
  type(s, "youke");
  int youke = rank_of(s, "鼬科", 9);
  check(youke > 0, "option quiet_taxonomy shows 鼬科 on the first page");
  check(rank_of(s, "游客", 9) == 1, "common words stay ahead of taxon names");
  type(s, "leigongtengshu");
  check(rank_of(s, "雷公藤属", 9) == 1, "leigongtengshu -> 雷公藤属 first when enabled");
  api->process_key(s, ' ', 0);
  check(commit_is(s, "雷公藤属"), "taxon candidate commits its text");
  api->clear_composition(s);
  api->set_option(s, "quiet_taxonomy", False);
  type(s, "youke");
  check(rank_of(s, "鼬科", 100) == 0, "turning the option off hides taxon names again");
  api->clear_composition(s);
  api->destroy_session(s);
  api->finalize();
  return failures != 0;
}
