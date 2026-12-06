//
//  WQEntitlements.h
//  EtsAnswerInjector
//
//  读取本进程**实际**拿到的 App Group。
//  签名工具（AltStore / SideStore / Sideloadly / ESign…）经常会把 entitlements 里的
//  group 名改写成它自己那套，所以不能硬编码名字去查容器。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 本进程实际拥有的 App Group 列表（com.apple.security.application-groups）。
/// 没有则返回空数组（不是 nil）。
NSArray<NSString *> *WQApplicationGroups(void);

/// 是否至少有一个 App Group。false 表示签名没给，worse_query 必然返回 -1。
BOOL WQHasApplicationGroup(void);

NS_ASSUME_NONNULL_END
