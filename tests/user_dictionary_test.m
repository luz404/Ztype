#import <Foundation/Foundation.h>
#import "QTUserDictionary.h"
static RimeApi *api;
static int failures;
static void check(BOOL ok,NSString *name){printf("%s %s\n",ok?"PASS":"FAIL",name.UTF8String);if(!ok)failures++;}
static NSInteger rank(RimeSessionId s,const char *input,const char *text,BOOL commit){
    api->clear_composition(s);for(const char *p=input;*p;p++)api->process_key(s,*p,0);
    RimeCandidateListIterator it={0};NSInteger found=-1;
    if(api->candidate_list_begin(s,&it)){
        while(api->candidate_list_next(&it)){if(!strcmp(it.candidate.text,text)){found=it.index;break;}if(it.index>=200)break;}
        api->candidate_list_end(&it);
    }
    if(commit && found>=0){
        if(!api->select_candidate(s,(size_t)found))return -1;
        RIME_STRUCT(RimeCommit,c);if(!api->get_commit(s,&c))return -1;
        BOOL ok=c.text&&!strcmp(c.text,text);api->free_commit(&c);if(!ok)return -1;
    }
    return found;
}
static RimeSessionId session(void){RimeSessionId s=api->create_session();api->select_schema(s,"quiet_pinyin");api->set_option(s,"ascii_mode",0);return s;}
static NSArray *rows(NSURL *url){NSString *s=[NSString stringWithContentsOfURL:url encoding:NSUTF8StringEncoding error:NULL];NSMutableArray *r=[NSMutableArray array];for(NSString *l in [s componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet])if(l.length&&![l hasPrefix:@"#"])[r addObject:l];return [r sortedArrayUsingSelector:@selector(compare:)];}
static NSURL *file(NSString *dir,NSString *name){return [NSURL fileURLWithPath:[dir stringByAppendingPathComponent:name]];}
int main(int argc,char **argv){@autoreleasepool{
    if(argc!=5)return 2;
    NSString *shared=@(argv[1]),*profile=@(argv[2]),*out=@(argv[3]),*mode=@(argv[4]);
    api=rime_get_api();RIME_STRUCT(RimeTraits,t);t.shared_data_dir=argv[1];t.user_data_dir=argv[2];t.app_name="rime.quiettype-user-dictionary-test";t.distribution_name="QuietType";t.distribution_code_name="quiettype";t.distribution_version="test";t.min_log_level=2;t.log_dir="";
    const char *modules[]={"default","lua","octagram",NULL};t.modules=modules;api->setup(&t);api->initialize(&t);if(api->start_maintenance(1))api->join_maintenance_thread();
    check(api->deploy_schema([[shared stringByAppendingPathComponent:@"quiet_pinyin_paused.schema.yaml"] fileSystemRepresentation]),@"deploy internal no-learning schema");
    QTUserDictionary *manager=[[QTUserDictionary alloc]initWithAPI:api userDirectory:profile];
    NSError *error=nil;
    if([mode isEqual:@"behavior"]){
        RimeSessionId s=session();
        for(int i=0;i<20;i++)check(rank(s,"weibo","微波",YES)>=0,@"native training commit");
        check([manager exportSchema:@"quiet_pinyin" toURL:file(out,@"blocked.tsv") activeSessions:@[@(s)] error:&error]<0 && error.code==5,@"live session export rejected");
        check(![NSFileManager.defaultManager fileExistsAtPath:file(out,@"blocked.tsv").path],@"rejected export writes no file");
        check([manager exportSchema:@"quiet_pinyin" toURL:file(out,@"native-lock.tsv") activeSessions:@[] error:&error]<0,@"native LevelDB lock also blocks unlisted live session");
        check([manager exportSchema:@"../../other" toURL:file(out,@"unknown.tsv") activeSessions:@[] error:&error]<0 && error.code==4,@"unknown dictionary rejected");
        rank(s,"wei","为",NO);NSString *before=@(api->get_input(s));
        check(![manager setLearningPaused:YES session:s error:&error] && error.code==18 && [@(api->get_input(s)) isEqual:before],@"pause rejects and preserves active composition");
        api->clear_composition(s);api->destroy_session(s);
        check([manager exportSchema:@"quiet_pinyin" toURL:file(out,@"baseline.tsv") activeSessions:@[] error:&error]>0,@"closed-session native export");
        check([manager backupSchema:@"quiet_pinyin" toURL:file(out,@"baseline.userdb.txt") activeSessions:@[] error:&error],@"full native snapshot backup");
        s=session();api->set_option(s,"ascii_punct",1);check([manager setLearningPaused:YES session:s error:&error],@"pause uses verified disabled native dictionary");
        check(api->get_option(s,"ascii_punct"),@"pause preserves independent punctuation mode");
        for(int i=0;i<20;i++)check(rank(s,"weixin","威信",YES)>=0,@"paused native selection still commits");
        api->destroy_session(s);
        check([manager exportSchema:@"quiet_pinyin" toURL:file(out,@"paused.tsv") activeSessions:@[] error:&error]>=0,@"export after paused input");
        check([rows(file(out,@"baseline.tsv")) isEqual:rows(file(out,@"paused.tsv"))],@"paused input does not change native learning entries");
        check([manager backupSchema:@"quiet_pinyin" toURL:file(out,@"paused.userdb.txt") activeSessions:@[] error:&error],@"snapshot after paused input");
        check([[NSData dataWithContentsOfURL:file(out,@"baseline.userdb.txt")] isEqual:[NSData dataWithContentsOfURL:file(out,@"paused.userdb.txt")]],@"pause preserves full native counts recency ticks and metadata");
        s=session();check([manager setLearningPaused:NO session:s error:&error],@"resume native learning");
        check(rank(s,"weibo","微波",NO)==0,@"original learned first candidate restored");api->clear_composition(s);
        for(int i=0;i<5;i++)check(rank(s,"weixin","威信",YES)>=0,@"resumed selections learn");
        api->destroy_session(s);
        check([manager exportSchema:@"quiet_pinyin" toURL:file(out,@"resumed.tsv") activeSessions:@[] error:&error]>0,@"export resumed learning");
        check(![rows(file(out,@"baseline.tsv")) isEqual:rows(file(out,@"resumed.tsv"))],@"resumed native database receives new learning");
        s=session();NSInteger index=rank(s,"weibo","微波",NO);
        check(index>=0 && [manager requestForgetCandidateAtIndex:index session:s error:&error],@"native delete request accepted");
        check(!api->get_input(s)||!*api->get_input(s),@"forget prevents stale candidate recommit");api->destroy_session(s);
        check([manager exportSchema:@"quiet_pinyin" toURL:file(out,@"forgotten.tsv") activeSessions:@[] error:&error]>=0,@"export after native forget");
        BOOL absent=YES;for(NSString *r in rows(file(out,@"forgotten.tsv")))if([r hasPrefix:@"微波\t"])absent=NO;
        check(absent,@"native learned 微波 entry deletion independently confirmed");
        check([manager exportSchema:@"quiet_pinyin" toURL:file(out,@"baseline.tsv") activeSessions:@[] error:&error]<0 && error.code==9,@"export does not overwrite existing backup");
    }else if([mode isEqual:@"merge"]){
        RimeSessionId s=session();api->destroy_session(s);
        [@"unsafe\t../../path\t42\n" writeToURL:file(out,@"invalid.tsv") atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        check([manager mergeSchema:@"quiet_pinyin" fromURL:file(out,@"invalid.tsv") backupURL:file(out,@"invalid-backup.txt") activeSessions:@[] error:&error]<0 && error.code==15,@"invalid code rejected before backup or mutation");
        check(![NSFileManager.defaultManager fileExistsAtPath:file(out,@"invalid-backup.txt").path],@"invalid import has no side effects");
        check([manager mergeSchema:@"quiet_pinyin" fromURL:file(out,@"baseline.tsv") backupURL:file(out,@"before-merge.userdb.txt") activeSessions:@[] error:&error]>0,@"native merge with mandatory pre-merge backup");
        check([manager exportSchema:@"quiet_pinyin" toURL:file(out,@"merge-once.tsv") activeSessions:@[] error:&error]>0,@"export merged native entries");
        check([manager mergeSchema:@"quiet_pinyin" fromURL:file(out,@"baseline.tsv") backupURL:file(out,@"before-merge-twice.userdb.txt") activeSessions:@[] error:&error]>0,@"repeat native merge");
        check([manager exportSchema:@"quiet_pinyin" toURL:file(out,@"merge-twice.tsv") activeSessions:@[] error:&error]>0,@"export repeated merge");
        check([rows(file(out,@"merge-once.tsv")) isEqual:rows(file(out,@"merge-twice.tsv"))],@"repeated import does not double counts");
        s=session();check(rank(s,"weibo","微波",NO)==0,@"native imported candidate retains learned priority");api->destroy_session(s);
    }else if([mode isEqual:@"undo"]){
        RimeSessionId s=session();api->destroy_session(s);
        check([manager exportSchema:@"quiet_pinyin" toURL:file(out,@"undo-before.tsv") activeSessions:@[] error:&error]>=0,@"export before undo test");
        s=session();check(rank(s,"fupan","复盘",YES)>=0,@"native commit pending transaction");
        [manager forwardBackspaceForRecentCommitInSession:s];api->destroy_session(s);
        check([manager exportSchema:@"quiet_pinyin" toURL:file(out,@"undo-after.tsv") activeSessions:@[] error:&error]>=0,@"export after immediate native backspace");
        check([rows(file(out,@"undo-before.tsv")) isEqual:rows(file(out,@"undo-after.tsv"))],@"immediate backspace reverted recent native learning transaction");
        s=session();check(rank(s,"fupan","复盘",YES)>=0,@"second native commit");
        api->process_key(s,0xff53,0); // unhandled Right commits the pending transaction.
        [manager forwardBackspaceForRecentCommitInSession:s];api->destroy_session(s);
        check([manager exportSchema:@"quiet_pinyin" toURL:file(out,@"undo-sealed.tsv") activeSessions:@[] error:&error]>=0,@"export sealed transaction");
        check(![rows(file(out,@"undo-before.tsv")) isEqual:rows(file(out,@"undo-sealed.tsv"))],@"backspace cannot revert already sealed transaction");
    }else if([mode isEqual:@"restart"]){
        RimeSessionId s=session();check(rank(s,"weibo","微波",NO)==0,@"imported native priority survives process restart");api->destroy_session(s);
    }else return 2;
    if(failures && error)fprintf(stderr,"Last manager error: %s\n",error.localizedDescription.UTF8String);
    api->finalize();printf("RESULT %s failures=%d mode=%s\n",failures?"FAIL":"PASS",failures,mode.UTF8String);return failures?1:0;
}}
