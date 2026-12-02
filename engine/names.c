// #38 人名候选：插位、不抢整词、和纠错标记兼容、选中后学习（D1）、暂停学习不写库。
// 只用隔离的测试用户目录。用法：names <share> <user> <phase>
//   phase: offer | train | train-close | verify | paused | paused-schema | undo
#define _POSIX_C_SOURCE 200809L
#include <rime_api.h>
#include <rime_levers_api.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static RimeApi *api;
static RimeSessionId sid;
static int failures;

#define CHECK(cond, ...) do { if (!(cond)) { failures++; printf("FAIL: "); printf(__VA_ARGS__); printf("\n"); } } while (0)

static void type(const char *s) {
  api->clear_composition(sid);
  for (; *s; ++s) api->process_key(sid, *s, 0);
}

typedef struct { char text[9][256]; char comment[9][512]; int count; } Page;

static Page first_page(void) {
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
  return page;
}

static int rank(const char *word) {
  RimeCandidateListIterator it = {0};
  int found = -1;
  if (api->candidate_list_begin(sid, &it)) {
    while (api->candidate_list_next(&it)) {
      if (!strcmp(it.candidate.text, word)) { found = it.index; break; }
      if (it.index > 200) break;
    }
    api->candidate_list_end(&it);
  }
  return found;
}

static void print_page(const char *input) {
  Page page = first_page();
  printf("%s:", input);
  for (int i = 0; i < page.count; ++i) printf(" %s", page.text[i]);
  printf("\n");
}

static void select_word(const char *word) {
  int index = rank(word);
  CHECK(index >= 0, "%s not offered", word);
  if (index < 0) return;
  CHECK(api->select_candidate(sid, (size_t)index), "select %s", word);
  RIME_STRUCT(RimeCommit, commit);
  int committed = api->get_commit(sid, &commit);
  CHECK(committed && !strcmp(commit.text, word), "commit %s", word);
  if (committed) api->free_commit(&commit);
}

// 主路首选是整词时首屏不插：开 / 关人名候选，首屏逐个相同。
static void same_first_page(const char *input, const char *expected_first) {
  api->set_option(sid, "quiet_disable_names", True);
  type(input);
  Page off = first_page();
  api->set_option(sid, "quiet_disable_names", False);
  type(input);
  Page on = first_page();
  CHECK(on.count == off.count, "%s page size changed", input);
  for (int i = 0; i < on.count && i < off.count; ++i)
    CHECK(!strcmp(on.text[i], off.text[i]), "%s first page changed at %d: %s -> %s", input, i + 1, off.text[i], on.text[i]);
  CHECK(on.count && !strcmp(on.text[0], expected_first), "%s first is %s, expected %s", input, on.count ? on.text[0] : "", expected_first);
  print_page(input);
}

static void export_dict(const char *dir, const char *phase) {
  RimeModule *module = api->find_module("levers");
  RimeLeversApi *levers = (RimeLeversApi *)module->get_api();
  char path[4096];
  snprintf(path, sizeof path, "%s/%s.tsv", dir, phase);
  CHECK(levers->export_user_dict("quiet_pinyin", path) >= 0, "export user dict");
}

