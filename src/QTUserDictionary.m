#import "QTUserDictionary.h"
#include <rime_levers_api.h>
#include <limits.h>

@implementation QTUserDictionary {
    RimeApi *_api;
    NSString *_directory;
}
- (instancetype)initWithAPI:(RimeApi *)api userDirectory:(NSString *)directory {
    if ((self = [super init])) { _api = api; _directory = directory.stringByStandardizingPath; }
    return self;
}
+ (NSString *)dictionaryNameForSchema:(NSString *)schema {
    return [@[@"quiet_pinyin", @"quiet_pinyin_paused"] containsObject:schema] ? @"quiet_pinyin" : nil;
}
- (BOOL)fail:(NSError **)error code:(NSInteger)code message:(NSString *)message {
    if (error) *error = [NSError errorWithDomain:@"QuietType.UserDictionary" code:code
        userInfo:@{NSLocalizedDescriptionKey:message}];
    return NO;
}
- (BOOL)validateAPI:(NSError **)error {
    if (![NSThread isMainThread] || !_api || !_directory.length)
        return [self fail:error code:1 message:@"词库操作需要已初始化的主线程引擎和明确的资料目录。"];
    char buffer[4096] = {0};
    if (!RIME_API_AVAILABLE(_api, get_user_data_dir_s))
        return [self fail:error code:2 message:@"当前引擎不支持安全的资料目录校验。"];
    _api->get_user_data_dir_s(buffer, sizeof buffer);
    NSString *actual = [[NSFileManager.defaultManager stringWithFileSystemRepresentation:buffer length:strlen(buffer)] stringByStandardizingPath];
    if (![actual isEqualToString:_directory])
        return [self fail:error code:3 message:@"词库管理器与当前引擎的资料目录不匹配。"];
    return YES;
}
- (RimeLeversApi *)leversForSchema:(NSString *)schema sessions:(NSArray<NSNumber *> *)sessions error:(NSError **)error {
    if (![self validateAPI:error]) return NULL;
    if (![QTUserDictionary dictionaryNameForSchema:schema]) {
        [self fail:error code:4 message:@"只允许管理 Ztype 的本地学习词库。"];
        return NULL;
    }
    for (NSNumber *sid in sessions) if (_api->find_session(sid.unsignedLongLongValue)) {
        [self fail:error code:5 message:@"仍有输入会话占用词库；请先结束组合并关闭所有输入和教学会话。"];
        return NULL;
    }
    if (_api->is_maintenance_mode()) {
        [self fail:error code:6 message:@"词库正在部署，暂时不能导入或导出。"];
        return NULL;
    }
    RimeModule *module = _api->find_module("levers");
    RimeLeversApi *levers = module && module->get_api ? (RimeLeversApi *)module->get_api() : NULL;
    if (!levers || !RIME_API_AVAILABLE(levers, import_user_dict)) {
        [self fail:error code:7 message:@"当前引擎没有原生词库管理接口。"];
        return NULL;
    }
    return levers;
}
- (BOOL)validateDestination:(NSURL *)url error:(NSError **)error {
    if (!url.isFileURL || !url.path.length)
        return [self fail:error code:8 message:@"请选择本地文件。"];
    if ([NSFileManager.defaultManager fileExistsAtPath:url.path])
        return [self fail:error code:9 message:@"目标文件已存在，请选择新的文件名。"];
    return YES;
}
- (NSInteger)exportSchema:(NSString *)schema toURL:(NSURL *)url activeSessions:(NSArray<NSNumber *> *)sessions error:(NSError **)error {
    RimeLeversApi *levers = [self leversForSchema:schema sessions:sessions error:error];
    if (!levers || ![self validateDestination:url error:error]) return -1;
    NSURL *temp = [url.URLByDeletingLastPathComponent URLByAppendingPathComponent:[@".quiettype-export-" stringByAppendingString:NSUUID.UUID.UUIDString]];
    int count = levers->export_user_dict("quiet_pinyin",temp.path.fileSystemRepresentation);
    if (count < 0) {
        [NSFileManager.defaultManager removeItemAtURL:temp error:NULL];
        [self fail:error code:10 message:@"原生词库导出失败；可能仍有未关闭的输入会话。"];
        return -1;
    }
    [NSFileManager.defaultManager setAttributes:@{NSFilePosixPermissions:@0600} ofItemAtPath:temp.path error:NULL];
    if (![NSFileManager.defaultManager moveItemAtURL:temp toURL:url error:error]) {
        [NSFileManager.defaultManager removeItemAtURL:temp error:NULL]; return -1;
    }
    return count;
}
- (BOOL)backupSchema:(NSString *)schema toURL:(NSURL *)url activeSessions:(NSArray<NSNumber *> *)sessions error:(NSError **)error {
    RimeLeversApi *levers = [self leversForSchema:schema sessions:sessions error:error];
    if (!levers || ![self validateDestination:url error:error]) return NO;
    if (!levers->backup_user_dict("quiet_pinyin"))
        return [self fail:error code:11 message:@"原生学习词库备份失败；没有执行导入。"];
    char buffer[4096] = {0}; _api->get_user_data_sync_dir(buffer,sizeof buffer);
    NSString *path = [[NSFileManager.defaultManager stringWithFileSystemRepresentation:buffer length:strlen(buffer)] stringByAppendingPathComponent:@"quiet_pinyin.userdb.txt"];
    if (![NSFileManager.defaultManager copyItemAtPath:path toPath:url.path error:error]) return NO;
    [NSFileManager.defaultManager setAttributes:@{NSFilePosixPermissions:@0600} ofItemAtPath:url.path error:NULL];
    return YES;
}
- (NSData *)validatedImportAtURL:(NSURL *)url error:(NSError **)error {
    if (!url.isFileURL) { [self fail:error code:12 message:@"导入必须使用本地 UTF-8 词库文件。"]; return nil; }
    NSNumber *size = nil;
    if (![url getResourceValue:&size forKey:NSURLFileSizeKey error:error]) return nil;
    if (size.unsignedLongLongValue > 20 * 1024 * 1024) { [self fail:error code:13 message:@"词库文件超过 20 MB。"]; return nil; }
    NSData *data = [NSData dataWithContentsOfURL:url options:0 error:error];
    if (data.length > 20 * 1024 * 1024) { [self fail:error code:13 message:@"词库文件超过 20 MB。"]; return nil; }
    NSString *text = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
    if (!text || [text rangeOfString:[NSString stringWithFormat:@"%C",(unichar)0]].location != NSNotFound) {
        [self fail:error code:14 message:@"词库必须是无空字节的 UTF-8 文本。"]; return nil;
    }
    NSRegularExpression *codePattern = [NSRegularExpression regularExpressionWithPattern:@"^[a-zü]+(?: [a-zü]+)*$" options:0 error:NULL];
    NSRegularExpression *weightPattern = [NSRegularExpression regularExpressionWithPattern:@"^[0-9]{1,10}$" options:0 error:NULL];
    NSMutableString *normalized = [NSMutableString stringWithString:@"# Ztype validated Rime user dictionary merge\n"];
    NSUInteger rows=0;
    for (NSString *raw in [text componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
        if (!raw.length || [raw hasPrefix:@"#"]) continue;
        NSArray<NSString *> *cells=[raw componentsSeparatedByString:@"\t"];
        BOOL valid = cells.count==3 && [cells[0] length]>0 && [cells[0] length]<=512;
        if (valid) valid = [codePattern numberOfMatchesInString:cells[1] options:0 range:NSMakeRange(0,cells[1].length)]==1 &&
            [weightPattern numberOfMatchesInString:cells[2] options:0 range:NSMakeRange(0,cells[2].length)]==1 && cells[2].longLongValue<=INT_MAX;
        if (!valid || ++rows>200000) { [self fail:error code:15 message:@"词库行格式无效：需要文本、规范拼音（音节用空格分开）、非负整数次数三列。"]; return nil; }
        [normalized appendFormat:@"%@\n",raw];
    }
    if (!rows) { [self fail:error code:16 message:@"词库没有可导入的条目。"]; return nil; }
    return [normalized dataUsingEncoding:NSUTF8StringEncoding];
}
- (NSInteger)mergeSchema:(NSString *)schema fromURL:(NSURL *)url backupURL:(NSURL *)backupURL activeSessions:(NSArray<NSNumber *> *)sessions error:(NSError **)error {
    RimeLeversApi *levers = [self leversForSchema:schema sessions:sessions error:error];
    if (!levers) return -1;
    NSData *data = [self validatedImportAtURL:url error:error];
    // backupURL 为空：同一次导入的后续批次，开始前已经整体备份过。
    if (!data || (backupURL && ![self backupSchema:schema toURL:backupURL activeSessions:sessions error:error])) return -1;
    NSURL *temp = [NSURL fileURLWithPath:[_directory stringByAppendingPathComponent:[@".quiettype-merge-" stringByAppendingString:NSUUID.UUID.UUIDString]]];
    if (![data writeToURL:temp options:NSDataWritingAtomic error:error]) return -1;
    [NSFileManager.defaultManager setAttributes:@{NSFilePosixPermissions:@0600} ofItemAtPath:temp.path error:NULL];
    int count = levers->import_user_dict("quiet_pinyin",temp.path.fileSystemRepresentation);
    [NSFileManager.defaultManager removeItemAtURL:temp error:NULL];
    if (count<0) [self fail:error code:17 message:@"原生合并失败；导入前的完整备份已保留。"];
    return count;
}
- (NSInteger)setCountsForSchema:(NSString *)schema fromURL:(NSURL *)url activeSessions:(NSArray<NSNumber *> *)sessions error:(NSError **)error {
    RimeLeversApi *levers = [self leversForSchema:schema sessions:sessions error:error];
    if (!levers) return -1;
    NSData *data = [self validatedImportAtURL:url error:error];
    if (!data) return -1;
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    NSMutableString *deletions = [NSMutableString string];
    for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
        if (!line.length || [line hasPrefix:@"#"]) continue;
        NSArray<NSString *> *cells = [line componentsSeparatedByString:@"\t"];
        // 目标 0 会被 librime 当成「不改」，词就停在删除状态：不接受。
        if (cells[2].longLongValue < 1) { [self fail:error code:25 message:@"改次数的目标必须至少是 1。"]; return -1; }
        [deletions appendFormat:@"%@\t%@\t-1\n", cells[0], cells[1]];
    }
    NSURL *first = [NSURL fileURLWithPath:[_directory stringByAppendingPathComponent:[@".quiettype-recount-a-" stringByAppendingString:NSUUID.UUID.UUIDString]]];
    NSURL *second = [NSURL fileURLWithPath:[_directory stringByAppendingPathComponent:[@".quiettype-recount-b-" stringByAppendingString:NSUUID.UUID.UUIDString]]];
    BOOL written = [[deletions dataUsingEncoding:NSUTF8StringEncoding] writeToURL:first options:NSDataWritingAtomic error:error] &&
                   [data writeToURL:second options:NSDataWritingAtomic error:error];
    int count = -1;
    if (written) {
        [NSFileManager.defaultManager setAttributes:@{NSFilePosixPermissions:@0600} ofItemAtPath:first.path error:NULL];
        [NSFileManager.defaultManager setAttributes:@{NSFilePosixPermissions:@0600} ofItemAtPath:second.path error:NULL];
        if (levers->import_user_dict("quiet_pinyin", first.path.fileSystemRepresentation) >= 0)
            count = levers->import_user_dict("quiet_pinyin", second.path.fileSystemRepresentation);
    }
    [NSFileManager.defaultManager removeItemAtURL:first error:NULL];
    [NSFileManager.defaultManager removeItemAtURL:second error:NULL];
    if (written && count < 0) [self fail:error code:26 message:@"改次数失败；改之前的完整备份已保留。"];
    return written ? count : -1;
}
- (NSArray<NSNumber *> *)rollbackEntries:(NSArray<NSString *> *)entries forSchema:(NSString *)schema
                          activeSessions:(NSArray<NSNumber *> *)sessions error:(NSError **)error {
    RimeLeversApi *levers = [self leversForSchema:schema sessions:sessions error:error];
    if (!levers) return nil;
    if (!levers->backup_user_dict("quiet_pinyin")) { [self fail:error code:11 message:@"读不出原生学习词库，没有回滚。"]; return nil; }
    char buffer[4096] = {0}; _api->get_user_data_sync_dir(buffer, sizeof buffer);
    NSString *path = [[NSFileManager.defaultManager stringWithFileSystemRepresentation:buffer length:strlen(buffer)] stringByAppendingPathComponent:@"quiet_pinyin.userdb.txt"];
    NSString *snapshot = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL];
    if (!snapshot) { [self fail:error code:11 message:@"读不出原生学习词库，没有回滚。"]; return nil; }
    // 只取要改的那几条的现在次数（键 = 「文字\t拼音」）。
    NSMutableDictionary<NSString *, NSNumber *> *current = [NSMutableDictionary dictionary];
    NSMutableSet<NSString *> *wanted = [NSMutableSet set];
    for (NSString *entry in entries) {
        NSArray<NSString *> *cells = [entry componentsSeparatedByString:@"\t"];
        if (cells.count == 3) [wanted addObject:[NSString stringWithFormat:@"%@\t%@", cells[0], cells[1]]];
    }
    for (NSString *line in [snapshot componentsSeparatedByString:@"\n"]) {
        if (!line.length || [line hasPrefix:@"#"]) continue;
        NSArray<NSString *> *cells = [line componentsSeparatedByString:@"\t"];
        if (cells.count != 3) continue;
        NSString *key = [NSString stringWithFormat:@"%@\t%@", cells[1], [cells[0] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet]];
        if (![wanted containsObject:key]) continue;
        for (NSString *pair in [cells[2] componentsSeparatedByString:@" "])
            if ([pair hasPrefix:@"c="]) current[key] = @([pair substringFromIndex:2].longLongValue);
    }
    NSRegularExpression *codePattern = [NSRegularExpression regularExpressionWithPattern:@"^[a-zü]+(?: [a-zü]+)*$" options:0 error:NULL];
    NSMutableArray<NSNumber *> *results = [NSMutableArray array];
    NSMutableDictionary<NSString *, NSNumber *> *targets = [NSMutableDictionary dictionary], *applied = [NSMutableDictionary dictionary];
    for (NSString *entry in entries) {
        NSArray<NSString *> *cells = [entry componentsSeparatedByString:@"\t"];
        NSString *key = cells.count == 3 ? [NSString stringWithFormat:@"%@\t%@", cells[0], cells[1]] : nil;
        // 同一批里排在前面、同一个词的回滚在这次上屏时还没改（都在待办里），它们的 +1 算进了这条的「上屏前次数」，要扣掉。
        long long now = key ? current[key].longLongValue : 0, before = cells.count == 3 ? cells[2].longLongValue - applied[key].longLongValue : 0;
        BOOL valid = key && [cells[0] length] && [codePattern numberOfMatchesInString:cells[1] options:0 range:NSMakeRange(0, [cells[1] length])] == 1;
        if (!valid || now <= before || now <= 0) { [results addObject:@(-1)]; continue; }
        current[key] = @(now - 1); targets[key] = @(now - 1); applied[key] = @(applied[key].longLongValue + 1);
        [results addObject:@(now - 1)];
    }
    if (!targets.count) return results;
    NSMutableString *counts = [NSMutableString string], *deletions = [NSMutableString string];
    for (NSString *key in targets) {
        NSNumber *target = targets[key];
        if (target.longLongValue > 0) [counts appendFormat:@"%@\t%@\n", key, target];
        else [deletions appendFormat:@"%@\t-1\n", key];
    }
    BOOL ok = YES;
    NSURL *file = [NSURL fileURLWithPath:[_directory stringByAppendingPathComponent:[@".quiettype-rollback-" stringByAppendingString:NSUUID.UUID.UUIDString]]];
    if (counts.length) {
        ok = [[counts dataUsingEncoding:NSUTF8StringEncoding] writeToURL:file options:NSDataWritingAtomic error:error] &&
             [self setCountsForSchema:schema fromURL:file activeSessions:sessions error:error] >= 0;
        [NSFileManager.defaultManager removeItemAtURL:file error:NULL];
    }
    // 只选过这 1 次（原来没有的词）：标成删除（librime 的 import 遇到负数次数 = 删除，不动 t）。
    if (ok && deletions.length) {
        ok = [[deletions dataUsingEncoding:NSUTF8StringEncoding] writeToURL:file options:NSDataWritingAtomic error:error] &&
             levers->import_user_dict("quiet_pinyin", file.path.fileSystemRepresentation) >= 0;
        [NSFileManager.defaultManager removeItemAtURL:file error:NULL];
    }
    if (!ok) { if (error && !*error) [self fail:error code:26 message:@"改次数失败，没有回滚。"]; return nil; }
    return results;
}
- (BOOL)setLearningPaused:(BOOL)paused session:(RimeSessionId)session error:(NSError **)error {
    if (![self validateAPI:error] || !_api->find_session(session)) return NO;
    char current[128]={0};_api->get_current_schema(session,current,sizeof current);
    if (![QTUserDictionary dictionaryNameForSchema:@(current)])
        return [self fail:error code:4 message:@"只允许切换 Ztype 的学习状态。"];
    const char *input=_api->get_input(session);
    if (input && *input) return [self fail:error code:18 message:@"请先选词或取消当前组合，再切换学习状态。"];
    const char *target=paused?"quiet_pinyin_paused":"quiet_pinyin";
    RimeConfig config={0}; Bool enabled=False;
    BOOL valid=_api->schema_open(target,&config) && _api->config_get_bool(&config,"translator/enable_user_dict",&enabled) && enabled==!paused;
    if (config.ptr) _api->config_close(&config);
    if (!valid) return [self fail:error code:19 message:@"学习状态方案未正确部署，已保留当前状态。"];
    if (!strcmp(current,target)) return YES;
    const char *options[]={"ascii_mode","full_shape","ascii_punct"};Bool values[3];
    for(int i=0;i<3;i++)values[i]=_api->get_option(session,options[i]);
    if (!_api->select_schema(session,target)) return NO;
    for(int i=0;i<3;i++)_api->set_option(session,options[i],values[i]);
    return YES;
}
- (BOOL)requestForgetCandidateAtIndex:(NSUInteger)index session:(RimeSessionId)session error:(NSError **)error {
    if (![self validateAPI:error] || !_api->find_session(session) || !RIME_API_AVAILABLE(_api,delete_candidate)) return NO;
    char schema[128]={0};_api->get_current_schema(session,schema,sizeof schema);
    if (strcmp(schema,"quiet_pinyin")) return [self fail:error code:20 message:@"恢复学习后才能遗忘本地候选。"];
    // Bound the public iterator before calling Context::DeleteCandidate (which
    // assumes an existing selected candidate). Avoid synthesised out-of-range IDs.
    if (index>4096) return [self fail:error code:21 message:@"候选索引无效。"];
    RimeCandidateListIterator it={0};BOOL found=NO;
    if (_api->candidate_list_from_index(session,&it,(int)index)) {
        found=_api->candidate_list_next(&it);_api->candidate_list_end(&it);
    }
    if (!found) return [self fail:error code:21 message:@"候选已失效，请重新输入后选择。"];
    BOOL accepted=_api->delete_candidate(session,index);
    if (accepted) _api->clear_composition(session);
    return accepted;
}
- (void)forwardBackspaceForRecentCommitInSession:(RimeSessionId)session {
    if (![self validateAPI:NULL] || !_api->find_session(session)) return;
    const char *input=_api->get_input(session);
    if (!input || *input) return;
    (void)_api->process_key(session,0xff08,0);
}
@end
