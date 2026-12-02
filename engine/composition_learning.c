// Contract test for segmentation and phrase learning in an isolated profile.
// "微驳" deliberately is not a bundled phrase: this tests learning new text,
// rather than only re-ranking a word already present in the static dictionary.
#include <rime_api.h>
#include <stdio.h>
#include <string.h>

static RimeApi *api;
static RimeSessionId session;
static int rank_of(const char *text) {
  RimeCandidateListIterator iter = {0};
  int result = -1;
  if (api->candidate_list_begin(session, &iter)) {
    while (api->candidate_list_next(&iter)) {
      if (strcmp(iter.candidate.text, text) == 0) {
        result = iter.index;
        break;
      }
      if (iter.index >= 5000) break;
    }
    api->candidate_list_end(&iter);
  }
  return result;
}
static int type(const char *input) {
  for (const char *p = input; *p; ++p)
    if (!api->process_key(session, *p, 0)) return 0;
  return 1;
}
static int select_text(const char *text) {
  int index = rank_of(text);
  return index >= 0 && api->select_candidate(session, (size_t)index);
}
static int expect_commit(const char *expected) {
  RIME_STRUCT(RimeCommit, commit);
  int found = api->get_commit(session, &commit);
  int passed = found && commit.text && strcmp(commit.text, expected) == 0;
  if (found) api->free_commit(&commit);
  return passed;
}
static int expect_no_commit(void) {
  RIME_STRUCT(RimeCommit, commit);
  if (!api->get_commit(session, &commit)) return 1;
  api->free_commit(&commit);
  return 0;
}
int main(int argc, char **argv) {
  if (argc != 4) return 2;
  const int train = strcmp(argv[3], "compose-train") == 0;
  const int verify = strcmp(argv[3], "compose-verify") == 0;
  const int split = strcmp(argv[3], "split-train") == 0;
  const int split_verify = strcmp(argv[3], "split-verify") == 0;
  const int adjacent = strcmp(argv[3], "adjacent-train") == 0;
  const int adjacent_verify = strcmp(argv[3], "adjacent-verify") == 0;
  if (!(train || verify || split || split_verify || adjacent || adjacent_verify)) return 2;
  api = rime_get_api();
  RIME_STRUCT(RimeTraits, traits);
  traits.shared_data_dir = argv[1];
  traits.user_data_dir = argv[2];
  traits.distribution_name = "QuietType Composition Learning Test";
  traits.distribution_code_name = "quiettype-composition-learning";
  traits.distribution_version = "0.4.0";
  traits.app_name = "rime.quiettype-composition-learning";
  traits.min_log_level = 2;
  traits.log_dir = argv[2];
  const char *modules[] = {"default", "lua", "octagram", NULL};
  traits.modules = modules;
  api->setup(&traits);
  api->initialize(&traits);
  if (api->start_maintenance(1)) api->join_maintenance_thread();
  session = api->create_session();
  if (!session || !api->select_schema(session, "quiet_pinyin")) return 3;
  api->set_option(session, "ascii_mode", False);

  int passed = type("weibo");
  int initial = rank_of("微驳");
  int prefix = rank_of("微");
  printf("%s: novel_phrase_rank=%d prefix_character_rank=%d\n",
         argv[3], initial + 1, prefix + 1);
  if (train || split || adjacent) passed &= initial < 0 && prefix >= 0;
  // #48: a phrase learned once is offered on the first page, after weibo's
  // common static words (微博 stays first), and at most 5th.
  if (verify || adjacent_verify) passed &= initial > 0 && initial <= 4;
  if (split_verify) passed &= initial < 0;
  if (train) {
    // Selecting a prefix must retain the unselected suffix and must not commit.
    passed &= select_text("微");
    passed &= expect_no_commit();
    passed &= api->get_input(session) &&
              strcmp(api->get_input(session), "weibo") == 0;
    passed &= rank_of("博") >= 0;
    passed &= select_text("驳");
    passed &= expect_commit("微驳");
    passed &= expect_no_commit();
  } else if (split || adjacent) {
    api->clear_composition(session);
    passed &= type("wei") && select_text("微") && expect_commit("微");
    passed &= type("bo") && select_text("驳") && expect_commit("驳");
    // Separate commits have no shared composition and do not create a phrase.
    if (adjacent) {
      // An application may confirm adjacent commits via its own client/caret
      // checks, then teach that phrase with a separate Rime session. This test
      // verifies only the engine mechanism, not those application safeguards.
      RimeSessionId typing_session = session;
      session = api->create_session();
      passed &= session && api->select_schema(session, "quiet_pinyin");
      api->set_option(session, "ascii_mode", False);
      passed &= type("wei'bo") && select_text("微") && expect_no_commit();
      passed &= select_text("驳") && expect_commit("微驳");
      api->destroy_session(session);
      session = typing_session;
      passed &= type("weibo") && rank_of("微驳") > 0 && rank_of("微驳") <= 4;
      api->clear_composition(session);
    }
  } else {
    api->clear_composition(session);
  }
  api->destroy_session(session);
  api->finalize();
  printf("%s %s\n", argv[3], passed ? "PASS" : "FAIL");
  return passed ? 0 : 1;
}
