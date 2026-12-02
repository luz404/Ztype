// Verify learned ranking survives process shutdown; only isolated test data.
#include <rime_api.h>
#include <stdio.h>
#include <string.h>

int main(int argc, char **argv) {
  if (argc != 4) return 2;
  int train = strcmp(argv[3], "train") == 0;
  RimeApi *api = rime_get_api();
  RIME_STRUCT(RimeTraits, traits);
  traits.shared_data_dir = argv[1];
  traits.user_data_dir = argv[2];
  traits.distribution_name = "QuietType";
  traits.distribution_code_name = "quiettype";
  traits.distribution_version = "0.1.0";
  traits.app_name = "rime.quiettype-learning-test";
  traits.min_log_level = 2;
  traits.log_dir = "";
  const char *modules[] = {"default", "lua", "octagram", NULL};
  traits.modules = modules;
  api->setup(&traits);
  api->initialize(&traits);
  if (api->start_maintenance(1)) api->join_maintenance_thread();
  RimeSessionId session = api->create_session();
  if (!session || !api->select_schema(session, "quiet_pinyin")) return 3;
  int failures = 0;
  for (int n = 0; n < (train ? 20 : 1); ++n) {
    api->clear_composition(session);
    for (const char *p = "weibo"; *p; ++p) api->process_key(session, *p, 0);
    RIME_STRUCT(RimeContext, ctx);
    if (!api->get_context(session, &ctx)) return 4;
    int target = -1;
    RimeCandidateListIterator iter = {0};
    if (api->candidate_list_begin(session, &iter)) {
      while (api->candidate_list_next(&iter)) {
        if (strcmp(iter.candidate.text, "微波") == 0) { target = iter.index; break; }
        if (iter.index >= 100) break;
      }
      api->candidate_list_end(&iter);
    }
    if (n == 0) {
      printf("%s: first=%s target_rank=%d\n", train ? "BEFORE_TRAIN" : "AFTER_RESTART", ctx.menu.candidates[0].text, target + 1);
      if (train && target <= 0) failures++;
      if (!train && target != 0) failures++;
    }
    api->free_context(&ctx);
    if (!train) break;
    if (target < 0 || !api->select_candidate(session, (size_t)target)) return 5;
    RIME_STRUCT(RimeCommit, commit);
    if (!api->get_commit(session, &commit) || !commit.text || strcmp(commit.text, "微波") != 0) return 6;
    api->free_commit(&commit);
  }
  api->destroy_session(session);
  api->finalize();
  printf("%s %s\n", train ? "TRAIN_20_COMMITS" : "PERSISTED_RANK", failures ? "FAIL" : "PASS");
  return failures ? 1 : 0;
}
