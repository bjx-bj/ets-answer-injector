//
//  Tweak.m  —— ETSInject v2
//  注入到 E听说中学（com.ets100.ets）进程内运行。
//
//  v1: 启动后扫 papers、把 paperQuest/homeworkQuest 标完成
//  v2: 额外 hook 试卷页的 WebView，在页面加载完后注入 JS：
//      · 把解析出的客观题答案交给页面
//      · 按顺序尝试点选正确答案（.choose1 / .choose2）
//      · 回落：调 etsCommon.setChooseAnswer 让结果页显示全对
//      · 把页面结构（题号/选项/templateApp 键）回传给 native，写进日志
//
//  跑在 EtsStudent 自己进程里，所以 NSHomeDirectory()/Documents 就是它的数据目录，
//  不需要 worse_query，也不需要 App Group。
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>
#import <objc/runtime.h>
#import <sqlite3.h>

static NSString *const kLogName = @"etsinject.log";
static NSMutableArray<NSString *> *gAnswers;      // 顺序排列的客观题答案字母
static NSMutableSet<NSString *> *gVisitedURLs;    // 每张卷只注入一次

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

#pragma mark - 试卷解析

static NSInteger ScanPapers(NSString *docs) {
    NSString *papers = [docs stringByAppendingPathComponent:@"common/papers"];
    NSInteger templates = 0, contents = 0;

    if (!gAnswers) gAnswers = [NSMutableArray array];
    [gAnswers removeAllObjects];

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
        NSArray *xtlist = [info isKindOfClass:[NSDictionary class]] ? info[@"xtlist"] : nil;
        if (![xtlist isKindOfClass:[NSArray class]]) continue;

        for (NSDictionary *xt in xtlist) {
            if (![xt isKindOfClass:[NSDictionary class]]) continue;
            NSString *answer = xt[@"answer"];
            if ([answer isKindOfClass:[NSString class]] && answer.length) {
                [gAnswers addObject:answer];
            }
        }
    }

    ILog(@"试卷：模板 %ld，内容包 %ld，客观题答案 %ld 条：%@",
         (long)templates, (long)contents, (long)gAnswers.count,
         [gAnswers componentsJoinedByString:@","]);
    return gAnswers.count;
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

    if (sqlite3_prepare_v2(db, sql.UTF8String, -1, &stmt, NULL) != SQLITE_OK) return 0;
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
        if (sqlite3_open_v2(path.UTF8String, &db, SQLITE_OPEN_READWRITE, NULL) != SQLITE_OK) continue;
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

#pragma mark - 反检测
//
// E听说 启动时会读 <bundle>/embedded.mobileprovision，把里面的
// application-identifier 和硬编码的 AUF5QKR5KP.com.ets100.ets 比对；
// 文件不存在时它自己会走 "fail but pass: provision file is not exist" 分支。
// 重签名后 provision 一定存在且 team 不匹配 → 弹「当前APP存在异常」。
// 所以这里把"这个文件不存在"这个事实喂给它，另外顺手吞掉那条弹窗。

static BOOL IsProvisionPath(NSString *path) {
    return [path isKindOfClass:[NSString class]] &&
           [path.lastPathComponent isEqualToString:@"embedded.mobileprovision"];
}

static BOOL (*gOrigFileExists)(id, SEL, NSString *);
static BOOL ETSFileExists(id self, SEL _cmd, NSString *path) {
    if (IsProvisionPath(path)) {
        ILog(@"拦截 fileExistsAtPath: %@", path.lastPathComponent);
        return NO;
    }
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
    if (IsProvisionPath(path)) {
        ILog(@"拦截 dataWithContentsOfFile: %@", path.lastPathComponent);
        return nil;
    }
    return gOrigDataWithContents(self, _cmd, path);
}

static id (*gOrigContentsAtPath)(id, SEL, NSString *);
static id ETSContentsAtPath(id self, SEL _cmd, NSString *path) {
    if (IsProvisionPath(path)) return nil;
    return gOrigContentsAtPath(self, _cmd, path);
}

/// 吞掉「当前APP存在异常」这类弹窗，避免挡住主流程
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

    Class data = [NSData class];
    Method m = class_getClassMethod(data, @selector(dataWithContentsOfFile:));
    if (m) {
        gOrigDataWithContents = (void *)method_getImplementation(m);
        method_setImplementation(m, (IMP)ETSDataWithContents);
    }

    SwizzleInstance([UIViewController class], @selector(presentViewController:animated:completion:),
                    (IMP)ETSPresent, (IMP *)&gOrigPresent);

    ILog(@"已安装反检测 hook（provision / 异常弹窗）");
}

#pragma mark - H5 注入

