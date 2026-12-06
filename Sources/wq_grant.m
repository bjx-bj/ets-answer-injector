//
//  wq_grant.m
//  EtsAnswerInjector
//
//  wq_grant 的等价实现（流程照 WQFiles 的 WQAccess.m）：
//    <group>/Library/Caches  --rename-->  <group>/Library/Caches.wqbackup
//    symlink(target, <group>/Library/Caches)
//    container_query(class 7, group identifiers, part 3 Library/Caches, flags)
//      → container_object_get_path()  看它认为的容器
//      → container_copy_sandbox_token() → token（首段是签名，后面带路径）
//    sandbox_extension_consume() → handle
//    还原 Caches，stat(target) 验证
//

#import "wq_grant.h"
#import <Security/Security.h>
#include <dlfcn.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <xpc/xpc.h>

typedef void *(*cq_create_fn)(void);
typedef void (*cq_set_u64_fn)(void *, uint64_t);
typedef void (*cq_set_ids_fn)(void *, xpc_object_t);
typedef void *(*cq_result_fn)(void *);
typedef void (*cq_free_fn)(void *);
typedef char *(*cq_token_fn)(void *);
typedef const char *(*co_get_path_fn)(void *);
typedef int64_t (*ext_consume_fn)(const char *);

static void *gmgr;
static cq_create_fn g_create;
static cq_set_u64_fn g_class, g_flags, g_part;
static cq_set_ids_fn g_groups;
static cq_result_fn g_single;
static cq_free_fn g_free;
static cq_token_fn g_token;
static co_get_path_fn g_path;
static ext_consume_fn g_consume;

static BOOL load_mcm(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gmgr = dlopen("/usr/lib/system/libsystem_containermanager.dylib", RTLD_NOW | RTLD_LOCAL);
        if (!gmgr) return;
        g_create  = (cq_create_fn)dlsym(gmgr, "container_query_create");
        g_class   = (cq_set_u64_fn)dlsym(gmgr, "container_query_set_class");
        g_groups  = (cq_set_ids_fn)dlsym(gmgr, "container_query_set_group_identifiers");
        g_flags   = (cq_set_u64_fn)dlsym(gmgr, "container_query_operation_set_flags");
        g_part    = (cq_set_u64_fn)dlsym(gmgr, "container_query_operation_set_part");
        g_single  = (cq_result_fn)dlsym(gmgr, "container_query_get_single_result");
        g_free    = (cq_free_fn)dlsym(gmgr, "container_query_free");
        g_token   = (cq_token_fn)dlsym(gmgr, "container_copy_sandbox_token");
        g_path    = (co_get_path_fn)dlsym(gmgr, "container_object_get_path");
        g_consume = (ext_consume_fn)dlsym(RTLD_DEFAULT, "sandbox_extension_consume");
    });
    return g_create && g_class && g_groups && g_flags && g_part && g_single && g_free && g_token && g_consume;
}

static NSArray<NSString *> *app_groups(void) {    NSMutableArray<NSString *> *out = [NSMutableArray array];
    SecTaskRef task = SecTaskCreateFromSelf(kCFAllocatorDefault);
    if (!task) return out;
    CFTypeRef value = SecTaskCopyValueForEntitlement(task, CFSTR("com.apple.security.application-groups"), NULL);
    CFRelease(task);
    if (!value) return out;
    if (CFGetTypeID(value) == CFArrayGetTypeID()) {
        for (id item in (__bridge NSArray *)value) {
            if ([item isKindOfClass:[NSString class]]) [out addObject:(NSString *)item];
        }
    }
    CFRelease(value);
    return out;
}

/// 把 Caches 换成指向 target 的 symlink；返回备份路径（无则空串），失败返回 nil。
static NSString *swap_caches(NSString *library, NSString *target, NSString **why) {
    NSString *caches = [library stringByAppendingPathComponent:@"Caches"];
    NSString *backup = [caches stringByAppendingString:@".wqbackup"];
    NSFileManager *fm = [NSFileManager defaultManager];

    // 上装/崩溃可能留下半截状态：先清掉残留 symlink
    struct stat st;
    if (lstat(caches.fileSystemRepresentation, &st) == 0 && S_ISLNK(st.st_mode)) {
        unlink(caches.fileSystemRepresentation);
    }
    if (lstat(backup.fileSystemRepresentation, &st) == 0) {
        if (S_ISDIR(st.st_mode)) [fm removeItemAtPath:backup error:nil];
        else unlink(backup.fileSystemRepresentation);
    }

    BOOL hadCaches = (lstat(caches.fileSystemRepresentation, &st) == 0);
    if (hadCaches) {
        if (rename(caches.fileSystemRepresentation, backup.fileSystemRepresentation) != 0) {
            if (why) *why = [NSString stringWithFormat:@"rename(Caches) 失败 errno=%d", errno];
            return nil;
        }
    }
    if (symlink(target.fileSystemRepresentation, caches.fileSystemRepresentation) != 0) {
        int e = errno;
        if (hadCaches) rename(backup.fileSystemRepresentation, caches.fileSystemRepresentation);
        if (why) *why = [NSString stringWithFormat:@"symlink 失败 errno=%d (Library 是否可写？)", e];
        return nil;
    }
    return hadCaches ? backup : @"";
}

