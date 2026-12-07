//
//  Tweak.m  —— ETSInject
//  注入到 E听说中学（com.ets100.ets）进程内运行。
//
//  为什么这样最省事：dylib 跑在 EtsStudent 自己的沙盒里，
//  NSHomeDirectory()/Documents 就是它的数据目录，不需要 worse_query、不需要 App Group。
//
//  启动后延迟执行：
//    1. 扫 Documents/common/papers/*/content.json，统计每套卷的客观题答案
//    2. 打开 Documents 下的 sqlite，把未完成的 paperQuest/homeworkQuest 标记完成
//    3. 把结果写到 Documents/etsinject.log，方便用 WQFiles/Filza 查看
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <sqlite3.h>

static NSString *const kLogName = @"etsinject.log";

#pragma mark - 日志

static void ILog(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);

    NSDateFormatter *f = [NSDateFormatter new];
    f.dateFormat = @"HH:mm:ss";
    NSString *line = [NSString stringWithFormat:@"[%@] %@\n", [f stringFromDate:[NSDate date]], message];

    NSString *path = [[NSHomeDirectory() stringByAppendingPathComponent:@"Documents"] stringByAppendingPathComponent:kLogName];
    NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:path];
    if (!handle) {
        [[NSFileManager defaultManager] createFileAtPath:path contents:nil attributes:nil];
        handle = [NSFileHandle fileHandleForWritingAtPath:path];
    }
    [handle seekToEndOfFile];
    [handle writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
    [handle closeFile];

    NSLog(@"[ETSInject] %@", message);
}

#pragma mark - 工具

static NSString *DocsDir(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Documents"];
}

static id LoadJSON(NSString *path) {
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data) return nil;
    return [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
}

/// 只做一层目录 + 一层文件，够用且不会卡
static NSArray<NSString *> *Children(NSString *dir) {
    return [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:NULL] ?: @[];
}

static void Walk(NSString *root, void (^visit)(NSString *path)) {
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *name in Children(root)) {
        NSString *path = [root stringByAppendingPathComponent:name];
        BOOL isDir = NO;
        if ([fm fileExistsAtPath:path isDirectory:&isDir] && isDir) {
            for (NSString *inner in Children(path)) {
                visit([path stringByAppendingPathComponent:inner]);
            }
        } else {
            visit(path);
        }
    }
}

#pragma mark - 试卷解析（只统计，不落盘）

