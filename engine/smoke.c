// Local engine contract test. No OS input-method installation or network access.
#include <rime_api.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static RimeApi *api;
static int failures;
static void check(int ok, const char *message) {
  printf("%s %s\n", ok ? "PASS" : "FAIL", message);
  if (!ok) failures++;
}
static void type(RimeSessionId session, const char *text) {
  api->clear_composition(session);
  for (const unsigned char *p = (const unsigned char *)text; *p; ++p)
    api->process_key(session, *p, 0);
}
static void show(RimeSessionId session, const char *input, const char *expected) {
  type(session, input);
  RIME_STRUCT(RimeContext, ctx);
  check(api->get_context(session, &ctx), input);
  printf("  preedit=%s page=%d count=%d\n", ctx.composition.preedit ? ctx.composition.preedit : "", ctx.menu.page_no, ctx.menu.num_candidates);
  int found = 0;
  for (int i = 0; i < ctx.menu.num_candidates; i++) {
    printf("  %d. %s\n", i + 1, ctx.menu.candidates[i].text);
    if (strcmp(ctx.menu.candidates[i].text, expected) == 0) found = 1;
  }
  check(ctx.menu.num_candidates >= 2, "multiple candidates");
  check(found, expected);
  api->free_context(&ctx);
}
int main(int argc, char **argv) {
  if (argc != 3) { fprintf(stderr, "usage: %s shared-data user-data\n", argv[0]); return 2; }
  api = rime_get_api();
  RIME_STRUCT(RimeTraits, traits);
  traits.shared_data_dir = argv[1];
  traits.user_data_dir = argv[2];
  traits.distribution_name = "QuietType";
  traits.distribution_code_name = "quiettype";
  traits.distribution_version = "0.1.0";
  traits.app_name = "rime.quiettype-smoke";
  traits.min_log_level = 2;
  traits.log_dir = "";
  const char *modules[] = {"default", "lua", "octagram", NULL};
  traits.modules = modules;
  api->setup(&traits);
  api->initialize(&traits);
  if (api->start_maintenance(1)) api->join_maintenance_thread();
  RimeSessionId session = api->create_session();
  check(session != 0, "session created");
  check(api->select_schema(session, "quiet_pinyin"), "quiet_pinyin selected");
  printf("librime %s\n", api->get_version());
  show(session, "nihao", "你好");
  show(session, "zhongguo", "中国");
  show(session, "xian", "先");
  check(api->process_key(session, 0xff56, 0), "PageDown handled");
  RIME_STRUCT(RimeContext, page);
  api->get_context(session, &page);
  check(page.menu.page_no == 1 && page.menu.num_candidates > 0, "second candidate page");
  api->free_context(&page);
  type(session, "nihao");
  check(api->select_candidate_on_current_page(session, 0), "select first candidate");
  RIME_STRUCT(RimeCommit, commit);
  check(api->get_commit(session, &commit), "commit available");
  check(commit.text && strcmp(commit.text, "你好") == 0, "commit text 你好");
  api->free_commit(&commit);
  type(session, "nihao");
  check(api->process_key(session, 0xff08, 0), "Backspace handled");
  check(strcmp(api->get_input(session), "niha") == 0, "Backspace removes one letter");
  check(api->process_key(session, 0xff1b, 0), "Escape handled");
  check(strcmp(api->get_input(session), "") == 0, "Escape clears composition");
  api->destroy_session(session);
  api->finalize();
  printf("RESULT %s (%d failures)\n", failures ? "FAIL" : "PASS", failures);
  return failures ? 1 : 0;
}
