// #54 更多模糊音：f/h、r/l、huang/wang 默认关，开了才在首页出词。真引擎、隔离目录。
#define _POSIX_C_SOURCE 200809L
#include <rime_api.h>
#include <assert.h>
#include <stdio.h>
#include <string.h>

static RimeApi *api;
static RimeSessionId session;

static void type(const char *input) {
  api->clear_composition(session);
  for (const char *p = input; *p; ++p) assert(api->process_key(session, *p, 0));
}

// 返回 text 在候选里的位置（0 起），没有返回 -1；只看前 256 个。
static int rank_of(const char *input, const char *text) {
  type(input);
  RimeCandidateListIterator iterator = {0};
  int found = -1;
  if (api->candidate_list_begin(session, &iterator)) {
    while (api->candidate_list_next(&iterator) && iterator.index < 256)
      if (!strcmp(iterator.candidate.text, text)) { found = iterator.index; break; }
    api->candidate_list_end(&iterator);
  }
  api->clear_composition(session);
  return found;
}

static void set_all(Bool fh, Bool rl, Bool hw) {
  api->set_option(session, "quiet_fuzzy_fh", fh);
  api->set_option(session, "quiet_fuzzy_rl", rl);
  api->set_option(session, "quiet_fuzzy_huangwang", hw);
}

int main(int argc, char **argv) {
  assert(argc == 3 && strstr(argv[2], "quiettype-fuzzy-more."));
  api = rime_get_api();
  RIME_STRUCT(RimeTraits, traits);
  traits.shared_data_dir = argv[1]; traits.user_data_dir = argv[2];
  traits.log_dir = argv[2]; traits.min_log_level = 2;
  traits.app_name = "rime.quiettype-fuzzy-more-test";
  const char *modules[] = {"default", "lua", "octagram", NULL};
  traits.modules = modules; api->setup(&traits); api->initialize(&traits);
  if (api->start_maintenance(False)) api->join_maintenance_thread();
  session = api->create_session(); assert(session);
  assert(api->select_schema(session, "quiet_pinyin"));
  struct { const char *input, *text; int group; } cases[] = {
    {"huiji", "飞机", 0}, {"lanhou", "然后", 1}, {"wangjin", "黄金", 2},
  };
  // 默认（宿主没设选项）= 关：三组都不出。
  for (size_t i = 0; i < sizeof cases / sizeof *cases; ++i) if (cases[i].group >= 0) {
    int rank = rank_of(cases[i].input, cases[i].text);
    printf("{\"state\":\"default-off\",\"input\":\"%s\",\"rank\":%d}\n", cases[i].input, rank + 1);
    assert(rank < 0);
  }
  // 一组一组开：只有自己那组出，而且在首页（前 9）。
  for (int group = 0; group < 3; ++group) {
    set_all(group == 0, group == 1, group == 2);
    for (size_t i = 0; i < sizeof cases / sizeof *cases; ++i) if (cases[i].group >= 0) {
      int rank = rank_of(cases[i].input, cases[i].text);
      printf("{\"state\":\"group-%d-on\",\"input\":\"%s\",\"rank\":%d}\n", group, cases[i].input, rank + 1);
      if (cases[i].group == group) assert(rank >= 0 && rank < 9);
      else assert(rank < 0);
    }
  }
  // 老三组全关、新三组全开：新三组照样生效，老的（zhenji → 政绩前后鼻音）不出。
  api->set_option(session, "quiet_disable_nasal", True);
  api->set_option(session, "quiet_disable_retroflex", True);
  api->set_option(session, "quiet_disable_nl", True);
  set_all(True, True, True);
  assert(rank_of("huiji", "飞机") >= 0 && rank_of("wangjin", "黄金") >= 0 && rank_of("lanhou", "然后") >= 0);
  assert(rank_of("zhenji", "政绩") < 0);
  // 老三组默认开不受影响。
  api->set_option(session, "quiet_disable_nasal", False);
  int nasal = rank_of("zhenji", "政绩");
  printf("{\"state\":\"nasal-on\",\"input\":\"zhenji\",\"rank\":%d}\n", nasal + 1);
  assert(nasal >= 0 && nasal < 9);
  // 正确拼音的首选不被模糊音抢走。
  RIME_STRUCT(RimeContext, context);
  type("feiji"); assert(api->get_context(session, &context));
  assert(context.menu.num_candidates && !strcmp(context.menu.candidates[0].text, "飞机"));
  api->free_context(&context);
  type("huangjin"); assert(api->get_context(session, &context));
  assert(context.menu.num_candidates && !strcmp(context.menu.candidates[0].text, "黄金"));
  api->free_context(&context);
  api->clear_composition(session); api->destroy_session(session); api->finalize();
  puts("PASS #54 f/h、r/l、huang/wang default off, each group on its own switch, old groups unchanged");
  return 0;
}
