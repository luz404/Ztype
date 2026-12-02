// Read only public shared resources; every run uses an explicitly isolated profile.
#define _POSIX_C_SOURCE 200809L
#include <rime_api.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
static double ms(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec*1000.0+t.tv_nsec/1e6; }
static void json(const char *s) {
  putchar('"');
  for (const unsigned char *p=(const unsigned char *)(s?s:""); *p; ++p) {
    if (*p=='"'||*p=='\\') { putchar('\\'); putchar(*p); }
    else if (*p<32) printf("\\u%04x",*p);
    else putchar(*p);
  }
  putchar('"');
}
int main(int argc,char **argv) {
  if (argc!=4) { fprintf(stderr,"usage: probe public-shared-data isolated-user-data schema < inputs.txt\n"); return 2; }
  RimeApi *api=rime_get_api();
  RIME_STRUCT(RimeTraits, traits);
  traits.shared_data_dir=argv[1]; traits.user_data_dir=argv[2];
  traits.distribution_name="QuietType Quality Probe"; traits.distribution_code_name="quiettype-quality";
  traits.distribution_version="0.3.0"; traits.app_name="rime.quiettype-quality";
  traits.min_log_level=2; traits.log_dir=argv[2];
  const char *modules[] = {"default", "lua", "octagram", NULL};
  traits.modules = modules;
  api->setup(&traits); api->initialize(&traits);
  double deploy=ms(); if(api->start_maintenance(1)) api->join_maintenance_thread(); deploy=ms()-deploy;
  printf("{\"kind\":\"metadata\",\"rime_version\":"); json(api->get_version());
  printf(",\"deploy_ms\":%.3f,\"octagram_registered\":%s,\"predict_registered\":%s,\"lua_registered\":%s}\n",deploy,api->find_module("octagram")?"true":"false",api->find_module("predict")?"true":"false",api->find_module("lua")?"true":"false");
  char *input=NULL; size_t capacity=0; ssize_t n;
  while((n=getline(&input,&capacity,stdin))>0) {
    while(n>0&&(input[n-1]=='\n'||input[n-1]=='\r')) input[--n]=0;
    if(!n)continue;
    RimeSessionId s=api->create_session();
    if(!s||!api->select_schema(s,argv[3])) { fprintf(stderr,"schema/session failure\n"); return 3; }
    api->set_option(s,"ascii_mode",False);
    // #42: run with the shipped default (Emoji candidates on, ordinary app) unless QUIET_QUALITY_EMOJI=off.
    { const char *emoji=getenv("QUIET_QUALITY_EMOJI"); api->set_property(s,"quiet_emoji_mode",emoji&&*emoji?emoji:"system"); api->set_property(s,"quiet_emoji_max_version","17.0"); }
    double started=ms(),max_key=0; int unhandled=0;
    for(const unsigned char *p=(unsigned char*)input; *p; ++p) {
      double key=ms(); if(!api->process_key(s,*p,0))unhandled++; key=ms()-key; if(key>max_key)max_key=key;
    }
    RIME_STRUCT(RimeContext, ctx); int has=api->get_context(s,&ctx);
    double typing=ms()-started;
    printf("{\"kind\":\"case\",\"input\":"); json(input); printf(",\"preedit\":");json(has?ctx.composition.preedit:"");
    printf(",\"typing_ms\":%.3f,\"slowest_key_ms\":%.3f,\"unhandled_keys\":%d,\"candidates\":[",typing,max_key,unhandled);
    RimeCandidateListIterator iter={0}; int count=0;
    if(api->candidate_list_begin(s,&iter)) {
      while(count<100&&api->candidate_list_next(&iter)) {
        if(count++)putchar(','); json(iter.candidate.text);
      }
      api->candidate_list_end(&iter);
    }
    printf("]}\n");
    if(has)api->free_context(&ctx); api->clear_composition(s); api->destroy_session(s);
  }
  free(input);api->finalize();return 0;
}
