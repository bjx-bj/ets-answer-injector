//
//  Tweak.m  —— ETSInject v14
//  注入到 E听说中学（com.ets100.ets）进程内运行。
//
//  v6 依据真机日志修正了三件事：
//   1) H5 的题号是 "{stid}_{xtIndex}_{xxIndex}"，不是 .question1 容器；
//      所以答案要按 stid 精确绑定，而不是按顺序点。
//   2) 提交按钮的方法在 PaperViewController 上，WebView 的 delegate 却是别的类，
//      要顺着 parentViewController / 导航栈找到真正的 PaperViewController。
//   3) 试卷库不在 Documents —— 之前扫到的 27 个库都是日志/个推，paperQuest 表 -1。
//      改成 Documents + Library 全扫，只报含 paperQuest 的库。
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <sqlite3.h>
#include <stdlib.h>

static NSString *const kLogName = @"etsinject.log";
static NSMutableDictionary<NSString *, NSDictionary<NSString *, NSString *> *> *gAnswerMap;  // stid -> {xt -> letter}
static NSMutableSet<NSString *> *gVisitedURLs;
static NSMutableDictionary<NSString *, NSValue *> *gOrigIMPs;
static NSString *gCurrentStid;   // 最近一页的 stid（选择题页与口语题页都会更新）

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

static NSArray<NSString *> *Children(NSString *dir) {
    return [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:NULL] ?: @[];
}

#pragma mark - 试卷解析：stid -> {xt -> 答案}

