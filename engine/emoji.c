// #42 Emoji 候选：真引擎验收（插第 2 位、微信代码、单字不给、关闭、不学习、首选不变）。
// 只用隔离的测试用户目录。用法：emoji <share> <user> <phase>
//   phase: accept | learn | top（从 stdin 读拼音，每行输出 TSV 对照）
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
#define MARK "\x1eQTE1\x1f"

typedef struct { char text[9][256]; char comment[9][512]; int count; } Page;

static void type(const char *s) {
  api->clear_composition(sid);
  for (; *s; ++s) api->process_key(sid, *s, 0);
}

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

// NULL = 当前要测的「开」模式（system / wechat）。
static const char *on_mode = "system";
static void mode(const char *value) { api->set_property(sid, "quiet_emoji_mode", value ? value : on_mode); }

static Page page_for(const char *input) { type(input); return first_page(); }

static void print_page(const char *label, Page page) {
  printf("  %s:", label);
  for (int i = 0; i < page.count; ++i) printf(" %s", page.text[i]);
  printf("\n");
}

static int has_marker(Page page) {
  for (int i = 0; i < page.count; ++i) if (strstr(page.comment[i], MARK)) return 1;
  return 0;
}

// 第 1 位不变，第 2 位是 expected（带宿主标记；微信代码的标记后面可能跟预览 Emoji），原第 2 位起顺延。
static void expect_second(const char *input, const char *expected_first, const char *expected) {
  mode("off");
  Page off = page_for(input);
  mode(NULL);
  Page on = page_for(input);
  CHECK(on.count >= 2 && !strcmp(on.text[0], expected_first), "%s first is %s, expected %s", input, on.text[0], expected_first);
  CHECK(on.count >= 2 && !strcmp(on.text[1], expected), "%s second is %s, expected %s", input, on.count >= 2 ? on.text[1] : "", expected);
  CHECK(on.count >= 2 && !strncmp(on.comment[1], MARK, strlen(MARK)), "%s emoji comment is not the host marker", input);
  CHECK(!strcmp(off.text[0], on.text[0]), "%s first changed: %s -> %s", input, off.text[0], on.text[0]);
  for (int i = 1; i + 1 < on.count && i < off.count; ++i)
    CHECK(!strcmp(off.text[i], on.text[i + 1]), "%s shifted %d: %s vs %s", input, i + 1, off.text[i], on.text[i + 1]);
  print_page(input, on);
}

static void expect_unchanged(const char *input) {
  mode("off");
  Page off = page_for(input);
  mode(NULL);
  Page on = page_for(input);
  CHECK(!has_marker(on), "%s got an emoji", input);
  CHECK(on.count == off.count, "%s page size changed", input);
  for (int i = 0; i < on.count && i < off.count; ++i)
    CHECK(!strcmp(on.text[i], off.text[i]), "%s changed at %d: %s -> %s", input, i + 1, off.text[i], on.text[i]);
  print_page(input, on);
}

static int index_of(const char *word) {
  RimeCandidateListIterator it = {0};
  int found = -1;
  if (api->candidate_list_begin(sid, &it)) {
    while (api->candidate_list_next(&it)) {
      if (!strcmp(it.candidate.text, word)) { found = it.index; break; }
      if (it.index > 50) break;
    }
    api->candidate_list_end(&it);
  }
  return found;
}

