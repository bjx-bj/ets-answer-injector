//
//  WQEntitlements.m
//  EtsAnswerInjector
//

#import "WQEntitlements.h"
#import <Security/Security.h>
#import <CoreFoundation/CoreFoundation.h>

// SecTask* 不是公开头文件里的接口，运行时从 Security.framework 取。
typedef struct __SecTask *SecTaskRef;
extern SecTaskRef SecTaskCreateFromSelf(CFAllocatorRef allocator);
extern CFTypeRef SecTaskCopyValueForEntitlement(SecTaskRef task, CFStringRef entitlement, CFErrorRef *error);

NSArray<NSString *> *WQApplicationGroups(void) {
    SecTaskRef task = SecTaskCreateFromSelf(kCFAllocatorDefault);
    if (!task) return @[];

    CFTypeRef value = SecTaskCopyValueForEntitlement(task, CFSTR("com.apple.security.application-groups"), NULL);
    CFRelease(task);
    if (!value) return @[];

    NSArray<NSString *> *groups = @[];
    if (CFGetTypeID(value) == CFArrayGetTypeID()) {
        NSArray *raw = (__bridge NSArray *)value;
        NSMutableArray<NSString *> *filtered = [NSMutableArray array];
        for (id item in raw) {
            if ([item isKindOfClass:[NSString class]]) [filtered addObject:(NSString *)item];
        }
        groups = [filtered copy];
    }
    CFRelease(value);
    return groups;
}

BOOL WQHasApplicationGroup(void) {
    return WQApplicationGroups().count > 0;
}