static void ScanPapers(NSString *docs) {
    NSString *papers = [docs stringByAppendingPathComponent:@"common/papers"];
    if (!gAnswerMap) gAnswerMap = [NSMutableDictionary dictionary];
    [gAnswerMap removeAllObjects];

    NSInteger templates = 0, contents = 0, total = 0;
    for (NSString *folder in Children(papers)) {
        if ([folder isEqualToString:@"common"]) continue;
        NSString *dir = [papers stringByAppendingPathComponent:folder];

        if ([[NSFileManager defaultManager] fileExistsAtPath:[dir stringByAppendingPathComponent:@"res.json"]]) {
            templates++;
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
        NSString *stid = [info[@"stid"] isKindOfClass:[NSString class]] ? info[@"stid"] : [info[@"stid"] description];
        NSArray *xtlist = [info[@"xtlist"] isKindOfClass:[NSArray class]] ? info[@"xtlist"] : nil;
        if (!stid.length || !xtlist) continue;

        NSMutableDictionary *answers = [NSMutableDictionary dictionary];
        for (NSDictionary *xt in xtlist) {
            if (![xt isKindOfClass:[NSDictionary class]]) continue;
            NSString *xh = [xt[@"xt_xh"] description];
            NSString *ans = xt[@"answer"];
            if (xh.length && [ans isKindOfClass:[NSString class]] && ans.length) {
                answers[xh] = [ans uppercaseString];
                total++;
            }
        }
        if (answers.count) gAnswerMap[stid] = answers;
    }

    NSMutableArray *parts = [NSMutableArray array];
    for (NSString *stid in [gAnswerMap.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        NSDictionary *m = gAnswerMap[stid];
        NSMutableArray *pairs = [NSMutableArray array];
        for (NSString *xt in [m.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
            [pairs addObject:[NSString stringWithFormat:@"%@%@", xt, m[xt]]];
        }
        [parts addObject:[NSString stringWithFormat:@"%@{%@}", stid, [pairs componentsJoinedByString:@","]]];
    }
    ILog(@"试卷：模板 %ld，内容包 %ld，答案 %ld 条  %@",
         (long)templates, (long)contents, (long)total, [parts componentsJoinedByString:@" "]);
}

#pragma mark - 本地库

static NSArray<NSString *> *FindDatabases(void) {
    NSMutableArray *out = [NSMutableArray array];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *home = NSHomeDirectory();

    NSMutableArray *roots = [NSMutableArray array];
    [roots addObject:[home stringByAppendingPathComponent:@"Documents"]];
    [roots addObject:[home stringByAppendingPathComponent:@"Library"]];
    if ([home hasPrefix:@"/var/"]) {
        // group 容器：<...>/Shared/AppGroup/<UUID>/Documents 不扫，避免噪音
    }

    for (NSString *root in roots) {
        NSMutableArray *queue = [NSMutableArray arrayWithObject:root];
        NSInteger depth = 0;
        while (queue.count && depth < 4) {
            NSMutableArray *next = [NSMutableArray array];
            for (NSString *dir in queue) {
                for (NSString *name in Children(dir)) {
                    NSString *path = [dir stringByAppendingPathComponent:name];
                    BOOL isDir = NO;
                    if (![fm fileExistsAtPath:path isDirectory:&isDir]) continue;
                    if (isDir) {
                        [next addObject:path];
                    } else if ([name hasSuffix:@".db"] || [name hasSuffix:@".sqlite"] || [name hasSuffix:@".sqlite3"]) {
                        [out addObject:path];
                    }
                }
            }
            queue = next;
            depth++;
        }
    }
    return out;
}

static BOOL HasTable(sqlite3 *db, NSString *table) {
    NSString *check = [NSString stringWithFormat:@"SELECT count(*) FROM sqlite_master WHERE type='table' AND name='%@'", table];
    sqlite3_stmt *stmt = NULL;
    if (sqlite3_prepare_v2(db, check.UTF8String, -1, &stmt, NULL) != SQLITE_OK) return NO;
    BOOL exists = NO;
    if (sqlite3_step(stmt) == SQLITE_ROW) exists = sqlite3_column_int(stmt, 0) > 0;
    sqlite3_finalize(stmt);
    return exists;
}

static NSInteger Exec(sqlite3 *db, NSString *sql, NSString *label) {
    sqlite3_stmt *stmt = NULL;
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

static NSInteger MarkDatabases(void) {
    NSInteger total = 0;
    NSInteger touched = 0;

    for (NSString *path in FindDatabases()) {
        sqlite3 *db = NULL;
        if (sqlite3_open_v2(path.UTF8String, &db, SQLITE_OPEN_READWRITE, NULL) != SQLITE_OK) continue;

        BOOL interesting = HasTable(db, @"paperQuest") || HasTable(db, @"homeworkQuest") || HasTable(db, @"paperFile");
        if (!interesting) {
            // 第一轮想知道到底有哪些表，打一次就够
            static NSMutableSet *dumped;
            if (!dumped) dumped = [NSMutableSet set];
            NSString *name = path.lastPathComponent;
            if (![dumped containsObject:name]) {
                [dumped addObject:name];
                NSMutableArray *tables = [NSMutableArray array];
                sqlite3_stmt *stmt = NULL;
                if (sqlite3_prepare_v2(db, "SELECT name FROM sqlite_master WHERE type='table' LIMIT 8", -1, &stmt, NULL) == SQLITE_OK) {
                    while (sqlite3_step(stmt) == SQLITE_ROW) {
                        if (sqlite3_column_text(stmt, 0)) [tables addObject:[NSString stringWithUTF8String:(const char *)sqlite3_column_text(stmt, 0)]];
                    }
                    sqlite3_finalize(stmt);
                }
                ILog(@"  表(%@)：%@", name, [tables componentsJoinedByString:@","]);
            }
            sqlite3_close(db);
            continue;
        }
        touched++;
        ILog(@"试卷库：%@", [path stringByReplacingOccurrencesOfString:NSHomeDirectory() withString:@"~"]);

        total += Exec(db,
            @"UPDATE paperQuest SET finishTime = CAST(strftime('%s','now') AS INTEGER), "
            @"score = COALESCE(maxScore,0), "
            @"result = CASE WHEN result IS NULL OR result = '' THEN 'injected' ELSE result END, "
            @"isSync = 0 WHERE finishTime IS NULL OR finishTime = 0", @"paperQuest");
        total += Exec(db,
            @"UPDATE homeworkQuest SET finishTime = CAST(strftime('%s','now') AS INTEGER), "
            @"score = COALESCE(maxScore,0), "
            @"result = CASE WHEN result IS NULL OR result = '' THEN 'injected' ELSE result END, "
            @"isSync = 0 WHERE finishTime IS NULL OR finishTime = 0", @"homeworkQuest");
        total += Exec(db,
            @"UPDATE paperFile SET completion = 1, evalStatus = 1, "
            @"score = COALESCE(maxScore, score) WHERE completion IS NULL OR completion < 1", @"paperFile");
        total += Exec(db,
            @"UPDATE homework SET completion = 1, evalStatus = 1, "
            @"score = COALESCE(maxScore, score) WHERE completion IS NULL OR completion < 1", @"homework");
        sqlite3_close(db);
    }
    ILog(@"试卷库 %ld 个，合计更新 %ld 行", (long)touched, (long)total);
    return total;
}

/// 用 App 自带的 Realm 框架打开 realm，列出所有类与行数
static void DumpRealm(void) {
    static BOOL done = NO;
    if (done) return;
    done = YES;

    Class realmCls = NSClassFromString(@"RLMRealm");
    Class cfgCls = NSClassFromString(@"RLMRealmConfiguration");
    if (!realmCls || !cfgCls) {
        ILog(@"Realm 框架不可用（RLMRealm=%@ cfg=%@）", realmCls, cfgCls);
        return;
    }

    // RLMRealm 有哪些类方法？先打出来，避免再猜错
    NSMutableArray *classMethods = [NSMutableArray array];
    unsigned int mc = 0;
    Method *list = class_copyMethodList(object_getClass((id)realmCls), &mc);
    for (unsigned i = 0; i < mc; i++) {
        NSString *name = NSStringFromSelector(method_getName(list[i]));
        if ([name hasPrefix:@"realm"] || [name hasPrefix:@"default"] || [name containsString:@"Configuration"]) {
            [classMethods addObject:name];
        }
    }
    free(list);
    ILog(@"RLMRealm 类方法：%@", [classMethods componentsJoinedByString:@", "]);

    id cfg = ((id (*)(id, SEL))objc_msgSend)((id)cfgCls, @selector(defaultConfiguration));
    NSURL *defaultURL = nil;
    @try {
        defaultURL = ((id (*)(id, SEL))objc_msgSend)(cfg, @selector(fileURL));
        ILog(@"默认 realm：%@", defaultURL.path);
    } @catch (__unused NSException *e) {}

    NSURL *productURL = [NSURL fileURLWithPath:[DocsDir() stringByAppendingPathComponent:@"IFLProductDB.realm"]];

    id realm = nil;
    NSError *error = nil;

    // 1) +realmWithConfiguration:error:
    SEL sel1 = @selector(realmWithConfiguration:error:);
    if ([(id)realmCls respondsToSelector:sel1]) {
        @try {
            realm = ((id (*)(id, SEL, id, NSError **))objc_msgSend)((id)realmCls, sel1, cfg, &error);
        } @catch (NSException *e) {
            ILog(@"realmWithConfiguration:error: 抛异常：%@", e.reason);
        }
    }
    // 2) +defaultRealm
    if (!realm) {
        SEL sel2 = @selector(defaultRealm);
        if ([(id)realmCls respondsToSelector:sel2]) {
            @try { realm = ((id (*)(id, SEL))objc_msgSend)((id)realmCls, sel2); }
            @catch (NSException *e) { ILog(@"defaultRealm 抛异常：%@", e.reason); }
        }
    }
    // 3) 指定 IFLProductDB.realm 再试一次
    if (!realm) {
        @try {
            ((void (*)(id, SEL, id))objc_msgSend)(cfg, @selector(setFileURL:), productURL);
            if ([(id)realmCls respondsToSelector:sel1]) {
                realm = ((id (*)(id, SEL, id, NSError **))objc_msgSend)((id)realmCls, sel1, cfg, &error);
            }
        } @catch (NSException *e) {
            ILog(@"按 IFLProductDB 打开失败：%@", e.reason);
        }
    }

    if (!realm) {
        ILog(@"realm 打不开（error=%@）", error.localizedDescription ?: @"无");
        return;
    }
    ILog(@"realm 已打开：%@", [[realm valueForKey:@"configuration"] valueForKey:@"fileURL"] ?: @"?");

    id schema = nil;
    NSArray *all = nil;
    @try {
        schema = ((id (*)(id, SEL))objc_msgSend)(realm, @selector(schema));
        all = ((id (*)(id, SEL))objc_msgSend)(schema, @selector(objectSchema));
    } @catch (NSException *e) {
        ILog(@"读 schema 失败：%@", e.reason);
        return;
    }

    ILog(@"Realm 类 %lu 个", (unsigned long)all.count);
    for (id os in all) {
        NSString *name = nil;
        NSMutableArray *props = [NSMutableArray array];
        NSString *count = @"?";
        @try {
            name = ((id (*)(id, SEL))objc_msgSend)(os, @selector(className));
            id properties = ((id (*)(id, SEL))objc_msgSend)(os, @selector(properties));
            for (id p in properties) {
                NSString *pn = ((id (*)(id, SEL))objc_msgSend)(p, @selector(name));
                if (pn.length) [props addObject:pn];
            }
            // Realm 没有 -objectsWithClassName:，走 +[RLMObject allObjectsInRealm:]
            Class modelCls = NSClassFromString(name);
            id results = nil;
            if ([modelCls respondsToSelector:@selector(allObjectsInRealm:)]) {
                results = ((id (*)(id, SEL, id))objc_msgSend)((id)modelCls, @selector(allObjectsInRealm:), realm);
                count = [NSString stringWithFormat:@"%lu", (unsigned long)((NSUInteger (*)(id, SEL))objc_msgSend)(results, @selector(count))];
            } else {
                count = @"no-allObjects";
            }
        } @catch (NSException *e) {
            count = [@"err:" stringByAppendingString:e.reason ?: @"?"];
        }
        ILog(@"  realm.%@ [%@] 字段：%@", name ?: @"?", count, [props componentsJoinedByString:@","]);
    }
}

/// 用户目录（32 位 hex）里到底有什么 —— xml/record 有没有作答
static void DumpUserDir(void) {
    static BOOL done = NO;
    if (done) return;
    done = YES;

    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *name in Children(DocsDir())) {
        BOOL isHex = (name.length == 32);
        for (NSUInteger i = 0; isHex && i < name.length; i++) {
            unichar c = [name characterAtIndex:i];
            if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F'))) isHex = NO;
        }
        if (!isHex) continue;

        NSString *dir = [DocsDir() stringByAppendingPathComponent:name];
        ILog(@"用户目录 %@：", name);
        for (NSString *sub in Children(dir)) {
            NSString *path = [dir stringByAppendingPathComponent:sub];
            BOOL isDir = NO;
            [fm fileExistsAtPath:path isDirectory:&isDir];
            if (isDir) {
                NSArray *files = Children(path);
                ILog(@"  %@/：%lu 个  %@", sub, (unsigned long)files.count,
                     [[files subarrayWithRange:NSMakeRange(0, MIN(files.count, 6))] componentsJoinedByString:@","]);
            } else {
                NSDictionary *attr = [fm attributesOfItemAtPath:path error:nil];
                ILog(@"  %@（%llu B）", sub, [attr[NSFileSize] unsignedLongLongValue]);
            }
        }
    }
}

/// 打一次存储目录结构，定位真正的库到底在哪
static void DumpStorage(void) {
    static BOOL done = NO;
    if (done) return;
    done = YES;

    NSString *home = NSHomeDirectory();
    NSFileManager *fm = [NSFileManager defaultManager];
    ILog(@"存储树：%@", home);

    NSArray *roots = @[@"Documents", @"Library", @"Library/Application Support", @"Library/Caches", @"Library/Preferences", @"tmp"];
    for (NSString *rel in roots) {
        NSString *dir = [home stringByAppendingPathComponent:rel];
        NSArray *items = Children(dir);
        if (!items.count) continue;
        NSMutableArray *names = [NSMutableArray array];
        for (NSString *name in items) {
            BOOL isDir = NO;
            [fm fileExistsAtPath:[dir stringByAppendingPathComponent:name] isDirectory:&isDir];
            [names addObject:isDir ? [name stringByAppendingString:@"/"] : name];
        }
        ILog(@"  %@：%@", rel, [names componentsJoinedByString:@", "]);
    }

    // .realm 也要看一眼
    NSMutableArray *realms = [NSMutableArray array];
    for (NSString *rel in @[@"Documents", @"Library"]) {
        NSString *dir = [home stringByAppendingPathComponent:rel];
        NSMutableArray *queue = [NSMutableArray arrayWithObject:dir];
        NSInteger depth = 0;
        while (queue.count && depth < 3) {
            NSMutableArray *next = [NSMutableArray array];
            for (NSString *d in queue) {
                for (NSString *name in Children(d)) {
                    NSString *p = [d stringByAppendingPathComponent:name];
                    BOOL isDir = NO;
                    if (![fm fileExistsAtPath:p isDirectory:&isDir]) continue;
                    if (isDir) [next addObject:p];
                    else if ([name hasSuffix:@".realm"]) [realms addObject:name];
                }
            }
            queue = next;
            depth++;
        }
    }
    ILog(@"  realm 文件：%@", realms.count ? [realms componentsJoinedByString:@", "] : @"无");

    // 试卷相关目录再看一层
    for (NSString *rel in @[@"Documents/93382140dd3d913e82783f94ea0f2b17", @"Documents/LoadControl",
                            @"Documents/correctTask", @"Documents/GtkDB", @"Documents/ETSEvaluateUpload"]) {
        NSString *dir = [home stringByAppendingPathComponent:rel];
        NSArray *items = Children(dir);
        if (!items.count) continue;
        ILog(@"  %@：%@", rel, [[items subarrayWithRange:NSMakeRange(0, MIN(items.count, 15))] componentsJoinedByString:@", "]);
    }
}

#pragma mark - 反检测

static BOOL IsProvisionPath(NSString *path) {
    return [path isKindOfClass:[NSString class]] &&
           [path.lastPathComponent isEqualToString:@"embedded.mobileprovision"];
}

static BOOL (*gOrigFileExists)(id, SEL, NSString *);
static BOOL ETSFileExists(id self, SEL _cmd, NSString *path) {
    if (IsProvisionPath(path)) return NO;
    return gOrigFileExists(self, _cmd, path);
}

static id (*gOrigAttributes)(id, SEL, NSString *, NSError **);
static id ETSAttributes(id self, SEL _cmd, NSString *path, NSError **error) {
    if (IsProvisionPath(path)) {
        if (error) *error = [NSError errorWithDomain:NSCocoaErrorDomain code:260 userInfo:nil];
        return nil;
    }
    return gOrigAttributes(self, _cmd, path, error);
}

static id (*gOrigDataWithContents)(id, SEL, NSString *);
static id ETSDataWithContents(id self, SEL _cmd, NSString *path) {
    if (IsProvisionPath(path)) return nil;
    return gOrigDataWithContents(self, _cmd, path);
}

static id (*gOrigContentsAtPath)(id, SEL, NSString *);
static id ETSContentsAtPath(id self, SEL _cmd, NSString *path) {
    if (IsProvisionPath(path)) return nil;
    return gOrigContentsAtPath(self, _cmd, path);
}

static void (*gOrigPresent)(id, SEL, UIViewController *, BOOL, void (^)(void));
static void ETSPresent(id self, SEL _cmd, UIViewController *vc, BOOL animated, void (^completion)(void)) {
    @try {
        if ([vc isKindOfClass:[UIAlertController class]]) {
            UIAlertController *alert = (UIAlertController *)vc;
            NSString *text = [NSString stringWithFormat:@"%@ %@", alert.title ?: @"", alert.message ?: @""];
            if ([text containsString:@"存在异常"] || [text containsString:@"卸载后到应用市场"]) {
                ILog(@"已拦截弹窗：%@", text);
                if (completion) completion();
                return;
            }
        }
    } @catch (__unused NSException *e) {}
    gOrigPresent(self, _cmd, vc, animated, completion);
}

static void SwizzleInstance(Class cls, SEL sel, IMP newImp, IMP *outOrig) {
    if (!cls || !sel) return;
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return;
    if (outOrig) *outOrig = method_getImplementation(m);
    method_setImplementation(m, newImp);
}

static void InstallAntiDetection(void) {
    Class fm = [NSFileManager class];
    SwizzleInstance(fm, @selector(fileExistsAtPath:), (IMP)ETSFileExists, (IMP *)&gOrigFileExists);
    SwizzleInstance(fm, @selector(attributesOfItemAtPath:error:), (IMP)ETSAttributes, (IMP *)&gOrigAttributes);
    SwizzleInstance(fm, @selector(contentsAtPath:), (IMP)ETSContentsAtPath, (IMP *)&gOrigContentsAtPath);

    Method m = class_getClassMethod([NSData class], @selector(dataWithContentsOfFile:));
    if (m) {
        gOrigDataWithContents = (void *)method_getImplementation(m);
        method_setImplementation(m, (IMP)ETSDataWithContents);
    }

    SwizzleInstance([UIViewController class], @selector(presentViewController:animated:completion:),
                    (IMP)ETSPresent, (IMP *)&gOrigPresent);
    ILog(@"已安装反检测 hook（provision / 异常弹窗）");
}

#pragma mark - H5 注入

static NSString *AutoAnswerScript(void) {
    NSString *mapJSON = @"{}";
    if (gAnswerMap.count) {
        NSData *data = [NSJSONSerialization dataWithJSONObject:gAnswerMap options:0 error:NULL];
        if (data) mapJSON = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    }

    return [NSString stringWithFormat:@
        "(function(){"
        "var MAP = %@;"
        "var opts = document.querySelectorAll('.choose1, .choose2');"
        "if (!opts.length) {"
        "  var sid = '';"
        "  var mm = (location.search + location.hash).match(/(\\d{6})/);"
        "  if (mm) sid = mm[1];"
        "  if (!sid && document.body) sid = document.body.getAttribute('data-stid') || '';"
        "  return JSON.stringify({skip:'not-ready', sid: sid});"
        "}"
        "var byQ = {}, order = [];"
        "for (var i = 0; i < opts.length; i++) {"
        "  var el = opts[i];"
        "  var m = /^(\\d+)_(\\d+)_(\\d+)$/.exec(el.id || '');"
        "  if (!m) continue;"
        "  var key = m[1] + '_' + m[2];"
        "  if (!byQ[key]) { byQ[key] = []; order.push(key); }"
        "  byQ[key].push(el);"
        "}"
        "var out = {stid: [], clicked: 0, already: 0, miss: 0};"
        "for (var k = 0; k < order.length; k++) {"
        "  var key = order[k], parts = key.split('_'), stid = parts[0], xt = parts[1];"
        "  var ans = MAP[stid] && MAP[stid][xt];"
        "  if (!ans) { out.miss++; continue; }"
        "  if (out.stid.indexOf(stid) < 0) out.stid.push(stid);"
        "  var group = byQ[key];"
        "  group.sort(function(a,b){ return parseInt(a.id.split('_')[2],10) - parseInt(b.id.split('_')[2],10); });"
        "  var pos = ans.toUpperCase().charCodeAt(0) - 65;"
        "  var target = group[pos];"
        "  if (!target) { out.miss++; continue; }"
        "  if ((target.className || '').indexOf('_selected') >= 0) { out.already++; continue; }"
        "  try {"
        "    target.dispatchEvent(new MouseEvent('click', {bubbles:true, cancelable:true, view:window}));"
        "    if ((target.className || '').indexOf('_selected') < 0 && window.jQuery) { jQuery(target).trigger('click'); }"
        "    out.clicked++;"
        "  } catch (e) { out.err = String(e); }"
        "}"
        "out.total = opts.length;"
        "return JSON.stringify(out);"
        "})()", mapJSON];
}

static BOOL IsSkipResult(id result) {
    return [result isKindOfClass:[NSString class]] && [(NSString *)result containsString:@"not-ready"];
}

/// 上一页点选了几道题（TriggerPaperFlow 据此决定要不要提交）
static int gLastClicked = 0;

static void ParseClicked(id result) {
    if (![result isKindOfClass:[NSString class]]) return;
    NSString *text = (NSString *)result;

    // stid：优先取 "stid":["377930"] 里第一个
    NSRange r = [text rangeOfString:@"\"stid\":[\""];
    if (r.location != NSNotFound) {
        NSUInteger start = NSMaxRange(r);
        NSUInteger end = start;
        while (end < text.length && [text characterAtIndex:end] != '"') end++;
        if (end > start) gCurrentStid = [text substringWithRange:NSMakeRange(start, end - start)];
    }
    // 备用："sid":"377933"（口语题页面没有选项时由 JS 从 URL 里猜）
    NSRange s = [text rangeOfString:@"\"sid\":\""];
    if (s.location != NSNotFound) {
        NSUInteger start = NSMaxRange(s);
        NSUInteger end = start;
        while (end < text.length && [text characterAtIndex:end] != '"') end++;
        if (end > start) gCurrentStid = [text substringWithRange:NSMakeRange(start, end - start)];
    }

    NSRange c = [text rangeOfString:@"\"clicked\":"];
    if (c.location == NSNotFound) return;
    NSString *rest = [text substringFromIndex:NSMaxRange(c)];
    int value = 0;
    for (NSUInteger i = 0; i < rest.length; i++) {
        unichar ch = [rest characterAtIndex:i];
        if (ch >= '0' && ch <= '9') value = value * 10 + (ch - '0');
        else break;
    }
    gLastClicked = value;
}

static void InjectIntoWebView(id webView) {
    if (!webView) return;
    NSString *script = AutoAnswerScript();

    if ([webView respondsToSelector:@selector(evaluateJavaScript:completionHandler:)]) {
        [(WKWebView *)webView evaluateJavaScript:script completionHandler:^(id result, NSError *error) {
            if (error) ILog(@"JS 错误：%@", error.localizedDescription);
            else if (!IsSkipResult(result)) { ParseClicked(result); ILog(@"注入结果：%@", result); }
        }];
        return;
    }
    if ([webView respondsToSelector:@selector(stringByEvaluatingJavaScriptFromString:)]) {
        id result = [(UIWebView *)webView stringByEvaluatingJavaScriptFromString:script];
        if (!IsSkipResult(result)) { ParseClicked(result); ILog(@"注入结果：%@", result); }
    }
}

#pragma mark - 找 PaperViewController

static id FindInStack(UIViewController *vc) {
    if (!vc) return nil;
    if ([vc respondsToSelector:@selector(paperContentViewDidPressedCommitButton)]) return vc;
    for (UIViewController *child in vc.childViewControllers) {
        id found = FindInStack(child);
        if (found) return found;
    }
    if ([vc isKindOfClass:[UINavigationController class]]) {
        for (UIViewController *child in ((UINavigationController *)vc).viewControllers) {
            id found = FindInStack(child);
            if (found) return found;
        }
    }
    if ([vc isKindOfClass:[UITabBarController class]]) {
        id found = FindInStack(((UITabBarController *)vc).selectedViewController);
        if (found) return found;
    }
    return FindInStack(vc.presentedViewController);
}

/// 结果页 / 结束页是否已经在最上层 —— 到了就别再调 next，否则踩已释放的 model
static BOOL IsResultPageVisible(void) {
    UIViewController *top = nil;
    for (UIWindow *w in [UIApplication sharedApplication].windows) {
        if (w.isKeyWindow) { top = w.rootViewController; break; }
    }
    if (!top) top = [UIApplication sharedApplication].windows.firstObject.rootViewController;
    while (top.presentedViewController) top = top.presentedViewController;
    if ([top isKindOfClass:[UINavigationController class]]) top = ((UINavigationController *)top).topViewController;
    if (!top) return NO;
    NSString *cls = NSStringFromClass([top class]);
    return [cls containsString:@"Result"] || [cls containsString:@"Finish"];
}

static id ResolvePaperController(id from) {    UIViewController *vc = [from isKindOfClass:[UIViewController class]] ? (UIViewController *)from : nil;
    while (vc) {
        if ([vc respondsToSelector:@selector(paperContentViewDidPressedCommitButton)]) return vc;
        vc = vc.parentViewController;
    }
    for (UIWindow *w in [UIApplication sharedApplication].windows) {
        id found = FindInStack(w.rootViewController);
        if (found) return found;
    }
    return nil;
}

static void TriggerPaperFlow(id delegate) {
    static int flowCount = 0;
    if (++flowCount > 60) {
        ILog(@"触发次数到上限，停止");
        return;
    }
    if (IsResultPageVisible()) {
        ILog(@"已在结果页，停止触发");
        return;
    }
    MarkDatabases();

    id paper = ResolvePaperController(delegate);
    if (!paper) {
        ILog(@"没找到 PaperViewController（提交方法无处可调）");
        return;
    }

    BOOL didClick = gLastClicked > 0;
    gLastClicked = 0;

    // 只有真的点中过选项才提交；口语题这类没有选项的页面直接跳过（next）
    if (didClick) {
        SEL commit = NSSelectorFromString(@"paperContentViewDidPressedCommitButton");
        if ([paper respondsToSelector:commit]) {
            ILog(@"→ 触发提交（本页点选过）");
            ((void (*)(id, SEL))objc_msgSend)(paper, commit);
        }
    } else {
        ILog(@"→ 本页没有可点选项，直接跳过");
    }

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        for (NSString *name in @[@"paperContentViewDidPressedNextButton", @"paperContentViewDidPressedNextHtmlButton"]) {
            SEL sel = NSSelectorFromString(name);
            if ([paper respondsToSelector:sel]) {
                ILog(@"→ 触发 %@", name);
                ((void (*)(id, SEL))objc_msgSend)(paper, sel);
            }
        }
    });
}

#pragma mark - delegate hook

static NSString *IMPKey(id self, SEL _cmd) {
    return [NSString stringWithFormat:@"%@|%@", NSStringFromClass([self class]), NSStringFromSelector(_cmd)];
}

static void InjectFromDelegate(id self, id webView) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        id wv = webView;
        if (![wv isKindOfClass:[UIView class]]) {
            @try { wv = [self valueForKey:@"webView"]; } @catch (__unused NSException *e) {}
        }
        InjectIntoWebView(wv);

        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            TriggerPaperFlow(self);
        });
    });
}

