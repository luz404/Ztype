#define _POSIX_C_SOURCE 200809L
#include <rime_api.h>
#include <rime_levers_api.h>
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static RimeApi *api;
static RimeSessionId sid;
static void type(const char *s) {
  api->clear_composition(sid);
  for (; *s; ++s) assert(api->process_key(sid, *s, 0));
}
static int rank(const char *word) {
  RimeCandidateListIterator it={0}; int found=-1;
  if (api->candidate_list_begin(sid,&it)) {
    while (api->candidate_list_next(&it)) {
      if (!strcmp(it.candidate.text,word)) {found=it.index;break;}
      if (it.index>512) break;
    }
    api->candidate_list_end(&it);
  }
  return found;
}
static void selectword(const char *word, const char *expected) {
  int index=rank(word); assert(index>=0);
  assert(api->select_candidate(sid,index));
  RIME_STRUCT(RimeCommit,c); int committed=api->get_commit(sid,&c);
  assert(committed==(expected!=NULL));
  if (committed) { assert(!strcmp(c.text,expected)); printf("commit %s\n",c.text); api->free_commit(&c); }
}
static char *snapshot(void) {
  char *out=calloc(1,65536); assert(out);
  RIME_STRUCT(RimeContext,c); assert(api->get_context(sid,&c));
  snprintf(out,65536,"input=%s;preedit=%s;sel=%d,%d;cursor=%d;highlight=%d;page=%d\n",
    api->get_input(sid),c.composition.preedit?c.composition.preedit:"",
    c.composition.sel_start,c.composition.sel_end,c.composition.cursor_pos,
    c.menu.highlighted_candidate_index,c.menu.page_no);
  api->free_context(&c);
  RimeCandidateListIterator it={0};
  if(api->candidate_list_begin(sid,&it)) {
    while(api->candidate_list_next(&it)) {
      size_t n=strlen(out); snprintf(out+n,65536-n,"%d:%s|%s\n",it.index,it.candidate.text,it.candidate.comment?it.candidate.comment:"");
      if(it.index>=127)break;
    }
    api->candidate_list_end(&it);
  }
  return out;
}
static void toggle_preserving(int pause) {
  char *before=snapshot(); api->set_property(sid,"quiet_pause_learning",pause?"1":"0");
  char *after=snapshot();
  if(strcmp(before,after))fprintf(stderr,"BEFORE:\n%sAFTER:\n%s",before,after);
  assert(!strcmp(before,after)); free(before);free(after);
  printf("property toggle %d preserves input/preedit/selection/caret/page/highlight/128 candidates\n",pause);
}
static void export_file(const char *dir,const char *phase) {
  RimeModule *module=api->find_module("levers");assert(module);
  RimeLeversApi *l=(RimeLeversApi*)module->get_api(); char path[4096];
  snprintf(path,sizeof path,"%s/%s.tsv",dir,phase);assert(l->export_user_dict("quiet_pinyin",path)>=0);
}
int main(int argc,char **argv) {
  assert(argc==4); api=rime_get_api(); RIME_STRUCT(RimeTraits,t);
  t.shared_data_dir=argv[1];t.user_data_dir=argv[2];t.log_dir=argv[2];t.min_log_level=2;t.app_name="rime.pending-pause-prototype";
  const char *mods[]={"default","lua","octagram","levers",NULL};t.modules=mods;
  api->setup(&t);api->initialize(&t);if(api->start_maintenance(0))api->join_maintenance_thread();
  char schema_path[4096];snprintf(schema_path,sizeof schema_path,"%s/quiet_pinyin_paused.schema.yaml",argv[1]);
  assert(api->deploy_schema(schema_path));
  const char *schema_ids[]={"quiet_pinyin","quiet_pinyin_paused"};
  for(size_t i=0;i<2;++i) {RimeConfig config={0};int limit=-1;assert(api->schema_open(schema_ids[i],&config));assert(api->config_get_int(&config,"translator/max_word_length",&limit)&&limit==0);api->config_close(&config);}
  sid=api->create_session();assert(api->select_schema(sid,"quiet_pinyin"));
  const char *phase=argv[3];
  if(!strcmp(phase,"train")) { type("nilian");selectword("倪",NULL);selectword("涟","倪涟"); }
  else if(!strcmp(phase,"pending")) { type("niliang");assert(rank("倪涟")>=0);toggle_preserving(1);selectword("倪涟","倪涟"); }
  else if(!strcmp(phase,"partial")) { type("wojiaoniliang");selectword("我叫",NULL);toggle_preserving(1);selectword("倪涟","我叫倪涟"); }
  else if(!strcmp(phase,"numeric")) {
    api->set_option(sid,"quiet_v_mode",1);
    api->set_property(sid,"quiet_custom_codes","x1\nabc2");
    type("wojiaoniliang");selectword("我叫",NULL);toggle_preserving(1);
    int index=rank("倪涟");assert(index>=0&&index<9);
    assert(api->process_key(sid,'1'+index,0));RIME_STRUCT(RimeCommit,c);
    assert(api->get_commit(sid,&c)&&!strcmp(c.text,"我叫倪涟"));api->free_commit(&c);
    printf("numeric %d chooses native fuzzy suffix with confirmed prefix while paused\n",index+1);
  }
  else if(!strcmp(phase,"page")||!strcmp(phase,"pagepartial")||!strcmp(phase,"pageresume")) {
    int partial=!strcmp(phase,"pagepartial"),resume=!strcmp(phase,"pageresume");
    if(resume)api->set_property(sid,"quiet_pause_learning","1");
    type(partial?"wojiaoqin":"qin");if(partial)selectword("我叫",NULL);
    int index=rank("情");assert(index==32);assert(api->highlight_candidate(sid,index));
    RIME_STRUCT(RimeContext,context);assert(api->get_context(sid,&context));
    assert(context.menu.page_no==3&&context.menu.highlighted_candidate_index==5);
    api->free_context(&context);
    toggle_preserving(!resume);toggle_preserving(!resume); // changed and same value
    assert(api->select_candidate_on_current_page(sid,5));RIME_STRUCT(RimeCommit,c);
    assert(api->get_commit(sid,&c)&&!strcmp(c.text,partial?"我叫情":"情"));
    api->free_commit(&c);
    printf("%s preserved page 3 / highlight 5 and current-page click committed correct native candidate\n",phase);
  }
  else if(!strcmp(phase,"resume")) { api->set_property(sid,"quiet_pause_learning","1");type("wojiaoniliang");selectword("我叫",NULL);toggle_preserving(0);selectword("倪涟","我叫倪涟"); }
  else if(!strcmp(phase,"undo")) { type("niliang");selectword("倪涟","倪涟");api->process_key(sid,0xff08,0); }
  else if(!strcmp(phase,"long")) { type("wojiaoniliangwoxiangzuochuzuche");toggle_preserving(1);assert(api->select_candidate(sid,0));if(*api->get_input(sid))assert(api->commit_composition(sid));RIME_STRUCT(RimeCommit,c);assert(api->get_commit(sid,&c));printf("long paused commit %s\n",c.text);api->free_commit(&c); }
  else if(!strcmp(phase,"paused-schema")) { assert(api->select_schema(sid,"quiet_pinyin_paused"));type("niliang");assert(rank("倪涟")<0);type("nongtang");selectword("弄堂","弄堂");puts("paused schema inherited max_word_length=0 and excluded personalized word"); }
  else if(!strcmp(phase,"lifecycle")) {
    for(int n=0;n<20;++n) {
      type("niliang");assert(rank("倪涟")>=0);toggle_preserving(1);
      selectword("倪涟","倪涟");api->destroy_session(sid);
      export_file(argv[2],"lifecycle-probe");
      sid=api->create_session();assert(api->select_schema(sid,"quiet_pinyin"));
    }
    puts("20 destroy/create/export cycles released DB lock without waiting for Lua GC");
  }
  else return 2;
  api->clear_composition(sid);api->destroy_session(sid);export_file(argv[2],phase);api->finalize();puts("PASS");
}
