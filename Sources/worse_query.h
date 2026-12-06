//
//  worse_query.h
//  EtsAnswerInjector
//
//  Vendored API surface of forcequitOS/worse_query (GPL-3.0).
//  See Sources/worse_query.m for the upstream implementation.
//

#import <Foundation/Foundation.h>
#include <stdbool.h>

NS_ASSUME_NONNULL_BEGIN

/// Consume a sandbox extension for `target` and keep it alive in this process.
/// @param target    absolute path you want access to (file or directory)
/// @param group     an App Group identifier this app is entitled to (creates the symlink inside its Library/Caches)
/// @param alt_flags iOS 26.x App Group containers need 0x0000000800000000, older flag is 0x0000008000000000
/// @param create_dir skip the existence check for `target`
/// @return >= 0 sandbox extension handle, < 0 error code
int64_t worse_query(NSString *target, NSString *group, bool alt_flags, bool create_dir);

/// Release a handle returned by `worse_query`.
void worse_query_release(int64_t handle);

NS_ASSUME_NONNULL_END