static void ETSDidFinishNav(id self, SEL _cmd, id webView, id navigation) {
    NSValue *v = gOrigIMPs[IMPKey(self, _cmd)];
    if (v) ((void (*)(id, SEL, id, id))[v pointerValue])(self, _cmd, webView, navigation);
    InjectFromDelegate(self, webView);
}

static void ETSDidFinishLoad(id self, SEL _cmd, id webView) {
    NSValue *v = gOrigIMPs[IMPKey(self, _cmd)];
    if (v) ((void (*)(id, SEL, id))[v pointerValue])(self, _cmd, webView);
    InjectFromDelegate(self, webView);
}

static void HookOne(Class cls, SEL sel, IMP replacement, NSInteger *hooked) {
    unsigned int mc = 0;
    Method *list = class_copyMethodList(cls, &mc);
    BOOL own = NO;
    for (unsigned j = 0; j < mc; j++) {
        if (method_getName(list[j]) == sel) { own = YES; break; }
    }
    free(list);
    if (!own) return;

    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return;
    NSString *key = [NSString stringWithFormat:@"%@|%@", NSStringFromClass(cls), NSStringFromSelector(sel)];
    if (gOrigIMPs[key]) return;
    gOrigIMPs[key] = [NSValue valueWithPointer:method_getImplementation(m)];
    method_setImplementation(m, replacement);
    (*hooked)++;
}

