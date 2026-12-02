// Native pre-pagination ordering regression. Disposable profiles only.
#include <rime_api.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static RimeApi *api;
static int failures;
static void check(int ok, const char *label) {
  printf("%s %s\n", ok ? "PASS" : "FAIL", label);
  failures += !ok;
}
static void type(RimeSessionId s, const char *text) {
  api->clear_composition(s);
  for (const unsigned char *p=(const unsigned char *)text; *p; ++p)
    api->process_key(s,*p,0);
}
static int first_is(RimeSessionId s, const char *text) {
  RIME_STRUCT(RimeContext, c);
  if (!api->get_context(s,&c)) return 0;
  int ok=c.menu.num_candidates && !strcmp(c.menu.candidates[0].text,text);
  api->free_context(&c); return ok;
}
static int commit_is(RimeSessionId s, const char *text) {
  RIME_STRUCT(RimeCommit, c);
  if (!api->get_commit(s,&c)) return 0;
  int ok=c.text && !strcmp(c.text,text);
  api->free_commit(&c); return ok;
}
static int select_text(RimeSessionId s, const char *text) {
  RimeCandidateListIterator it={0}; int index=-1;
  if(api->candidate_list_begin(s,&it)) {
    while(api->candidate_list_next(&it)) {
      if(!strcmp(it.candidate.text,text)){index=it.index;break;}
      if(it.index>=1000)break;
    }
    api->candidate_list_end(&it);
  }
  return index>=0 && api->select_candidate(s,index);
}
static int count_candidates(RimeSessionId s) {
  RimeCandidateListIterator it={0};int count=0;
  if(api->candidate_list_begin(s,&it)) {
    while(api->candidate_list_next(&it) && count<5000)++count;
    api->candidate_list_end(&it);
  }
  return count;
}
int main(int argc,char **argv) {
  if(argc!=3)return 2;
  api=rime_get_api();RIME_STRUCT(RimeTraits,t);
  const char *modules[]={"default","lua","octagram",NULL};
  t.shared_data_dir=argv[1];t.user_data_dir=argv[2];t.modules=modules;
  t.distribution_name="QuietType";t.distribution_code_name="quiettype";
  t.distribution_version="0.5.0";t.app_name="rime.quiettype-ranking-test";
  t.log_dir=argv[2];t.min_log_level=2;
  api->setup(&t);api->initialize(&t);
  if(api->start_maintenance(1))api->join_maintenance_thread();
  RimeSessionId s=api->create_session();
  if(!s||!api->select_schema(s,"quiet_pinyin"))return 3;
  check(!!api->find_module("lua"),"official native Lua module is loaded");
  const char *inputs[]={"n","b","h","w","s","d","z"};
  const char *expected[]={"你","不","和","我","是","的","在"};
  for(int i=0;i<7;++i){type(s,inputs[i]);check(first_is(s,expected[i]),inputs[i]);}

  // Simulate an existing user preference without touching a real profile.
  for(int i=0;i<20;++i){type(s,"nu");select_text(s,"怒");commit_is(s,"怒");}
  type(s,"n");check(first_is(s,"你"),"single-letter frequency prior survives older full-spelling learning");
  int before=count_candidates(s);
  api->set_property(s,"quiet_recent_choices","n\t怒\nweibo\t微博\n");
  type(s,"n");check(first_is(s,"怒"),"a new exact-input choice overrides the generic prior");
  check(count_candidates(s)==before,"ranking retains every native candidate");
  api->process_key(s,' ',0);check(commit_is(s,"怒"),"Space commits the visible reordered first candidate");
  api->set_property(s,"quiet_recent_choices","n\t你\n");
  type(s,"n");check(first_is(s,"你"),"new corrected choice immediately replaces previous preference");
  RIME_STRUCT(RimeContext,c);
  api->get_context(s,&c);char second[128]={0};
  if(c.menu.num_candidates>1)snprintf(second,sizeof second,"%s",c.menu.candidates[1].text);
  api->free_context(&c);api->process_key(s,'2',0);
  check(*second && commit_is(s,second),"number keys match native reordered positions");
  type(s,"n");api->process_key(s,0xff56,0);
  api->get_context(s,&c);char page_first[128]={0};
  int page=c.menu.page_no;
  if(c.menu.num_candidates)snprintf(page_first,sizeof page_first,"%s",c.menu.candidates[0].text);
  api->free_context(&c);api->process_key(s,' ',0);
  check(page==1 && *page_first && commit_is(s,page_first),"native paging and Space still select the displayed page");

  api->set_property(s,"quiet_recent_choices","");
  for(int i=0;i<20;++i){type(s,"weibo");select_text(s,"韦伯");commit_is(s,"韦伯");}
  type(s,"weibo");check(first_is(s,"韦伯"),"fixture contains an older learned full-word preference");
  api->set_property(s,"quiet_recent_choices","weibo\t微博\n");
  type(s,"weibo");check(first_is(s,"微博"),"exact recent Chinese choice overrides older native frequency");
  api->process_key(s,' ',0);check(commit_is(s,"微博"),"preferred full word commits once as Chinese");
  type(s,"wei'bo");check(first_is(s,"微博"),"explicit syllable separators share the canonical recent-input key");
  api->set_property(s,"quiet_recent_choices","weibo\t微\n");
  type(s,"weibo");check(!first_is(s,"微"),"partial character is not promoted as a completed whole word");
  api->set_property(s,"quiet_recent_choices","n\t不存在的候选\n");
  type(s,"n");check(first_is(s,"你"),"unavailable remembered text never creates a fake candidate");
  api->set_property(s,"quiet_recent_choices","");
  type(s,"n");check(first_is(s,"你"),"expired or cleared preference falls back to common frequency");
  api->destroy_session(s);api->finalize();
  return failures?1:0;
}