/// 页面里用的自动答题脚本：返回一段 JSON 报告给 native
static NSString *AutoAnswerScript(void) {
    NSString *answersJSON = @"[]";
    if (gAnswers.count) {
        NSData *data = [NSJSONSerialization dataWithJSONObject:gAnswers options:0 error:NULL];
        if (data) answersJSON = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    }

    return [NSString stringWithFormat:@
        "(function(){"
        "var A = %@;"
        "var r = {url: location.href, answers: A.length, clicked: 0, results: 0, qs: [], keys: [], err: null};"
        "try {"
        "  var vm = window.templateApp || {};"
        "  r.keys = Object.keys(vm).filter(function(k){return typeof vm[k] !== 'function';}).slice(0, 30);"
        "  var nodes = document.querySelectorAll('.question1, .choose1, .choose2');"
        "  r.nodes = nodes.length;"
        // 1) 结构探针：题号 + 选项文本
        "  var seen = {};"
        "  for (var i = 0; i < nodes.length; i++) {"
        "    var n = nodes[i], host = n.closest('.question1') || n;"
        "    var id = host.id || host.getAttribute('data-id') || ('#' + i);"
        "    if (!seen[id]) { seen[id] = 1; r.qs.push({id: id, cls: n.className, txt: (host.innerText||'').replace(/\\s+/g,' ').slice(0, 60)}); }"
        "  }"
        // 2) 结果态：页面已渲染答案时，直接改成全对
        "  if (typeof etsCommon !== 'undefined' && etsCommon.setChooseAnswer && window.__etsScore) {"
        "    var arr = [];"
        "    for (var id2 in seen) {"
        "      arr.push({number: id2.replace(/^#/, ''), score: 100, all_score: 100, stander_ans: (A[0]||'A'), user_ans: (A[0]||'A')});"
        "    }"
        "    try { etsCommon.setChooseAnswer(arr); r.results = arr.length; } catch(e2) { r.err = 'score:' + e2; }"
        "  }"
        // 3) 答题态：按顺序给每题点选答案
        "  var idx = 0;"
        "  for (var id3 in seen) {"
        "    var want = A[idx++]; if (!want) break;"
        "    var host3 = document.getElementById(id3) || document.querySelector('[data-id=\"' + id3 + '\"]');"
        "    if (!host3) continue;"
        "    var opts = host3.querySelectorAll('.choose1, .choose2');"
        "    var pos = want.toUpperCase().charCodeAt(0) - 65;"
        "    if (pos < 0 || pos >= opts.length) continue;"
        "    var el = opts[pos];"
        "    try {"
        "      el.className += (el.className.indexOf('choose1') >= 0 ? ' choose1_selected' : ' choose2_selected');"
        "      if (window.jQuery) { jQuery(el).trigger('click'); } else { el.click(); }"
        "      r.clicked++;"
        "    } catch(e3) { r.err = 'click:' + e3; }"
        "  }"
        "} catch(e) { r.err = String(e); }"
        "return JSON.stringify(r);"
        "})()", answersJSON];
}

static void ReportFromWebView(id result) {
    if (![result isKindOfClass:[NSString class]]) {
        ILog(@"注入结果：%@", result);
        return;
    }
    ILog(@"注入结果：%@", result);
}

static void InjectIntoWebView(id webView) {
    if (!webView) return;
    NSString *script = AutoAnswerScript();

    if ([webView respondsToSelector:@selector(evaluateJavaScript:completionHandler:)]) {
        [(WKWebView *)webView evaluateJavaScript:script completionHandler:^(id result, NSError *error) {
            if (error) {
                ILog(@"JS 错误：%@", error.localizedDescription);
            } else {
                ReportFromWebView(result);
            }
        }];
        return;
    }
    if ([webView respondsToSelector:@selector(stringByEvaluatingJavaScriptFromString:)]) {
        id result = [(UIWebView *)webView stringByEvaluatingJavaScriptFromString:script];
        ReportFromWebView(result);
    }
}

/// -[PaperWebViewController webView:didFinishNavigation:]
static void (*gOrigDidFinishNav)(id, SEL, id, id);
static void ETSDidFinishNav(id self, SEL _cmd, id webView, id navigation) {
    if (gOrigDidFinishNav) gOrigDidFinishNav(self, _cmd, webView, navigation);

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        id wv = nil;
        @try { wv = [self valueForKey:@"webView"]; } @catch (__unused NSException *e) {}
        if (!wv && [webView isKindOfClass:[UIView class]]) wv = webView;

        NSString *url = nil;
        @try {
            id u = [wv valueForKey:@"URL"];
            if ([u isKindOfClass:[NSURL class]]) url = [(NSURL *)u absoluteString];
            if (!url.length && [wv isKindOfClass:[WKWebView class]]) url = [(WKWebView *)wv URL].absoluteString;
        } @catch (__unused NSException *e) {}
        if (url.length && [gVisitedURLs containsObject:url]) return;
        if (url.length) [gVisitedURLs addObject:url];

        ILog(@"试卷页加载完成：%@", url ?: @"(unknown)");
        InjectIntoWebView(wv);
    });
}

static void InstallWebViewHook(void) {
    if (!gVisitedURLs) gVisitedURLs = [NSMutableSet set];

    NSArray<NSString *> *classNames = @[@"PaperWebViewController", @"IFBaseWebViewController"];
    for (NSString *name in classNames) {
        Class cls = NSClassFromString(name);
        if (!cls) continue;
        SEL sel = NSSelectorFromString(@"webView:didFinishNavigation:");
        Method m = class_getInstanceMethod(cls, sel);
        if (!m) continue;
        gOrigDidFinishNav = (void *)method_getImplementation(m);
        method_setImplementation(m, (IMP)ETSDidFinishNav);
        ILog(@"已 hook %@ webView:didFinishNavigation:", name);
    }
}

#pragma mark - 入口

static void RunOnce(NSString *reason) {
    @autoreleasepool {
        NSString *docs = DocsDir();
        ILog(@"==== 自动注入（%@）====", reason);
        ScanPapers(docs);
        NSInteger changed = MarkDatabases(docs);
        ILog(@"本地库更新 %ld 行", (long)changed);
    }
}

__attribute__((constructor))
static void ETSInjectInit(void) {
    ILog(@"ETSInject v3 已加载（pid %d）", getpid());
    InstallAntiDetection();
    InstallWebViewHook();

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        RunOnce(@"启动 3s");
    });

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