static void InstallDelegateHooks(void) {
    if (!gOrigIMPs) gOrigIMPs = [NSMutableDictionary dictionary];
    SEL navSel = NSSelectorFromString(@"webView:didFinishNavigation:");
    SEL loadSel = NSSelectorFromString(@"webViewDidFinishLoad:");

    int count = objc_getClassList(NULL, 0);
    if (count <= 0) return;
    Class *classes = (Class *)malloc(sizeof(Class) * count);
    count = objc_getClassList(classes, count);

    NSInteger hooked = 0;
    for (int i = 0; i < count; i++) {
        HookOne(classes[i], navSel, (IMP)ETSDidFinishNav, &hooked);
        HookOne(classes[i], loadSel, (IMP)ETSDidFinishLoad, &hooked);
    }
    free(classes);
    ILog(@"delegate hook：%ld 个类的方法", (long)hooked);
}

#pragma mark - 视图树轮询

static void ScanViewTree(void) {
    @autoreleasepool {
        NSMutableArray<UIView *> *stack = [NSMutableArray array];
        for (UIWindow *w in [UIApplication sharedApplication].windows) [stack addObject:w];

        while (stack.count) {
            UIView *v = stack.lastObject;
            [stack removeLastObject];
            if ([v isKindOfClass:[WKWebView class]] || [v isKindOfClass:[UIWebView class]]) {
                NSString *url = nil;
                if ([v isKindOfClass:[WKWebView class]]) url = [(WKWebView *)v URL].absoluteString;
                else url = [(UIWebView *)v request].URL.absoluteString;
                if (!url.length) url = @"(no-url)";
                if (![gVisitedURLs containsObject:url]) {
                    ILog(@"发现 WebView：%@", url);
                    InjectIntoWebView(v);
                    [gVisitedURLs addObject:url];
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                        TriggerPaperFlow(v);
                    });
                }
            }
            [stack addObjectsFromArray:v.subviews];
        }
    }
}