int main(int argc, char **argv) {
  if (argc != 4) return 2;
  api = rime_get_api();
  RIME_STRUCT(RimeTraits, traits);
  traits.shared_data_dir = argv[1];
  traits.user_data_dir = argv[2];
  traits.log_dir = argv[2];
  traits.min_log_level = 2;
  traits.app_name = "rime.quiettype-names-test";
  const char *modules[] = {"default", "lua", "octagram", "levers", NULL};
  traits.modules = modules;
  api->setup(&traits);
  api->initialize(&traits);
  if (api->start_maintenance(0)) api->join_maintenance_thread();
  char paused_schema[4096];
  snprintf(paused_schema, sizeof paused_schema, "%s/quiet_pinyin_paused.schema.yaml", argv[1]);
  api->deploy_schema(paused_schema);
  sid = api->create_session();
  if (!sid || !api->select_schema(sid, "quiet_pinyin")) return 3;
  const char *phase = argv[3];

  if (!strcmp(phase, "offer")) {
    // 首选是拼出来的句子：人名插在第 2、3 位，第 1 位不变。
    type("lizhenglin");
    Page page = first_page();
    int at = rank("李政霖");
    CHECK(at == 1 || at == 2, "lizhenglin: 李政霖 at %d, expected 2 or 3", at + 1);
    if (at >= 0 && at < page.count) {
      CHECK(strchr(page.comment[at], '\x1e') == NULL, "name candidate carries a correction marker");
      RIME_STRUCT(RimeContext, ctx);
      api->highlight_candidate(sid, (size_t)at);
      if (api->get_context(sid, &ctx)) {
        CHECK(ctx.composition.preedit && !strcmp(ctx.composition.preedit, "li'zheng'lin"),
              "preedit for highlighted name is %s", ctx.composition.preedit ? ctx.composition.preedit : "");
        api->free_context(&ctx);
      }
    }
    api->set_option(sid, "quiet_disable_names", True);
    type("lizhenglin");
    Page off = first_page();
    CHECK(rank("李政霖") < 0 || rank("李政霖") > 8, "names disabled but 李政霖 still on first page");
    CHECK(off.count && page.count && !strcmp(off.text[0], page.text[0]), "first candidate changed: %s -> %s", off.text[0], page.text[0]);
    api->set_option(sid, "quiet_disable_names", False);
    print_page("lizhenglin");
    // 用户自己打的分隔符：li'zheng'lin 一样出；fan'gan 之类切分不符的不出（表里没有就跳过）。
    type("li'zheng'lin");
    at = rank("李政霖");
    CHECK(at == 1 || at == 2, "li'zheng'lin: 李政霖 at %d", at + 1);
    // 多音姓、复姓。
    const char *cases[][2] = {{"zengzhilin", "曾志林"}, {"ouyangzihan", "欧阳子涵"}, {"zhaozhenlin", "赵振林"},
                              {"piaozhengmin", "朴正民"}};
    for (size_t i = 0; i < sizeof cases / sizeof cases[0]; ++i) {
      type(cases[i][0]);
      at = rank(cases[i][1]);
      CHECK(at >= 0 && at <= 8, "%s: %s at %d", cases[i][0], cases[i][1], at + 1);
      print_page(cases[i][0]);
    }
    // 首选是整词：首屏不变。
    same_first_page("zhangwei", "张伟");
    same_first_page("chenyixun", "陈奕迅");
    same_first_page("wangxiaoming", "王晓明");
    same_first_page("lijie", "理解");
    same_first_page("wangle", "忘了");
    same_first_page("zhoumoqu", "周末去");
    same_first_page("shanxiongxin", "单雄信");
  } else if (!strcmp(phase, "train")) {
    type("lizhenglin");
    select_word("李政霖");
    // 人名学习不能打乱主翻译器自己的学习事务：接着学一个普通词。
    type("weibo");
    select_word("微波");
  } else if (!strcmp(phase, "train-close")) {
    // 选完人名立刻结束会话：也要写进词库（会话结束时提交）。
    type("lizhenglin");
    select_word("李政霖");
  } else if (!strcmp(phase, "verify")) {
    type("lizhenglin");
    int at = rank("李政霖");
    CHECK(at == 0 || at == 1, "after learning 李政霖 at %d, expected 1 or 2", at + 1);
    print_page("lizhenglin");
    type("weibo");
    CHECK(rank("微波") >= 0, "微波 missing");
  } else if (!strcmp(phase, "paused")) {
    api->set_property(sid, "quiet_pause_learning", "1");
    type("lizhenglin");
    select_word("李政霖");
    type("lizhenglin");
    int at = rank("李政霖");
    CHECK(at == 1 || at == 2, "paused: 李政霖 moved to %d", at + 1);
  } else if (!strcmp(phase, "paused-schema")) {
    CHECK(api->select_schema(sid, "quiet_pinyin_paused"), "select paused schema");
    type("lizhenglin");
    select_word("李政霖");
  } else if (!strcmp(phase, "undo")) {
    // 上屏后马上退格：和主翻译器的学习一起撤销。
    type("lizhenglin");
    select_word("李政霖");
    api->process_key(sid, 0xff08, 0);
  } else {
    return 2;
  }
  api->clear_composition(sid);
  api->destroy_session(sid);
  export_dict(argv[2], phase);
  api->finalize();
  printf("names %s %s\n", phase, failures ? "FAIL" : "PASS");
  return failures ? 1 : 0;
}
