//
//  pathleak.h
//  EtsAnswerInjector
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Enumerate direct children of `path` by brute-forcing inodes with fsgetpath().
/// Works only when statfs() on `path` succeeds from inside the sandbox.
NSArray<NSString *> * _Nullable pathleak(NSString *path, uint64_t max_inode);

/// Same idea, but takes the filesystem id from `fsidProbePath` (use "/" when the
/// interesting directory itself is not stat-able) and filters by `prefix`.
/// This is the variant that works for /var/mobile/Containers/Data/Application.
NSArray<NSString *> * _Nullable pathleak_prefix(NSString *prefix, NSString *fsidProbePath, uint64_t max_inode);

NS_ASSUME_NONNULL_END