static void restore_caches(NSString *library, NSString *backup) {
    NSString *caches = [library stringByAppendingPathComponent:@"Caches"];
    unlink(caches.fileSystemRepresentation);
    if (backup.length > 0) {
        rename(backup.fileSystemRepresentation, caches.fileSystemRepresentation);
    } else {
        mkdir(caches.fileSystemRepresentation, 0755);
    }
}

/// token 的最后一个字段是它覆盖的路径
static NSString *token_covers(const char *token) {
    if (!token) return nil;
    const char *last = strrchr(token, ';');
    return last ? [NSString stringWithUTF8String:last + 1] : nil;
}

static int64_t query_once(NSString *group, BOOL altFlags, NSString **detail) {
    void *query = g_create();
    if (!query) return -3;

    xpc_object_t ident = xpc_string_create(group.UTF8String);
    g_class(query, 7);
    g_groups(query, ident);
    g_part(query, 3);
    g_flags(query, altFlags ? 0x0000000800000000ULL : 0x0000008000000000ULL);

    void *result = g_single(query);
    if (!result) {
        g_free(query);
        if (detail) *detail = @"query 无结果";
        return -5;
    }
    const char *path = g_path ? g_path(result) : NULL;
    char *token = g_token(result);
    if (!token) {
        g_free(query);
        if (detail) *detail = [NSString stringWithFormat:@"token 为空（query 认为容器是 %s）", path ?: "?"];
        return -6;
    }
    NSString *covers = token_covers(token);
    int64_t handle = g_consume(token);
    free(token);
    g_free(query);
    if (detail) {
        *detail = [NSString stringWithFormat:@"class=7 part=3 flags=%@ query路径=%s covers=%@ handle=%lld",
                   altFlags ? @"0x0800000000" : @"0x8000000000", path ?: "?",
                   covers ?: @"?", handle];
    }
    return handle;
}

int64_t wq_grant_target(NSString *target, NSString **detail) {    if (!load_mcm()) {
        if (detail) *detail = @"containermanager 符号缺失";
        return -2;
    }
    if (target.length == 0) {
        if (detail) *detail = @"target 为空";
        return -255;
    }

    struct stat st;
    if (lstat(target.fileSystemRepresentation, &st) != 0) {
        if (detail) *detail = [NSString stringWithFormat:@"lstat(target) 失败 errno=%d", errno];
        return -255;
    }

    NSArray<NSString *> *groups = app_groups();
    if (groups.count == 0) {
        if (detail) *detail = @"没有 App Group";
        return -1;
    }

    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableArray<NSString *> *notes = [NSMutableArray array];
    int64_t last = -5;

    for (NSString *group in groups) {
        NSURL *rootURL = [fm containerURLForSecurityApplicationGroupIdentifier:group];
        if (!rootURL) {
            [notes addObject:[NSString stringWithFormat:@"%@: 无容器", group.lastPathComponent]];
            last = -1;
            continue;
        }
        NSString *library = [rootURL.path stringByAppendingPathComponent:@"Library"];
        [fm createDirectoryAtPath:library withIntermediateDirectories:YES attributes:nil error:nil];

        for (int alt = 1; alt >= 0; alt--) {
            NSString *why = nil;
            NSString *backup = swap_caches(library, target, &why);
            if (!backup) {
                [notes addObject:[NSString stringWithFormat:@"%@: %@", group.lastPathComponent, why ?: @"swap 失败"]];
                last = -4;
                break;
            }
            NSString *info = nil;
            int64_t handle = query_once(group, alt != 0, &info);
            restore_caches(library, backup);

            if (handle >= 0) {
                // 验证真的能访问目标
                struct stat st2;
                if (lstat(target.fileSystemRepresentation, &st2) == 0) {
                    if (detail) {
                        *detail = [NSString stringWithFormat:@"group=%@ %@ （已验证可访问）", group.lastPathComponent, info ?: @""];
                    }
                    return handle;
                }
                // token 拿到了但打不开：释放，换下一组
                extern int sandbox_extension_release(int64_t);
                sandbox_extension_release(handle);
                [notes addObject:[NSString stringWithFormat:@"%@/alt%d: token 可用但打不开目标", group.lastPathComponent, alt]];
                last = -7;
                continue;
            }
            last = handle;
            [notes addObject:[NSString stringWithFormat:@"%@/alt%d: %@", group.lastPathComponent, alt, info ?: @"?"]];
        }
    }

    if (detail) {
        NSArray *tail = notes.count > 4 ? [notes subarrayWithRange:NSMakeRange(notes.count - 4, 4)] : notes;
        *detail = [NSString stringWithFormat:@"全部失败(%lld)：%@", last, [tail componentsJoinedByString:@" | "]];
    }
    return last;
}

NSString *wq_os_build(void) {
    size_t size = 0;
    if (sysctlbyname("kern.osversion", NULL, &size, NULL, 0) != 0 || size == 0) return nil;
    char *buffer = calloc(1, size + 1);
    if (!buffer) return nil;
    NSString *result = nil;
    if (sysctlbyname("kern.osversion", buffer, &size, NULL, 0) == 0) {
        NSString *os = NSProcessInfo.processInfo.operatingSystemVersionString ?: @"";
        result = [NSString stringWithFormat:@"%@ %s", os, buffer];
    }
    free(buffer);
    return result;
}