static void StartViewPolling(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        [NSTimer scheduledTimerWithTimeInterval:0.3 repeats:YES block:^(NSTimer *timer) {
            ScanViewTree();
        }];
        ILog(@"已启动视图树轮询（2s）");
    });
}

#pragma mark - 结果页：强制显示满分
//
// 注意签名：reloadScore:totalScore:scaleScore: 的 type encoding 是
//   v40@0:8d16d24d32  —— 三个参数都是 double！
// v11 用 id 传参直接把 double 当指针用了，结果页一出现就崩。

static void (*gOrigReloadScore)(id, SEL, double, double, double);
static void ETSReloadScore(id self, SEL _cmd, double score, double total, double scale) {
    ILog(@"结果页 reloadScore：原 %.1f / 总 %.1f → 改成满分", score, total);
    if (gOrigReloadScore) gOrigReloadScore(self, _cmd, total, total, scale);
}

static void InstallResultHooks(void) {
    Class cls = NSClassFromString(@"PaperResultBaseViewController");
    if (!cls) {
        ILog(@"没有 PaperResultBaseViewController");
        return;
    }
    SEL sel = NSSelectorFromString(@"reloadScore:totalScore:scaleScore:");
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) {
        ILog(@"没有 reloadScore:totalScore:scaleScore:");
        return;
    }
    gOrigReloadScore = (void *)method_getImplementation(m);
    method_setImplementation(m, (IMP)ETSReloadScore);
    ILog(@"已 hook 结果页 reloadScore:totalScore:scaleScore:");
}