static void commit_word(const char *input, const char *word) {
  type(input);
  int at = index_of(word);
  CHECK(at >= 0, "%s: %s not offered", input, word);
  if (at < 0) return;
  CHECK(api->select_candidate(sid, (size_t)at), "select %s", word);
  RIME_STRUCT(RimeCommit, commit);
  int committed = api->get_commit(sid, &commit);
  CHECK(committed && !strcmp(commit.text, word), "commit %s", word);
  if (committed) api->free_commit(&commit);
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
  traits.app_name = "rime.quiettype-emoji-test";
  const char *modules[] = {"default", "lua", "octagram", "levers", NULL};
  traits.modules = modules;
  api->setup(&traits);
  api->initialize(&traits);
  if (api->start_maintenance(0)) api->join_maintenance_thread();
  sid = api->create_session();
  if (!sid || !api->select_schema(sid, "quiet_pinyin")) return 3;
  const char *phase = argv[3];
  // 宿主默认传的值（macOS 26.4+ 能显示 Emoji 17.0）。
  api->set_property(sid, "quiet_emoji_max_version", "17.0");

  if (!strcmp(phase, "accept")) {
    printf("system:\n");
    expect_second("weixiao", "微笑", "😊");
    expect_second("kaixin", "开心", "😄");
    expect_second("pingguo", "苹果", "🍎");
    // 单字、高频输入不受影响（单字不给表情）。
    const char *unchanged[] = {"shi", "de", "xiao", "wo", "ni", "le", "zai", "bu", "you", "ta", "s", "w"};
    for (size_t i = 0; i < sizeof unchanged / sizeof unchanged[0]; ++i) expect_unchanged(unchanged[i]);
    on_mode = "wechat";
    printf("wechat:\n");
    expect_second("weixiao", "微笑", "[微笑]");
    expect_second("pingguo", "苹果", "🍎");
    expect_second("ganga", "尴尬", "[尴尬]");
    // 11-05：微信代码的预览 Emoji 跟在标记后面（候选 text 仍是代码）；没配预览的代码只有标记。
    Page preview = page_for("weixiao");
    CHECK(preview.count >= 2 && !strcmp(preview.comment[1], MARK "😊"), "[微笑] preview: %s", preview.count >= 2 ? preview.comment[1] : "");
    preview = page_for("ganga");
    CHECK(preview.count >= 2 && !strcmp(preview.comment[1], MARK "😬"), "[尴尬] preview: %s", preview.count >= 2 ? preview.comment[1] : "");
    expect_second("liekai", "裂开", "[裂开]");
    preview = page_for("liekai");
    CHECK(preview.count >= 2 && !strcmp(preview.comment[1], MARK), "[裂开] has no preview: %s", preview.count >= 2 ? preview.comment[1] : "");
    preview = page_for("pingguo");
    CHECK(preview.count >= 2 && !strcmp(preview.comment[1], MARK), "system fallback has no preview");
    expect_unchanged("shi");
    // 关闭：完全没有表情。
    mode("off");
    Page page = page_for("weixiao");
    CHECK(!has_marker(page), "off still offers an emoji");
    api->set_property(sid, "quiet_emoji_mode", "");
    page = page_for("weixiao");
    CHECK(!has_marker(page), "empty mode still offers an emoji");
    // 老系统：Emoji 16 的 🫩 换成 😪。
    on_mode = "system";
    api->set_property(sid, "quiet_emoji_max_version", "15.1");
    mode(NULL);
    commit_word("kunle", "😪");
    api->set_property(sid, "quiet_emoji_max_version", "17.0");
  } else if (!strcmp(phase, "learn")) {
    // 选表情三次，再打 weixiao：第 1 位仍是「微笑」；用户词库里没有表情。
    mode(NULL);
    for (int i = 0; i < 3; ++i) commit_word("weixiao", "😊");
    on_mode = "wechat"; mode(NULL);
    for (int i = 0; i < 3; ++i) commit_word("weixiao", "[微笑]");
    on_mode = "system"; mode(NULL);
    Page page = page_for("weixiao");
    CHECK(!strcmp(page.text[0], "微笑") && !strcmp(page.text[1], "😊"), "after picking the emoji: %s %s", page.text[0], page.text[1]);
    print_page("weixiao after 6 emoji picks", page);
    // 选完表情，普通词照常学习。
    commit_word("weibo", "微波");
  } else if (!strcmp(phase, "top")) {
    // 每行：input \t off 首选 \t on 首选 \t on 第 2 位 \t 是否表情 \t off 前 4 \t on 去掉表情后的前 4
    char *line = NULL; size_t capacity = 0; ssize_t n;
    while ((n = getline(&line, &capacity, stdin)) > 0) {
      while (n > 0 && (line[n - 1] == '\n' || line[n - 1] == '\r')) line[--n] = 0;
      if (!n) continue;
      mode("off");
      Page off = page_for(line);
      mode(NULL);
      Page on = page_for(line);
      int emoji = on.count >= 2 && !strncmp(on.comment[1], MARK, strlen(MARK));
      printf("%s\t%s\t%s\t%s\t%d\t", line, off.count ? off.text[0] : "", on.count ? on.text[0] : "",
             on.count >= 2 ? on.text[1] : "", emoji);
      for (int i = 0; i < 4 && i < off.count; ++i) printf("%s%s", i ? "," : "", off.text[i]);
      printf("\t");
      for (int i = 0, shown = 0; i < on.count && shown < 4; ++i) {
        if (strstr(on.comment[i], MARK)) continue;
        printf("%s%s", shown++ ? "," : "", on.text[i]);
      }
      printf("\n");
    }
    free(line);
    api->clear_composition(sid);
    api->destroy_session(sid);
    api->finalize();
    return 0;
  } else {
    return 2;
  }
  api->clear_composition(sid);
  api->destroy_session(sid);
  export_dict(argv[2], phase);
  api->finalize();
  printf("emoji %s %s\n", phase, failures ? "FAIL" : "PASS");
  return failures ? 1 : 0;
}
