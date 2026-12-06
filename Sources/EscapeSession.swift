import Foundation

/// Wraps the worse_query sandbox escape.
///
/// 两条路：
///   1. 有 App Group → upstream 的 worse_query（group 容器的 Library/Caches 做 symlink）
///   2. 没有 App Group → worse_query_self：把**自己**的 Library/Caches 换成 symlink，
///      查询自己的 app 容器（class 1..9 遍历），拿到的 extension 却指向目标路径
///
/// 一次成功 = 一条以该路径为根的 sandbox extension，句柄保存在这里。
final class EscapeSession {

    static let shared = EscapeSession()

    static var groups: [String] {
        (WQApplicationGroups() as? [String]) ?? []
    }

    static var groupID: String {
        groups.first ?? "group.com.ets.injector"
    }

    static var hasGroup: Bool { WQHasApplicationGroup() }

    private var handles: [String: Int64] = [:]
    private let lock = NSLock()
    private var loggedGroups = false
    private var selfModeLogged = false

    var activeCount: Int {
        lock.lock(); defer { lock.unlock() }
        return handles.count
    }

    func logGroups(force: Bool = false) {
        lock.lock()
        let already = loggedGroups
        if force { loggedGroups = false }
        loggedGroups = true
        lock.unlock()
        if already && !force { return }

        let groups = Self.groups
        if groups.isEmpty {
            log("App Group：没有（签名没给）→ 自动改用「自身容器」模式")
        } else {
            log("App Group：" + groups.joined(separator: ", "))
        }
    }

    @discardableResult
    func open(_ path: String, altFlags: Bool = true) -> Bool {
        let p = (path as NSString).standardizingPath
        lock.lock()
        if let h = handles[p], h >= 0 { lock.unlock(); return true }
        lock.unlock()

        // ① 有 group 就走 upstream 那条
        if let group = Self.groups.first {
            var handle = worse_query(p, group, altFlags, false)
            if handle == -255 {
                log("lstat 被拒，按存在路径重试：" + p)
                handle = worse_query(p, group, altFlags, true)
            }
            if handle >= 0 {
                lock.lock(); handles[p] = handle; lock.unlock()
                logf("worse_query(%@) -> handle %lld (group=%@)", p, handle, group)
                return true
            }
            logf("group 模式失败：worse_query(%@) -> %lld %@", p, handle, Self.explain(handle))
        }

        // ② 没有 group（或 group 模式失败）→ 自身容器模式
        var cls: Int32 = 0
        var usedGroupSetter = false
        var usedAlt = false
        var detail: NSString?
        let handle = worse_query_self(p, &cls, &usedGroupSetter, &usedAlt, &detail)
        if handle >= 0 {
            lock.lock(); handles[p] = handle; lock.unlock()
            if !selfModeLogged {
                selfModeLogged = true
                log("自身容器模式可用（无需 App Group）")
            }
            logf("worse_query_self(%@) -> handle %lld  class=%d setter=%@ alt=%@",
                 p, handle, cls, usedGroupSetter ? "group" : "ids", usedAlt ? "26" : "legacy")
            return true
        }

        logf("worse_query_self(%@) -> %lld %@", p, handle, (detail as String?) ?? "")
        return false
    }

    func close(_ path: String) {
        let p = (path as NSString).standardizingPath
        lock.lock()
        let handle = handles.removeValue(forKey: p)
        lock.unlock()
        if let handle = handle, handle >= 0 {
            worse_query_release(handle)
            logf("released %@", p)
        }
    }

    func closeAll() {
        lock.lock()
        let all = handles
        handles.removeAll()
        lock.unlock()
        for (path, handle) in all where handle >= 0 {
            worse_query_release(handle)
            logf("released %@", path)
        }
    }

    private static func explain(_ code: Int64) -> String {
        switch code {
        case -1: return "App Group 容器取不到（entitlement 没生效 / 名字不匹配）"
        case -2: return "libsystem_containermanager.dylib 打不开或符号缺失（系统版本不支持）"
        case -3: return "container_query_create 失败"
        case -4: return "无法建符号链接"
        case -5: return "containermanagerd 拒绝了查询（目标路径不是容器根 / 系统已修补）"
        case -6: return "内核没有签发 sandbox extension"
        case -255: return "目标路径不存在（lstat 失败）"
        default: return "未知错误"
        }
    }
}