#pragma mark - TTS：给口语题造录音

static NSMutableDictionary<NSString *, NSString *> *gSpeakText;   // stid -> 要念的文本
static NSMutableDictionary<NSString *, NSString *> *gTTSFiles;    // stid -> wav 路径

static NSString *TTSDir(void) {
    NSString *dir = [DocsDir() stringByAppendingPathComponent:@"tts"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return dir;
}

static NSData *WAVFromPCM(NSData *pcm, double sampleRate, int channels) {
    NSMutableData *out = [NSMutableData data];
    uint32_t dataSize = (uint32_t)pcm.length;
    uint32_t byteRate = (uint32_t)(sampleRate * channels * 2);
    uint16_t blockAlign = (uint16_t)(channels * 2);

    [out appendBytes:"RIFF" length:4];
    uint32_t chunk = 36 + dataSize; [out appendBytes:&chunk length:4];
    [out appendBytes:"WAVEfmt " length:8];
    uint32_t fmtSize = 16; [out appendBytes:&fmtSize length:4];
    uint16_t audioFormat = 1; [out appendBytes:&audioFormat length:2];
    uint16_t ch = (uint16_t)channels; [out appendBytes:&ch length:2];
    uint32_t sr = (uint32_t)sampleRate; [out appendBytes:&sr length:4];
    [out appendBytes:&byteRate length:4];
    [out appendBytes:&blockAlign length:2];
    uint16_t bits = 16; [out appendBytes:&bits length:2];
    [out appendBytes:"data" length:4];
    [out appendBytes:&dataSize length:4];
    [out appendData:pcm];
    return out;
}

/// 用系统 TTS 合成一句话到 wav（16bit PCM）
static BOOL SynthesizeToFile(NSString *text, NSString *path) {
    if (text.length == 0) return NO;

    AVSpeechSynthesizer *synth = [[AVSpeechSynthesizer alloc] init];
    AVSpeechUtterance *utterance = [AVSpeechUtterance speechUtteranceWithString:text];
    utterance.voice = [AVSpeechSynthesisVoice voiceWithLanguage:@"en-US"];
    utterance.rate = AVSpeechUtteranceDefaultSpeechRate;

    __block NSMutableData *pcm = [NSMutableData data];
    __block double sampleRate = 0;
    __block int channels = 1;
    __block BOOL ok = NO;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);

    [synth writeUtterance:utterance toBufferCallback:^(AVAudioBuffer *buffer) {
        if (!buffer) { ok = pcm.length > 0; dispatch_semaphore_signal(sem); return; }
        AVAudioPCMBuffer *pcmBuffer = (AVAudioPCMBuffer *)buffer;
        sampleRate = pcmBuffer.format.sampleRate;
        channels = (int)pcmBuffer.format.channelCount;
        if (pcmBuffer.int16ChannelData) {
            [pcm appendBytes:pcmBuffer.int16ChannelData[0] length:pcmBuffer.frameLength * 2];
        } else if (pcmBuffer.floatChannelData) {
            float *src = pcmBuffer.floatChannelData[0];
            for (AVAudioFrameCount i = 0; i < pcmBuffer.frameLength; i++) {
                int16_t s = (int16_t)(MAX(-1.0f, MIN(1.0f, src[i])) * 32767);
                [pcm appendBytes:&s length:2];
            }
        }
    }];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_SEC)));
    if (!ok) return NO;

    NSData *wav = WAVFromPCM(pcm, sampleRate > 0 ? sampleRate : 22050, channels > 0 ? channels : 1);
    return [wav writeToFile:path atomically:YES];
}

