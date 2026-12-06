//
//  wq_grant.h
//  EtsAnswerInjector
//
//  按 WQFiles（kolbicz/WQFiles, GPL-3.0）的 wq_grant 流程实现的取 token 函数：
//    - 遍历**所有** entitlements 里的 App Group（不只第一个）
//    - 两组 flags 都试（0x0000000800000000 / 0x0000008000000000）
//    - 用 rename(2)+symlink(2) 换掉 <group>/Library/Caches，比 NSFileManager 稳
//    - 把 container_object_get_path 的结果和 token 的 "covers" 字段打出来
//    - consume 之后再 stat 目标，确认真的能访问
//

#import <Foundation/Foundation.h>
#include <stdbool.h>

NS_ASSUME_NONNULL_BEGIN

/// 为目标路径取一条 sandbox extension。
/// @param target   容器根绝对路径（建议 /private/var/... 形式）
/// @param detail   失败/成功诊断信息
/// @return >= 0 handle；< 0 失败
int64_t wq_grant_target(NSString *target, NSString * _Nullable * _Nullable detail);

/// iOS 版本 + build（kern.osversion），例如 "27.3 (24C5037i)"
NSString * _Nullable wq_os_build(void);

NS_ASSUME_NONNULL_END
