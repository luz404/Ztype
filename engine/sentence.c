// Whole-sentence disambiguation and native selection, isolated profiles only.
#include <rime_api.h>
#include <stdio.h>
#include <string.h>

static int query(RimeApi *api, RimeSessionId session, const char *input,
                 const char *expected, int expected_rank, int commit) {
  api->clear_composition(session);
  for (const char *p = input; *p; ++p)
    if (!api->process_key(session, *p, 0)) return 1;
  int rank = -1;
  RimeCandidateListIterator iter = {0};
  if (api->candidate_list_begin(session, &iter)) {
    while (api->candidate_list_next(&iter)) {
      if (!strcmp(iter.candidate.text, expected)) { rank = iter.index; break; }
      if (iter.index >= 100) break;
    }
    api->candidate_list_end(&iter);
  }
  int bad = rank != expected_rank;
  printf("SENTENCE %s => %s rank=%d %s\n", input, expected, rank + 1,
         bad ? "FAIL" : "PASS");
  if (!bad && commit) {
    if (!api->select_candidate(session, (size_t)rank)) return 1;
    RIME_STRUCT(RimeCommit, result);
    if (!api->get_commit(session, &result)) return 1;
    bad = !result.text || strcmp(result.text, expected);
    api->free_commit(&result);
    RIME_STRUCT(RimeCommit, duplicate);
    if (api->get_commit(session, &duplicate)) {
      bad = 1;
      api->free_commit(&duplicate);
    }
  }
  return bad;
}

int main(int argc, char **argv) {
  if (argc != 4) return 2;
  int train = !strcmp(argv[3], "train");
  RimeApi *api = rime_get_api();
  RIME_STRUCT(RimeTraits, traits);
  traits.shared_data_dir = argv[1];
  traits.user_data_dir = argv[2];
  traits.distribution_name = "QuietType";
  traits.distribution_code_name = "quiettype";
  traits.distribution_version = "0.6.0";
  traits.app_name = "rime.quiettype-sentence-test";
  traits.min_log_level = 2;
  const char *modules[] = {"default", "lua", "octagram", NULL};
  traits.modules = modules;
  api->setup(&traits);
  api->initialize(&traits);
  if (!api->find_module("octagram")) return 3;
  if (api->start_maintenance(False)) api->join_maintenance_thread();
  RimeSessionId session = api->create_session();
  if (!session || !api->select_schema(session, "quiet_pinyin")) return 4;
  RimeConfig config = {0};
  char language[80] = {0};
  if (!api->schema_open("quiet_pinyin", &config)) return 5;
  int model_ok = api->config_get_string(&config, "grammar/language", language, sizeof(language)) &&
                 !strcmp(language, "wanxiang-lts-zh-hans");
  api->config_close(&config);
  if (!model_ok) return 6;
  int bad = 0;
  bad += query(api, session, "meifenxiwan", "没分析完", 0, train);
  bad += query(api, session, "wozhuzailiwu", "我住在里屋", 0, 0);
  bad += query(api, session, "woyijingfenxiwanle", "我已经分析完了", 0, 0);
  bad += query(api, session, "wozhuzailimian", "我住在里面", 0, 0);
  // The language model is fallible: users must be able to choose an alternative,
  // and that real selection must survive shutdown with its native pinyin code.
  bad += query(api, session, "mingtianzaoshangjiudiankaishi", "明天早上九点开始",
               train ? 1 : 0, train);
  api->clear_composition(session);
  api->destroy_session(session);
  api->finalize();
  printf("SENTENCE_%s %s\n", train ? "TRAIN" : "RESTART", bad ? "FAIL" : "PASS");
  return bad ? 1 : 0;
}
