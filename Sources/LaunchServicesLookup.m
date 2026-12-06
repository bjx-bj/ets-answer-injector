//
//  LaunchServicesLookup.m
//  EtsAnswerInjector
//
//  Uses the private LSApplicationProxy / LSApplicationWorkspace classes through the
//  runtime (no headers, no private framework link). Same route WQFiles uses on iOS 26.
//

#import "LaunchServicesLookup.h"
#import <objc/message.h>
#import <dlfcn.h>

static NSString *wq_last_reason = nil;

static id wq_send(id obj, NSString *selector) {
    if (!obj) return nil;
    SEL sel = NSSelectorFromString(selector);
    if (![obj respondsToSelector:sel]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(obj, sel);
}

static id wq_send1(id obj, NSString *selector, id arg) {
    if (!obj) return nil;
    SEL sel = NSSelectorFromString(selector);
    if (![obj respondsToSelector:sel]) return nil;
    return ((id (*)(id, SEL, id))objc_msgSend)(obj, sel, arg);
}

static id wq_class_send(Class cls, NSString *selector) {
    if (!cls) return nil;
    SEL sel = NSSelectorFromString(selector);
    if (![cls respondsToSelector:sel]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)((id)cls, sel);
}

static id wq_class_send1(Class cls, NSString *selector, id arg) {
    if (!cls) return nil;
    SEL sel = NSSelectorFromString(selector);
    if (![cls respondsToSelector:sel]) return nil;
    return ((id (*)(id, SEL, id))objc_msgSend)((id)cls, sel, arg);
}

static void wq_load_launch_services(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const char *paths[] = {
            "/System/Library/PrivateFrameworks/MobileCoreServices.framework/MobileCoreServices",
            "/System/Library/Frameworks/MobileCoreServices.framework/MobileCoreServices",
            "/System/Library/PrivateFrameworks/CoreServices.framework/CoreServices",
            "/System/Library/Frameworks/CoreServices.framework/CoreServices",
        };
        for (size_t i = 0; i < sizeof(paths) / sizeof(paths[0]); i++) {
            dlopen(paths[i], RTLD_NOW | RTLD_LOCAL);
        }
    });
}

/// 不同系统版本字段名不一样，挨个试。
static NSString *wq_container_path(id proxy) {
    for (NSString *sel in @[@"dataContainerURL", @"containerURL", @"dataContainerPath", @"bundleContainerURL"]) {
        id value = wq_send(proxy, sel);
        if ([value isKindOfClass:[NSURL class]]) {
            NSString *path = [(NSURL *)value path];
            if (path.length) return path;
        } else if ([value isKindOfClass:[NSString class]] && [(NSString *)value length]) {
            return (NSString *)value;
        }
    }
    return nil;
}

NSString *WQContainerForBundleID(NSString *bundleID) {
    wq_last_reason = nil;
    if (bundleID.length == 0) {
        wq_last_reason = @"bundleID 为空";
        return nil;
    }
    wq_load_launch_services();

    Class proxyClass = NSClassFromString(@"LSApplicationProxy");
    if (!proxyClass) {
        wq_last_reason = @"LSApplicationProxy 类不存在（LaunchServices 没加载）";
    } else {
        id proxy = wq_class_send1(proxyClass, @"applicationProxyForIdentifier:", bundleID);
        if (proxy) {
            NSString *path = wq_container_path(proxy);
            if (path.length) return path;
            wq_last_reason = @"LSApplicationProxy 拿不到容器路径";
        } else {
            wq_last_reason = @"applicationProxyForIdentifier 返回 nil";
        }
    }

    Class wsClass = NSClassFromString(@"LSApplicationWorkspace");
    if (wsClass) {
        id workspace = wq_class_send(wsClass, @"defaultWorkspace");
        NSArray *apps = wq_send(workspace, @"allApplications");
        if (!apps) apps = wq_send(workspace, @"allInstalledApplications");
        if ([apps isKindOfClass:[NSArray class]]) {
            for (id app in (NSArray *)apps) {
                id identifier = wq_send(app, @"bundleIdentifier");
                if ([identifier isKindOfClass:[NSString class]] && [identifier isEqual:bundleID]) {
                    NSString *path = wq_container_path(app);
                    if (path.length) return path;
                    wq_last_reason = @"找到 App 但没有容器路径字段";
                }
            }
            if (!wq_last_reason) {
                wq_last_reason = [NSString stringWithFormat:@"allApplications 里没有 %@（共 %lu 个 App）",
                                  bundleID, (unsigned long)[(NSArray *)apps count]];
            }
        } else {
            wq_last_reason = @"allApplications 不可用";
        }
    }

    if (!wq_last_reason) wq_last_reason = @"LaunchServices 拒绝或未实现";
    return nil;
}

NSString *WQLastLaunchServicesReason(void) {
    return wq_last_reason;
}
