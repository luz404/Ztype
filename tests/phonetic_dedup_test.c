// Real native candidate objects and persistent learning, with disposable data.
#define _POSIX_C_SOURCE 200809L
#include <rime_api.h>
#include <rime_levers_api.h>
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static RimeApi *api;
static RimeSessionId session;

static void type(const char *input) {
  api->clear_composition(session);
  for (const char *p = input; *p; ++p) assert(api->process_key(session, *p, 0));
}

static int people_count(int *first_index) {
  RimeCandidateListIterator iterator = {0};
  int matches = 0;
  *first_index = -1;
  assert(api->candidate_list_begin(session, &iterator));
  while (api->candidate_list_next(&iterator) && iterator.index < 256) {
    if (!strcmp(iterator.candidate.text, "人民")) {
      if (*first_index < 0) *first_index = iterator.index;
      ++matches;
    }
  }
  api->candidate_list_end(&iterator);
  return matches;
}

static void select_people(int index) {
  assert(index >= 0 && api->select_candidate(session, index));
  RIME_STRUCT(RimeCommit, commit);
  assert(api->get_commit(session, &commit));
  assert(!strcmp(commit.text, "人民"));
  api->free_commit(&commit);
  assert(!api->get_commit(session, &commit));
}

int main(int argc, char **argv) {
  assert(argc == 4 && strstr(argv[2], "quiettype-phonetic-dedup."));
  api = rime_get_api();
  RIME_STRUCT(RimeTraits, traits);
  traits.shared_data_dir = argv[1]; traits.user_data_dir = argv[2];
  traits.log_dir = argv[2]; traits.min_log_level = 2;
  traits.app_name = "rime.quiettype-phonetic-dedup-test";
  const char *modules[] = {"default", "lua", "octagram", "levers", NULL};
  traits.modules = modules; api->setup(&traits); api->initialize(&traits);
  if (api->start_maintenance(False)) api->join_maintenance_thread();
  session = api->create_session(); assert(session);
  assert(api->select_schema(session, "quiet_pinyin"));
  int index = -1;
  if (!strcmp(argv[3], "train")) {
    type("renmin"); assert(people_count(&index) == 1);
    select_people(index);
  } else if (!strcmp(argv[3], "inspect") || !strcmp(argv[3], "verify")) {
    type("rengmin");
    int count = people_count(&index);
    RIME_STRUCT(RimeContext, context);
    assert(api->get_context(session, &context));
    assert(context.menu.num_candidates && !strcmp(context.menu.candidates[0].text, "仍民"));
    api->free_context(&context);
    printf("{\"phase\":\"%s\",\"input\":\"rengmin\",\"text\":\"人民\",\"matches\":%d,\"rank\":%d}\n", argv[3], count, index + 1);
    if (!strcmp(argv[3], "verify")) {
      assert(count == 1 && index < 9);
      select_people(index);
    }
  } else if (!strcmp(argv[3], "reopen")) {
    type("renmin"); assert(people_count(&index) == 1 && index == 0);
    type("rengmin"); assert(people_count(&index) == 1 && index < 9);
  } else return 2;
  api->clear_composition(session); api->destroy_session(session);
  RimeModule *module = api->find_module("levers"); assert(module);
  RimeLeversApi *levers = (RimeLeversApi *)module->get_api();
  char path[4096]; snprintf(path, sizeof(path), "%s/%s.tsv", argv[2], argv[3]);
  assert(levers->export_user_dict("quiet_pinyin", path) >= 0);
  api->finalize();
  printf("PASS %s\n", argv[3]);
  return 0;
}
