//
//  Tweak.m  —— ETSInject v5
//  注入到 E听说中学（com.ets100.ets）进程内运行。
//
//  v1: 启动扫 papers、把 paperQuest/homeworkQuest 标完成
//  v2: hook 试卷页 WebView，注入自动答题 JS
//  v3: 反检测（隐藏 embedded.mobileprovision + 吞「当前APP存在异常」弹窗）
//  v4: 不再只依赖某个 VC 的 delegate —— 遍历所有实现 delegate 的类 + 视图树轮询找 WebView
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <sqlite3.h>
#include <stdlib.h>

static NSString *const kLogName = @"etsinject.log";
static NSMutableArray<NSString *> *gAnswers;
static NSMutableSet<NSString *> *gVisitedURLs;
static NSMutableDictionary<NSString *, NSValue *> *gOrigIMPs;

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
    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableArray *queue = [NSMutableArray arrayWithObject:docs];
    NSInteger depth = 0;

    while (queue.count && depth < 3) {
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

static NSInteger TableRows(sqlite3 *db, NSString *table) {
    sqlite3_stmt *stmt = NULL;
    NSString *sql = [NSString stringWithFormat:@"SELECT count(*) FROM %@", table];
    if (sqlite3_prepare_v2(db, sql.UTF8String, -1, &stmt, NULL) != SQLITE_OK) return -1;
    NSInteger n = -1;
    if (sqlite3_step(stmt) == SQLITE_ROW) n = sqlite3_column_int64(stmt, 0);
    sqlite3_finalize(stmt);
    return n;
}

static NSInteger MarkDatabases(NSString *docs) {
    NSInteger total = 0;
    NSArray<NSString *> *dbs = FindDatabases(docs);
    ILog(@"数据库文件 %ld 个%@", (long)dbs.count,
         dbs.count ? [@": " stringByAppendingString:[[dbs valueForKeyPath:@"@unionOfObjects.lastPathComponent"] componentsJoinedByString:@", "]] : @"");
    for (NSString *path in dbs) {
        sqlite3 *db = NULL;
        if (sqlite3_open_v2(path.UTF8String, &db, SQLITE_OPEN_READWRITE, NULL) != SQLITE_OK) continue;
        ILog(@"  %@  paperQuest=%ld homeworkQuest=%ld paperFile=%ld",
             path.lastPathComponent,
             (long)TableRows(db, @"paperQuest"),
             (long)TableRows(db, @"homeworkQuest"),
             (long)TableRows(db, @"paperFile"));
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
    NSString *answersJSON = @"[]";
    if (gAnswers.count) {
        NSData *data = [NSJSONSerialization dataWithJSONObject:gAnswers options:0 error:NULL];
        if (data) answersJSON = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    }

    return [NSString stringWithFormat:@
        "(function(){"
        "var A = %@;"
        "var probe = document.querySelector('.question1, .choose1, .choose2, .question1_on');"
        "if (!probe) { return JSON.stringify({skip:'not-ready', body: (document.body?document.body.className:'').slice(0,80)}); }"
        "var r = {url: location.href, answers: A.length, clicked: 0, results: 0, qs: [], keys: [], err: null};"
        "try {"
        "  var vm = window.templateApp || {};"
        "  r.keys = Object.keys(vm).filter(function(k){return typeof vm[k] !== 'function';}).slice(0, 30);"
        "  var nodes = document.querySelectorAll('.question1, .choose1, .choose2');"
        "  r.nodes = nodes.length;"
        "  var seen = {};"
        "  for (var i = 0; i < nodes.length; i++) {"
        "    var n = nodes[i], host = n.closest('.question1') || n;"
        "    var id = host.id || host.getAttribute('data-id') || ('#' + i);"
        "    if (!seen[id]) { seen[id] = 1; r.qs.push({id: id, cls: n.className, txt: (host.innerText||'').replace(/\\s+/g,' ').slice(0, 60)}); }"
        "  }"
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
        "      if (el.className.indexOf('choose1') >= 0) { el.className += ' choose1_selected'; } else { el.className += ' choose2_selected'; }"
        "      if (window.jQuery) { jQuery(el).trigger('click'); } else { el.click(); }"
        "      r.clicked++;"
        "    } catch(e3) { r.err = 'click:' + e3; }"
        "  }"
        "} catch(e) { r.err = String(e); }"
        "return JSON.stringify(r);"
        "})()", answersJSON];
}

static BOOL IsSkipResult(id result) {
    if (![result isKindOfClass:[NSString class]]) return NO;
    return [(NSString *)result containsString:@"not-ready"];
}

static void InjectIntoWebView(id webView) {
    if (!webView) return;
    NSString *script = AutoAnswerScript();

    if ([webView respondsToSelector:@selector(evaluateJavaScript:completionHandler:)]) {
        [(WKWebView *)webView evaluateJavaScript:script completionHandler:^(id result, NSError *error) {
            if (error) {
                ILog(@"JS 错误：%@", error.localizedDescription);
            } else if (!IsSkipResult(result)) {
                ILog(@"注入结果：%@", result);
            }
        }];
        return;
    }
    if ([webView respondsToSelector:@selector(stringByEvaluatingJavaScriptFromString:)]) {
        id result = [(UIWebView *)webView stringByEvaluatingJavaScriptFromString:script];
        if (!IsSkipResult(result)) ILog(@"注入结果：%@", result);
    }
}

#pragma mark - 找 WebView：delegate 全量 hook + 视图树轮询

static NSString *IMPKey(id self, SEL _cmd) {
    return [NSString stringWithFormat:@"%@|%@", NSStringFromClass([self class]), NSStringFromSelector(_cmd)];
}

/// 尝试推进试卷流程：提交当前题 → 下一题（最后一题后 App 自己会进结果页）
static void TriggerPaperFlow(id vc) {
    if (!vc) return;

    MarkDatabases(DocsDir());

    SEL commit = NSSelectorFromString(@"paperContentViewDidPressedCommitButton");
    if ([vc respondsToSelector:commit]) {
        ILog(@"→ 触发提交（commit）");
        ((void (*)(id, SEL))objc_msgSend)(vc, commit);
    } else {
        ILog(@"（该 VC 没有 paperContentViewDidPressedCommitButton）");
    }

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        SEL next = NSSelectorFromString(@"paperContentViewDidPressedNextButton");
        if ([vc respondsToSelector:next]) {
            ILog(@"→ 触发下一题（next）");
            ((void (*)(id, SEL))objc_msgSend)(vc, next);
        }
        SEL nextHtml = NSSelectorFromString(@"paperContentViewDidPressedNextHtmlButton");
        if ([vc respondsToSelector:nextHtml]) {
            ILog(@"→ 触发下一题（nextHtml）");
            ((void (*)(id, SEL))objc_msgSend)(vc, nextHtml);
        }
    });
}

