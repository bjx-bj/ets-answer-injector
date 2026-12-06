//
//  worse_query_self.h
//  EtsAnswerInjector
//
//  worse_query 的「免 App Group」变体。
//
//  原理和 upstream 一样：把自己的 Library/Caches 换成指向目标的符号链接，
//  然后让 containermanagerd 去解析它。区别是查询对象换成**自己的 app 容器**
//  （class/identifier 组合遍历），因此不依赖 com.apple.security.application-groups。
//

#import <Foundation/Foundation.h>
#include <stdbool.h>

NS_ASSUME_NONNULL_BEGIN

/// @param target        目标绝对路径（别人 App 的容器根）
/// @param outClass      成功时使用的 container class
/// @param outGroupSetter YES 表示走 set_group_identifiers，NO 表示 set_identifiers
/// @param outAltFlags   成功时使用的 flags 分支
/// @param outDetail     失败原因
/// @return >= 0 sandbox extension handle，< 0 全部失败
int64_t worse_query_self(NSString *target,
                         int *outClass,
                         bool *outGroupSetter,
                         bool *outAltFlags,
                         NSString * _Nullable * _Nullable outDetail);

NS_ASSUME_NONNULL_END
