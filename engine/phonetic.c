// Bounded pronunciation fallback, native selection and exactly-once learning.
// Use a disposable profile; no installed database is ever opened by this test.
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
  for (const unsigned char *p=(const unsigned char *)input; *p; ++p)
    assert(api->process_key(session, *p, 0));
}
static int rank_of(const char *text) {
  RimeCandidateListIterator iterator={0};
  int rank=0;
  if (api->candidate_list_begin(session,&iterator)) {
    while (api->candidate_list_next(&iterator) && iterator.index < 256) {
      if (!strcmp(iterator.candidate.text,text)) { rank=(int)iterator.index+1; break; }
    }
    api->candidate_list_end(&iterator);
  }
  return rank;
}
static int require(const char *input,const char *text,int maximum) {
  type(input);
  int rank=rank_of(text);
  if (!rank || rank>maximum) {
    fprintf(stderr,"%s: expected %s within %d, got %d\n",input,text,maximum,rank);
    abort();
  }
  return rank;
}
static void select_text(const char *text,int commits) {
  int rank=rank_of(text);assert(rank>0 && rank<=256);
  assert(api->select_candidate(session,(size_t)rank-1));
  RIME_STRUCT(RimeCommit,commit);
  if (!commits) { assert(!api->get_commit(session,&commit)); return; }
  assert(api->get_commit(session,&commit));
  if (!commit.text || strcmp(commit.text,text)) {
    fprintf(stderr,"Unexpected commit: wanted %s, got %s\n",text,commit.text?commit.text:"<none>");
    abort();
  }
  api->free_commit(&commit);
  assert(!api->get_commit(session,&commit));
}
static void check_export(const char *profile) {
  RimeModule *module=api->find_module("levers");
  assert(module && module->get_api);
  RimeLeversApi *levers=(RimeLeversApi *)module->get_api();
  char path[4096];snprintf(path,sizeof(path),"%s/phonetic-test-export.txt",profile);
  assert(levers->export_user_dict("quiet_pinyin",path)>0);
  FILE *file=fopen(path,"r");assert(file);
  const char *expected[]={"龙塘\tlong tang\t3\n", "出租车\tchu zu che\t1\n",
                         "威信\twei xin\t3\n", "我想坐出租车\two xiang zuo chu zu che\t1\n"};
  int found[4]={0};char line[4096];
  while (fgets(line,sizeof(line),file)) {
    for (size_t i=0;i<4;++i) if (!strcmp(line,expected[i])) ++found[i];
    // A pronunciation variation must never become a fabricated dictionary code.
    assert(!strstr(line,"\tnong tang\t"));
    assert(!strstr(line,"\tchu zhu che\t"));
  }
  fclose(file);
  for (size_t i=0;i<4;++i) {
    if (found[i]!=1) {fprintf(stderr,"Missing exactly-once canonical entry: %s",expected[i]);abort();}
  }
}
int main(int argc,char **argv) {
  assert(argc==4);
  int train=!strcmp(argv[3],"train");assert(train || !strcmp(argv[3],"verify"));
  api=rime_get_api();
  RIME_STRUCT(RimeTraits,traits);
  const char *modules[]={"default","lua","octagram","levers",NULL};
  traits.shared_data_dir=argv[1];traits.user_data_dir=argv[2];
  traits.log_dir=argv[2];traits.min_log_level=2;
  traits.modules=modules;traits.app_name="rime.quiettype-phonetic-test";
  api->setup(&traits);api->initialize(&traits);
  if (api->start_maintenance(False)) api->join_maintenance_thread();
  session=api->create_session();assert(session && api->select_schema(session,"quiet_pinyin"));
  api->set_option(session,"ascii_mode",False);
  if (train) {
    // 不开读音纠偏时本来的首选：chuzhuche 原来是整句「出驻车」；0.16 的 #74 把已是完整音节、又是更长音节
    // 开头的末段（che → cheng）按补全排，首选变成「除主城」（分数 -20.1 比 -26.1 高出 4 以上）。这里只守
    // 「读音纠偏不抢首选」：出租车照旧第 2（下面），不管首选是哪条拼凑句。
    const char *normal[][2]={
      {"nongtang","浓汤"},{"longtang","弄堂"},{"chuzhuche","除主城"},
      {"chuzuche","出租车"},{"shousuo","收缩"},{"lanjing","蓝鲸"},
      {"lanlu","拦路"},{"chai","拆"},{"si","死"},{"n","你"},
      {"dingge","定格"},{"zihan","自汗"},{"minzutuanjie","民族团结"},
      {"yingyezhizhao","营业执照"},{"wushijingshen","务实精神"},
      {"qingnizizhong","请你自重"},{"yihangshilie","一行十列"},
      {"linqiao","林桥"},{"nihaijidezhegemingzima","你还记得这个名字吗"},
      {"weixin","微信"},{"obsidian","Obsidian"},{"wiexin","微信"}
    };
    for (size_t i=0;i<sizeof(normal)/sizeof(normal[0]);++i) require(normal[i][0],normal[i][1],1);
    const char *variants[][2]={
      {"nongtang","弄堂"},{"chuzhuche","出租车"},{"cuzhuche","出租车"},
      {"zongguo","中国"},{"changuan","参观"},{"sanshui","山水"},
      {"shousuo","搜索"},{"lanjing","南京"},{"liunai","牛奶"},
      {"chongqian","从前"},{"zhuoyong","作用"},{"zuyin","注音"}
    };
    for (size_t i=0;i<sizeof(variants)/sizeof(variants[0]);++i) require(variants[i][0],variants[i][1],9);
    assert(require("nongtang","弄堂",9)<=9);
    assert(require("chuzhuche","出租车",9)==2);
    // #48: longtang's common 弄堂 / 龙潭 keep their places until 龙塘 is picked 3 times.
    for (int pick=0;pick<3;++pick) {require("nongtang","龙塘",9);select_text("龙塘",1);}
    require("chuzhuche","出租车",9);select_text("出租车",1);
    // #48: a word chosen once stays behind weixin's common first four (place 5);
    // 3 picks let it lead.
    require("weixin","威信",9);select_text("威信",1);
    int once=require("weixin","威信",5);assert(once==5);
    select_text("威信",1);require("weixin","威信",9);select_text("威信",1);
    // A fuzzy word can follow already-selected native prefixes. Selection
    // consumes the original typed spans and commits the compound only once.
    type("woxiangzuochuzhuche");select_text("我想",0);select_text("坐",0);
    int rank=rank_of("出租车");assert(rank>0 && rank<=9);
    assert(api->select_candidate(session,(size_t)rank-1));
    RIME_STRUCT(RimeCommit,commit);assert(api->get_commit(session,&commit));
    assert(!strcmp(commit.text,"我想坐出租车"));api->free_commit(&commit);
    assert(!api->get_commit(session,&commit));
  }
  require("longtang","龙塘",1);
  require("chuzuche","出租车",1);
  require("weixin","威信",1);
  require("woxiangzuochuzuche","我想坐出租车",1);
  api->set_property(session,"quiet_recent_choices","nongtang\t龙塘\nchuzhuche\t出租车\n");
  require("nongtang","龙塘",1);require("chuzhuche","出租车",1);
  api->set_property(session,"quiet_recent_choices","");
  api->clear_composition(session);api->destroy_session(session);
  check_export(argv[2]);
  api->finalize();
  printf("PASS: phonetic %s; normal first choice, recall, native prefix/commit, canonical codes, single learning and recency\n",argv[3]);
  return 0;
}
