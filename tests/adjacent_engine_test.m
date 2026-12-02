#import <Foundation/Foundation.h>
#import "QTRimeEngine.h"
// Real librime integration with an explicitly supplied isolated profile.
// Train and verify execute in separate processes to check disk persistence.
static RimeSessionId (*original_create_session)(void);
static Bool (*original_select_schema)(RimeSessionId, const char *);
static NSUInteger teaching_session_creations, teaching_schema_selections;
static RimeSessionId count_create_session(void) {
 ++teaching_session_creations; return original_create_session();
}
static Bool count_select_schema(RimeSessionId session, const char *schema) {
 ++teaching_schema_selections; return original_select_schema(session, schema);
}
static NSInteger rank_of(RimeApi *api, RimeSessionId s, const char *text) {
 RimeCandidateListIterator it = {0}; NSInteger rank = -1;
 if (api->candidate_list_begin(s, &it)) {
  while (api->candidate_list_next(&it) && it.index < 64) if (it.candidate.text && strcmp(it.candidate.text, text) == 0) { rank = it.index; break; }
  api->candidate_list_end(&it);
 }
 return rank;
}
static NSString *first(RimeApi *api, RimeSessionId s) {
 RIME_STRUCT(RimeContext, ctx);
 if (!api->get_context(s, &ctx)) return @"";
 NSString *text = ctx.menu.num_candidates ? [NSString stringWithUTF8String:ctx.menu.candidates[0].text] : @"";
 api->free_context(&ctx); return text;
}
int main(int argc, const char **argv) { @autoreleasepool {
 if(argc!=4)return 2;
 QTRimeEngine *engine = QTRimeEngine.sharedEngine; NSError *error;
 if(![engine startWithSharedDirectory:@(argv[1]) userDirectory:@(argv[2]) error:&error])return 3;
 RimeApi *api=engine.api; RimeSessionId s=[engine createSession];
 BOOL train=strcmp(argv[3],"train")==0;
 BOOL passed=YES;
 if(train) {
  api->set_input(s,"nihao");
  original_create_session=api->create_session; api->create_session=count_create_session;
  original_select_schema=api->select_schema; api->select_schema=count_select_schema;
  NSTimeInterval start=NSProcessInfo.processInfo.systemUptime;
  passed &= [engine learnAdjacentText:@"微" input:@"wei" followingText:@"驳" followingInput:@"bo"];
  printf("native_helper_ms=%.3f\n",(NSProcessInfo.processInfo.systemUptime-start)*1000);
  passed &= strcmp(api->get_input(s),"nihao")==0;
  passed &= [first(api,s) isEqualToString:@"你好"];
  RIME_STRUCT(RimeCommit, commit);
  BOOL unexpected = api->get_commit(s, &commit);
  passed &= !unexpected;
  if (unexpected) api->free_commit(&commit);
  passed &= ![engine learnAdjacentText:@"A" input:@"a" followingText:@"驳" followingInput:@"bo"];
  passed &= ![engine learnAdjacentText:@"微" input:@"wei!" followingText:@"驳" followingInput:@"bo"];
  passed &= ![engine learnAdjacentText:@"微" input:@"wei" followingText:@"不存在" followingInput:@"bo"];
  // A failed replay must not leave a partially selected composition or commit
  // that contaminates the next pair in the reusable private teaching session.
  passed &= [engine learnAdjacentText:@"胡" input:@"hu" followingText:@"烁" followingInput:@"shuo"];
  passed &= strcmp(api->get_input(s),"nihao")==0;
  passed &= [first(api,s) isEqualToString:@"你好"];
  RIME_STRUCT(RimeCommit, after_reuse);
  unexpected=api->get_commit(s,&after_reuse); passed &= !unexpected;
  if(unexpected)api->free_commit(&after_reuse);
  // #41: three-part chain. #37: per-character pieces, no recent-choice write,
  // skipped when already within the first nine.
  api->clear_composition(s); api->set_input(s,"lizhenglin");
  // #38 name candidates may already list 李政霖 at 2–3; before learning it must not be first.
  passed &= rank_of(api,s,"李政霖") != 0;
  api->clear_composition(s); api->set_input(s,"kuangjilan");
  passed &= rank_of(api,s,"邝霁岚") < 0;
  api->clear_composition(s); api->set_input(s,"nihao");
  QTSegmentLearning three=[engine learnSegments:@[@[@"李",@"li"],@[@"政",@"zheng"],@[@"霖",@"lin"]] recordRecent:YES];
  QTSegmentLearning known=[engine learnSegments:@[@[@"我",@"wo"],@[@"是",@"shi"],@[@"谁",@"shui"]] recordRecent:YES];
  QTSegmentLearning paste=[engine learnSegments:@[@[@"邝",@"kuang"],@[@"霁",@"ji"],@[@"岚",@"lan"]] recordRecent:NO skipIfRankedWithin:9];
  QTSegmentLearning bank=[engine learnSegments:@[@[@"银",@"yin"],@[@"行",@"hang"]] recordRecent:NO skipIfRankedWithin:9];
  printf("segments three=%ld known=%ld paste=%ld bank=%ld\n",(long)three,(long)known,(long)paste,(long)bank);
  passed &= three==QTSegmentLearningLearned && known==QTSegmentLearningAlreadyKnown &&
            paste==QTSegmentLearningLearned && bank==QTSegmentLearningAlreadyKnown;
  passed &= [engine learnSegments:@[@[@"李",@"li"]] recordRecent:YES]==QTSegmentLearningFailed;
  passed &= [engine learnSegments:@[@[@"李",@"li"],@[@"x",@"x"]] recordRecent:YES]==QTSegmentLearningFailed;
  passed &= strcmp(api->get_input(s),"nihao")==0;
  // Session/schema initialization can load the large grammar and must happen
  // during engine startup, outside the latency-sensitive learning callback.
  printf("teaching_session_creations=%lu teaching_schema_selections=%lu\n",
         (unsigned long)teaching_session_creations,(unsigned long)teaching_schema_selections);
  passed &= teaching_session_creations==0 && teaching_schema_selections==0;
  api->create_session=original_create_session; api->select_schema=original_select_schema;
  api->clear_composition(s);
 }
 api->set_input(s,"weibo");
 printf("%s: first=%s\n",argv[3],first(api,s).UTF8String);
 // #48: learned fewer than 3 times, the pair follows the common static words
 // (微博 / 胡说 stay first) on the first page, at most 5th.
 NSInteger learnedRank=rank_of(api,s,"微驳");
 printf("%s: weibo 微驳 rank=%ld\n",argv[3],(long)learnedRank+1);
 passed &= [first(api,s) isEqualToString:@"微博"] && learnedRank>=1 && learnedRank<=4;
 api->clear_composition(s); api->set_input(s,"hushuo");
 learnedRank=rank_of(api,s,"胡烁");
 printf("%s: hushuo first=%s 胡烁 rank=%ld\n",argv[3],first(api,s).UTF8String,(long)learnedRank+1);
 passed &= learnedRank>=1 && learnedRank<=4;
 api->clear_composition(s); api->set_input(s,"lizhenglin");
 printf("%s: lizhenglin first=%s\n",argv[3],first(api,s).UTF8String);
 passed &= [first(api,s) isEqualToString:@"李政霖"];
 api->clear_composition(s); api->set_input(s,"kuangjilan");
 NSInteger pasteRank=rank_of(api,s,"邝霁岚");
 printf("%s: kuangjilan rank=%ld\n",argv[3],(long)pasteRank+1);
 passed &= pasteRank>=0 && pasteRank<9;
 api->destroy_session(s);[engine stop];
 if(train) {
  // Reinitializing the singleton must create a new private native session,
  // never reuse the identifier invalidated by cleanup_all_sessions.
  BOOL restarted=[engine startWithSharedDirectory:@(argv[1]) userDirectory:@(argv[2]) error:&error];
  passed &= restarted;
  if(restarted) {
   passed &= [engine learnAdjacentText:@"胡" input:@"hu" followingText:@"烁" followingInput:@"shuo"];
   [engine stop];
  }
 }
 puts(passed?"PASS":"FAIL"); return passed?0:1;
}}
