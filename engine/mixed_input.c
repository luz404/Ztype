// Native Rime contract: offline English, one-edit corrections, Chinese priority,
// and choosing Chinese + English segments within a single composition.
#define _POSIX_C_SOURCE 200809L
#include <rime_api.h>
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static RimeApi *api;
static RimeSessionId session;

static void type(const char *input) {
  for (const unsigned char *p = (const unsigned char *)input; *p; ++p)
    assert(api->process_key(session, *p, 0));
}

static void first_is(const char *expected, int correction) {
  RIME_STRUCT(RimeContext, context);
  assert(api->get_context(session, &context));
  if (!context.menu.num_candidates || strcmp(context.menu.candidates[0].text, expected)) {
    fprintf(stderr, "expected first %s, got %s\n", expected,
      context.menu.num_candidates ? context.menu.candidates[0].text : "<none>");
    abort();
  }
  if (correction) assert(context.menu.candidates[0].comment &&
                        strstr(context.menu.candidates[0].comment, "拼写纠错"));
  api->free_context(&context);
}

static void commit_is(const char *expected) {
  RIME_STRUCT(RimeCommit, commit);
  assert(api->get_commit(session, &commit));
  if (!commit.text || strcmp(commit.text, expected)) {
    fprintf(stderr, "expected commit %s, got %s\n", expected, commit.text ? commit.text : "<none>");
    abort();
  }
  api->free_commit(&commit);
  assert(!api->get_commit(session, &commit));
}

static int select_text(const char *expected) {
  RimeCandidateListIterator iterator = {0};
  size_t index = (size_t)-1;
  if (api->candidate_list_begin(session, &iterator)) {
    int limit = 2048;
    while (--limit && api->candidate_list_next(&iterator)) {
      if (iterator.candidate.text && !strcmp(iterator.candidate.text, expected)) {
        index = iterator.index;
        break;
      }
    }
    api->candidate_list_end(&iterator);
  }
  return index != (size_t)-1 && api->select_candidate(session, index);
}

int main(int argc, char **argv) {
  assert(argc == 3);
  api = rime_get_api();
  RIME_STRUCT(RimeTraits, traits);
  static const char *modules[] = {"default", "lua", "octagram", NULL};
  traits.shared_data_dir = argv[1];
  traits.user_data_dir = argv[2];
  traits.modules = modules;
  traits.app_name = "rime.quiettype-mixed-test";
  traits.min_log_level = 2;
  traits.log_dir = argv[2];
  api->setup(&traits);
  api->initialize(&traits);
  if (api->start_maintenance(True)) api->join_maintenance_thread();
  assert(api->find_module("lua"));
  session = api->create_session();
  assert(session && api->select_schema(session, "quiet_pinyin"));
  api->set_option(session, "ascii_mode", False);

  const char *cases[][2] = {
    {"obsidian", "Obsidian"}, {"github", "GitHub"}, {"chatgpt", "ChatGPT"},
    {"notion", "Notion"}, {"zhongwen", "中文"}, {"weibo", "微博"},
    {"weixin", "微信"}, {"shi", "是"}, {"shouji", "手机"}, {"hanguo", "韩国"},
    {"gongzuo", "工作"}, {"pingguo", "苹果"}, {"upzhu", "Up主"},
    {"zhuliren", "主理人"}, {"huorengan", "活人感"}
  };
  for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); ++i) {
    type(cases[i][0]);
    first_is(cases[i][1], 0);
    assert(api->process_key(session, ' ', 0));
    commit_is(cases[i][1]);
  }
  const char *typos[] = {"obsiadian", "obsdian", "obisidian", "obsidiqn", "obisdian"};
  for (size_t i = 0; i < sizeof(typos) / sizeof(typos[0]); ++i) {
    type(typos[i]);
    first_is("Obsidian", 1);
    assert(api->process_key(session, ' ', 0));
    commit_is("Obsidian");
  }
  type("obzzdian");
  assert(!select_text("Obsidian")); // Two substitutions are beyond this corrector.
  api->clear_composition(session);

  const char *mixed_inputs[] = {"woyongobsidian", "woyongobsiadian"};
  for (size_t i = 0; i < sizeof(mixed_inputs) / sizeof(mixed_inputs[0]); ++i) {
    type(mixed_inputs[i]);
    assert(select_text("我用"));
    RIME_STRUCT(RimeCommit, premature);
    assert(!api->get_commit(session, &premature));
    assert(select_text("Obsidian"));
    commit_is("我用Obsidian");
  }

  api->destroy_session(session);
  api->finalize();
  puts("PASS: offline English product casing, one-edit correction without aliases, Chinese priority, mixed phrase tables, hotword expansion, Chinese/English in one composition (native librime + Lua)");
  return 0;
}