static NSDictionary *ScanPapers(NSString *docs) {
    NSString *papers = [docs stringByAppendingPathComponent:@"common/papers"];
    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    NSInteger templates = 0, contents = 0, choices = 0;

    for (NSString *folder in Children(papers)) {
        if ([folder isEqualToString:@"common"]) continue;
        NSString *dir = [papers stringByAppendingPathComponent:folder];

        NSString *resPath = [dir stringByAppendingPathComponent:@"res.json"];
        if ([[NSFileManager defaultManager] fileExistsAtPath:resPath]) {
            templates++;
            NSDictionary *res = LoadJSON(resPath);
            if ([res isKindOfClass:[NSDictionary class]]) {
                result[[@"template:" stringByAppendingString:folder]] = res[@"set_score"] ?: @"?";
            }
            continue;
        }

        NSString *contentPath = [dir stringByAppendingPathComponent:@"content.json"];
        if (![[NSFileManager defaultManager] fileExistsAtPath:contentPath]) continue;
        contents++;

        NSDictionary *content = LoadJSON(contentPath);
        if (![content isKindOfClass:[NSDictionary class]]) continue;
        if (![content[@"structure_type"] isEqual:@"collector.choose"]) continue;

        NSDictionary *info = content[@"info"];
        if (![info isKindOfClass:[NSDictionary class]]) continue;
        NSArray *xtlist = info[@"xtlist"];
        if (![xtlist isKindOfClass:[NSArray class]]) continue;

        NSMutableArray *answers = [NSMutableArray array];
        for (NSDictionary *xt in xtlist) {
            if (![xt isKindOfClass:[NSDictionary class]]) continue;
            NSString *answer = xt[@"answer"];
            if ([answer isKindOfClass:[NSString class]] && answer.length) {
                [answers addObject:[NSString stringWithFormat:@"%@:%@", xt[@"xt_xh"] ?: @"?", answer]];
                choices++;
            }
        }
        if (answers.count) result[[@"answers:" stringByAppendingString:folder]] = answers;
    }

    ILog(@"试卷：模板 %ld 个，内容包 %ld 个，客观题答案 %ld 条", (long)templates, (long)contents, (long)choices);
    for (NSString *key in [result.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        if ([key hasPrefix:@"template:"]) ILog(@"  %@ 总分 %@", [key substringFromIndex:9], result[key]);
    }
    return result;
}

#pragma mark - 本地库

static NSArray<NSString *> *FindDatabases(NSString *docs) {
    NSMutableArray *out = [NSMutableArray array];
    for (NSString *name in Children(docs)) {
        NSString *path = [docs stringByAppendingPathComponent:name];
        BOOL isDir = NO;
        if ([[NSFileManager defaultManager] fileExistsAtPath:path isDirectory:&isDir] && isDir) {
            for (NSString *inner in Children(path)) {
                if ([inner hasSuffix:@".db"] || [inner hasSuffix:@".sqlite"]) {
                    [out addObject:[path stringByAppendingPathComponent:inner]];
                }
            }
        } else if ([name hasSuffix:@".db"] || [name hasSuffix:@".sqlite"]) {
            [out addObject:path];
        }
    }
    return out;
}

static NSInteger ExecIfTable(sqlite3 *db, NSString *table, NSString *sql, NSString *label) {
    NSString *check = [NSString stringWithFormat:@"SELECT count(*) FROM sqlite_master WHERE type='table' AND name='%@'", table];
    sqlite3_stmt *stmt = NULL;
    if (sqlite3_prepare_v2(db, check.UTF8String, -1, &stmt, NULL) != SQLITE_OK) return 0;
    BOOL exists = NO;
    if (sqlite3_step(stmt) == SQLITE_ROW) exists = sqlite3_column_int(stmt, 0) > 0;
    sqlite3_finalize(stmt);
    if (!exists) return 0;

    if (sqlite3_prepare_v2(db, sql.UTF8String, -1, &stmt, NULL) != SQLITE_OK) {
        ILog(@"%@ 准备失败：%s", label, sqlite3_errmsg(db));
        return 0;
    }
    NSInteger changed = 0;
    if (sqlite3_step(stmt) == SQLITE_DONE) changed = sqlite3_changes(db);
    sqlite3_finalize(stmt);
    if (changed) ILog(@"%@：更新 %ld 行", label, (long)changed);
    return changed;
}

static NSInteger MarkDatabases(NSString *docs) {
    NSInteger total = 0;
    for (NSString *path in FindDatabases(docs)) {
        sqlite3 *db = NULL;
        if (sqlite3_open_v2(path.UTF8String, &db, SQLITE_OPEN_READWRITE, NULL) != SQLITE_OK) {
            ILog(@"打不开 %@", path.lastPathComponent);
            continue;
        }
        total += ExecIfTable(db, @"paperQuest",
            @"UPDATE paperQuest SET finishTime = CAST(strftime('%s','now') AS INTEGER), "
            @"score = COALESCE(maxScore,0), "
            @"result = CASE WHEN result IS NULL OR result = '' THEN 'injected' ELSE result END, "
            @"isSync = 0 WHERE finishTime IS NULL OR finishTime = 0", @"paperQuest");
        total += ExecIfTable(db, @"homeworkQuest",
            @"UPDATE homeworkQuest SET finishTime = CAST(strftime('%s','now') AS INTEGER), "
            @"score = COALESCE(maxScore,0), "
            @"result = CASE WHEN result IS NULL OR result = '' THEN 'injected' ELSE result END, "
            @"isSync = 0 WHERE finishTime IS NULL OR finishTime = 0", @"homeworkQuest");
        total += ExecIfTable(db, @"paperFile",
            @"UPDATE paperFile SET completion = 1, evalStatus = 1, "
            @"score = COALESCE(maxScore, score) WHERE completion IS NULL OR completion < 1", @"paperFile");
        total += ExecIfTable(db, @"homework",
            @"UPDATE homework SET completion = 1, evalStatus = 1, "
            @"score = COALESCE(maxScore, score) WHERE completion IS NULL OR completion < 1", @"homework");
        sqlite3_close(db);
    }
    return total;
}

#pragma mark - 入口

static void RunOnce(NSString *reason) {
    @autoreleasepool {
        NSString *docs = DocsDir();
        ILog(@"==== 自动注入开始（%@）====", reason);
        ILog(@"Documents = %@", docs);

        ScanPapers(docs);
        NSInteger changed = MarkDatabases(docs);
        ILog(@"合计更新 %ld 行", (long)changed);
        ILog(@"==== 自动注入结束 ====");
    }
}

__attribute__((constructor))
static void ETSInjectInit(void) {
    ILog(@"ETSInject 已加载（pid %d）", getpid());
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        RunOnce(@"启动 3s");
    });
    // App 回到前台再补一次，避免首次启动时库还没建好
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification
                                                      object:nil
                                                       queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(NSNotification *note) {
        static int times = 0;
        if (times++ < 3) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                RunOnce(@"回到前台");
            });
        }
    }];
}