/// 把 papers 里的口语题答案文本收集起来（role 取 std[0]，picture 取 std[0]，read 取原文）
static void CollectSpeakText(NSString *docs) {
    if (!gSpeakText) gSpeakText = [NSMutableDictionary dictionary];
    [gSpeakText removeAllObjects];

    NSString *papers = [docs stringByAppendingPathComponent:@"common/papers"];
    for (NSString *folder in Children(papers)) {
        if ([folder isEqualToString:@"common"]) continue;
        NSString *path = [[papers stringByAppendingPathComponent:folder] stringByAppendingPathComponent:@"content.json"];
        if (![[NSFileManager defaultManager] fileExistsAtPath:path]) continue;

        NSDictionary *content = LoadJSON(path);
        if (![content isKindOfClass:[NSDictionary class]]) continue;
        NSString *kind = content[@"structure_type"];
        NSDictionary *info = content[@"info"];
        if (![info isKindOfClass:[NSDictionary class]]) continue;
        NSString *stid = [info[@"stid"] description];
        if (!stid.length) continue;

        NSString *text = nil;
        if ([kind isEqualToString:@"collector.role"]) {
            NSArray *questions = info[@"question"];
            if ([questions isKindOfClass:[NSArray class]] && questions.count) {
                NSArray *std = questions.firstObject[@"std"];
                if ([std isKindOfClass:[NSArray class]] && std.count) text = std.firstObject[@"value"];
            }
        } else if ([kind isEqualToString:@"collector.picture"]) {
            NSArray *std = info[@"std"];
            if ([std isKindOfClass:[NSArray class]] && std.count) text = std.firstObject[@"value"];
        } else if ([kind isEqualToString:@"collector.read"]) {
            text = info[@"value"];
        }
        if ([text isKindOfClass:[NSString class]] && text.length) {
            NSString *plain = [text stringByReplacingOccurrencesOfString:@"<[^>]+>" withString:@" " options:NSRegularExpressionSearch range:NSMakeRange(0, text.length)];
            gSpeakText[stid] = plain;
        }
    }
    ILog(@"口语题答案文本 %lu 条", (unsigned long)gSpeakText.count);
}