static void InjectFromDelegate(id self, id webView) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        id wv = webView;
        if (![wv isKindOfClass:[UIView class]]) {
            @try { wv = [self valueForKey:@"webView"]; } @catch (__unused NSException *e) {}
        }
        InjectIntoWebView(wv);

        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            TriggerPaperFlow(self);
        });
    });
}

/// WKWebView delegate: -webView:didFinishNavigation:
static void ETSDidFinishNav(id self, SEL _cmd, id webView, id navigation) {
    NSValue *v = gOrigIMPs[IMPKey(self, _cmd)];
    if (v) ((void (*)(id, SEL, id, id))[v pointerValue])(self, _cmd, webView, navigation);
    InjectFromDelegate(self, webView);
}

/// UIWebView delegate: -webViewDidFinishLoad:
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

static void ScanViewTree(void) {
    @autoreleasepool {
        UIApplication *app = [UIApplication sharedApplication];
        NSArray<UIWindow *> *windows = app.windows;
        NSMutableArray<UIView *> *stack = [NSMutableArray array];
        for (UIWindow *w in windows) [stack addObject:w];

        NSInteger found = 0;
        while (stack.count) {
            UIView *v = stack.lastObject;
            [stack removeLastObject];
            if ([v isKindOfClass:[WKWebView class]] || [v isKindOfClass:[UIWebView class]]) {
                found++;
                NSString *url = nil;
                if ([v isKindOfClass:[WKWebView class]]) url = [(WKWebView *)v URL].absoluteString;
                else url = [(UIWebView *)v request].URL.absoluteString;
                if (!url.length) url = @"(no-url)";
                if (![gVisitedURLs containsObject:url]) {
                    ILog(@"发现 WebView：%@", url);
                    InjectIntoWebView(v);
                    [gVisitedURLs addObject:url];
                }
            }
            [stack addObjectsFromArray:v.subviews];
        }
        if (found && found > 0) {
            static NSInteger lastLogged = -1;
            if (found != lastLogged) { ILog(@"视图树里 WebView 数量：%ld", (long)found); lastLogged = found; }
        }
    }
}

static void StartViewPolling(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        [NSTimer scheduledTimerWithTimeInterval:2.0 repeats:YES block:^(NSTimer *timer) {
            ScanViewTree();
        }];
        ILog(@"已启动视图树轮询（2s）");
    });
}

#pragma mark - 入口

static void RunOnce(NSString *reason) {
    @autoreleasepool {
        NSString *docs = DocsDir();
        ILog(@"==== 自动注入（%@）====", reason);
        ILog(@"Documents = %@", docs);
        ScanPapers(docs);
        NSInteger changed = MarkDatabases(docs);
        ILog(@"本地库更新 %ld 行", (long)changed);
    }
}

__attribute__((constructor))
static void ETSInjectInit(void) {
    ILog(@"ETSInject v5 已加载（pid %d）", getpid());
    if (!gVisitedURLs) gVisitedURLs = [NSMutableSet set];

    InstallAntiDetection();
    InstallDelegateHooks();
    StartViewPolling();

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
