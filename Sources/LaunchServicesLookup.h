//
//  LaunchServicesLookup.h
//  EtsAnswerInjector
//
//  iOS 26 上不必扫 inode：LaunchServices 直接能给出某个 App 的 data container。
//  思路来自 WQFiles（kolbicz/WQFiles，GPL-3.0）WQAccess.m 里的 LSApplicationWorkspace 用法。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 返回 bundleID 对应 App 的 data container 绝对路径。
/// 拿不到返回 nil（iOS 27.x 上 LaunchServices API 会被拒）。
NSString * _Nullable WQContainerForBundleID(NSString *bundleID);

/// 上一次 WQContainerForBundleID 失败的原因，用于日志。
NSString * _Nullable WQLastLaunchServicesReason(void);

NS_ASSUME_NONNULL_END