static void GenerateTTSAsync(void) {
    if (!gSpeakText.count) return;
    if (!gTTSFiles) gTTSFiles = [NSMutableDictionary dictionary];

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        for (NSString *stid in gSpeakText) {
            NSString *path = [TTSDir() stringByAppendingPathComponent:[stid stringByAppendingString:@".wav"]];
            if ([[NSFileManager defaultManager] fileExistsAtPath:path]) {
                gTTSFiles[stid] = path;
                continue;
            }
            BOOL ok = SynthesizeToFile(gSpeakText[stid], path);
            if (ok) {
                gTTSFiles[stid] = path;
                ILog(@"TTS %@ 生成成功", stid);
            } else {
                ILog(@"TTS %@ 失败", stid);
            }
        }
        ILog(@"TTS 就绪 %lu 条", (unsigned long)gTTSFiles.count);
    });
}

/// 录音目录：<Documents>/<32hex>/record
static NSString *RecordDir(void) {
    for (NSString *name in Children(DocsDir())) {
        if (name.length != 32) continue;
        NSString *dir = [[DocsDir() stringByAppendingPathComponent:name] stringByAppendingPathComponent:@"record"];
        if ([[NSFileManager defaultManager] fileExistsAtPath:dir]) return dir;
    }
    return nil;
}

/// 监听新录音：一旦出现就用当前 stid 的 TTS 覆盖（原文件留 .orig）
static void WatchRecordings(void) {
    static NSMutableSet<NSString *> *seen;
    if (!seen) seen = [NSMutableSet set];

    NSString *dir = RecordDir();
    if (!dir) return;

    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *name in Children(dir)) {
        NSString *path = [dir stringByAppendingPathComponent:name];
        NSDictionary *attr = [fm attributesOfItemAtPath:path error:nil];
        NSDate *mtime = attr[NSFileModificationDate];
        if (!mtime) continue;
        // 只处理最近 30 秒内写过的文件
        if ([[NSDate date] timeIntervalSinceDate:mtime] > 30) continue;

        NSString *key = [NSString stringWithFormat:@"%@-%.0f", name, mtime.timeIntervalSince1970];
        if ([seen containsObject:key]) continue;
        [seen addObject:key];

        ILog(@"发现新录音：%@", name);
        NSString *stid = gCurrentStid;
        NSString *tts = stid ? gTTSFiles[stid] : nil;
        if (!tts) {
            ILog(@"  没有对应 TTS（stid=%@），跳过替换", stid ?: @"?");
            continue;
        }
        NSString *backup = [path stringByAppendingString:@".orig"];
        if (![fm fileExistsAtPath:backup]) [fm copyItemAtPath:path toPath:backup error:nil];
        NSError *err = nil;
        if ([fm copyItemAtPath:tts toPath:path error:&err]) {
            ILog(@"  已用 TTS 覆盖录音（stid=%@）", stid);
        } else {
            ILog(@"  覆盖失败：%@", err.localizedDescription);
        }
    }
}

static void StartRecordWatch(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        [NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES block:^(NSTimer *timer) {
            WatchRecordings();
        }];
        ILog(@"已启动录音监听（1s）");
    });
}

#pragma mark - 入口

static void RunOnce(NSString *reason) {
    @autoreleasepool {
        ILog(@"==== 自动注入（%@）====", reason);
        DumpStorage();
        DumpUserDir();
        DumpRealm();
        ScanPapers(DocsDir());
        MarkDatabases();
    }
}

__attribute__((constructor))
static void ETSInjectInit(void) {
    ILog(@"ETSInject v14 已加载（pid %d）", getpid());
    if (!gVisitedURLs) gVisitedURLs = [NSMutableSet set];

    InstallAntiDetection();
    // 不再 hook 结果页 UI：用户要真实上传的数据
    InstallDelegateHooks();
    StartViewPolling();
    StartRecordWatch();

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        RunOnce(@"启动 3s");
        CollectSpeakText(DocsDir());
        GenerateTTSAsync();
    });

    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification
                                                      object:nil
                                                       queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(NSNotification *note) {
        static int times = 0;
        if (times++ < 2) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                RunOnce(@"回到前台");
            });
        }
    }];
}
