//
//  pathleak.m
//  EtsAnswerInjector
//
//  Derived from https://github.com/forcequitOS/worse_query (GPL-3.0), pathleak.m
//  pathleak - The dumbest arbitrary path enumeration.  Copyright (C) 2026 Taj C
//
//  Changes vs upstream:
//   * `pathleak_prefix` takes the filesystem id from a different path (typically
//     "/"), so it still works when the interesting directory cannot be statfs()'d.
//   * the inode range is split over a few threads.
//

#import <Foundation/Foundation.h>
#include <sys/fsgetpath.h>
#include <sys/mount.h>
#include <limits.h>
#include <string.h>
#include <stdlib.h>
#include <pthread.h>
#include "pathleak.h"

static NSString *trim_slashes(NSString *path) {
    NSString *dir = path;
    while (dir.length > 1 && [dir hasSuffix: @"/"]) {
        dir = [dir substringToIndex: dir.length - 1];
    }
    return dir;
}

/// fsgetpath() 返回的是真实路径：/var/... 会显示成 /private/var/...
/// 前缀不归一化就永远匹配不上（这正是"扫了 0 个容器"的原因之一）。
static NSString *normalize_prefix(NSString *path) {
    NSString *dir = trim_slashes(path);
    if ([dir isEqualToString: @"/var"] || [dir hasPrefix: @"/var/"]) {
        dir = [@"/private" stringByAppendingString: dir];
    }
    return dir;
}

typedef struct {
    fsid_t fsid;
    char prefix[PATH_MAX];
    size_t prefix_length;
    uint64_t lo;
    uint64_t hi;
    NSMutableArray<NSString *> *out;   // shared, guarded by lock
    pthread_mutex_t *lock;
} leak_shard;

static void *leak_worker(void *arg) {
    leak_shard *s = (leak_shard *)arg;
    char buffer[PATH_MAX];
    NSMutableArray<NSString *> *local = [NSMutableArray array];
    for (uint64_t inode = s->lo; inode <= s->hi; inode++) {
        ssize_t n = fsgetpath(buffer, sizeof(buffer), &s->fsid, inode);
        if (n <= 0) continue;
        if (strncmp(buffer, s->prefix, s->prefix_length) != 0) continue;
        if (buffer[s->prefix_length] != '/') continue;
        if (strchr(buffer + s->prefix_length + 1, '/')) continue;
        NSString *string = [[NSFileManager defaultManager] stringWithFileSystemRepresentation: buffer
                                                                                      length: strlen(buffer)];
        if (string) [local addObject: string];
    }
    if (local.count) {
        pthread_mutex_lock(s->lock);
        [s->out addObjectsFromArray: local];
        pthread_mutex_unlock(s->lock);
    }
    return NULL;
}

NSArray<NSString *> *pathleak_prefix(NSString *prefix, NSString *fsidProbePath, uint64_t max_inode) {
    if (prefix.length == 0 || fsidProbePath.length == 0 || max_inode < 1) return nil;

    // fsid 必须来自 data 卷。目标目录本身 statfs 不了（沙盒拒绝），
    // 调用方通常传自己的容器路径；这里只做 data 卷内的兜底，绝不退到 "/"
    // （"/" 是只读系统卷，fsid 不同，扫出来必然是 0 个）。
    struct statfs sfs;
    NSString *probe = trim_slashes(fsidProbePath);
    if (statfs(probe.fileSystemRepresentation, &sfs) != 0) {
        const char *fallbacks[] = {
            "/private/var/mobile/Containers/Data/Application",
            "/private/var/mobile",
            "/private/var",
        };
        BOOL ok = NO;
        for (size_t i = 0; i < sizeof(fallbacks) / sizeof(fallbacks[0]); i++) {
            if (statfs(fallbacks[i], &sfs) == 0) { ok = YES; break; }
        }
        if (!ok) return nil;
    }

    char prefix_buffer[PATH_MAX];
    NSString *dir = normalize_prefix(prefix);
    if (![dir getFileSystemRepresentation: prefix_buffer maxLength: sizeof(prefix_buffer)]) return nil;
    size_t prefix_length = strlen(prefix_buffer);
    if (prefix_length == 1 && prefix_buffer[0] == '/') prefix_length = 0;

    NSMutableArray<NSString *> *out = [NSMutableArray array];
    pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;

    const int kThreads = 4;
    pthread_t threads[kThreads];
    leak_shard shards[kThreads];
    uint64_t step = max_inode / kThreads;

    for (int i = 0; i < kThreads; i++) {
        shards[i].fsid = sfs.f_fsid;
        memcpy(shards[i].prefix, prefix_buffer, prefix_length + 1);
        shards[i].prefix_length = prefix_length;
        shards[i].lo = (uint64_t)i * step + 1;
        shards[i].hi = (i == kThreads - 1) ? max_inode : (uint64_t)(i + 1) * step;
        shards[i].out = out;
        shards[i].lock = &lock;
        pthread_create(&threads[i], NULL, leak_worker, &shards[i]);
    }
    for (int i = 0; i < kThreads; i++) {
        pthread_join(threads[i], NULL);
    }
    pthread_mutex_destroy(&lock);

    return [out copy];
}

NSArray<NSString *> *pathleak(NSString *path, uint64_t max_inode) {
    if (path.length == 0 || max_inode < 1) return nil;
    NSString *dir = trim_slashes(path);
    struct statfs sfs;
    if (statfs(dir.fileSystemRepresentation, &sfs) != 0) return nil;
    return pathleak_prefix(dir, dir, max_inode);
}
