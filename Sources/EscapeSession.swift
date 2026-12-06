import Foundation

/// Wraps the sandbox escape.
///
/// 顺序：
///   1. `wq_grant_target` —— 照 WQFiles 的 wq_grant 流程：遍历所有 App Group × 两组 flags，
///      交换 `<group>/Library/Caches` 为 symlink，query 后验证目标真的能访问
///   2. `worse_query_self` —— 没 group 时用自身容器做同样的交换
///
/// 路径一律规范成 `/private/var/...`，不要用 `standardizingPath`
/// （它会把 `/private/var` 折叠回 `/var`，MCM 比较路径时会当成另一个位置）。
final class EscapeSession {

    static let shared = EscapeSession()

    static var groups: [String] { (WQApplicationGroups() as? [String]) ?? [] }
    static var groupID: String { groups.first ?? "group.com.ets.injector" }
    static var hasGroup: Bool { WQHasApplicationGroup() }

    private var handles: [String: Int64] = [:]
    private let lock = NSLock()
    private var logged = false

    var activeCount: Int {
        lock.lock(); defer { lock.unlock() }
        return handles.count
    }

    /// /var → /private/var，去掉尾部 /
    static func normalize(_ path: String) -> String {
        var p = path.trimmingCharacters(in: .whitespacesAndNewlines)
        while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        if p == "/var" || p.hasPrefix("/var/") { p = "/private" + p }
        return p
    }

    func logEnvironment(force: Bool = false) {
        lock.lock()
        let already = logged
        if force { logged = false }
        logged = true
        lock.unlock()
        if already && !force { return }

        log("系统：" + (wq_os_build() ?? "?"))
        let groups = Self.groups
        if groups.isEmpty {
            log("App Group：没有 → 走自身容器模式")
        } else {
            log("App Group：" + groups.joined(separator: ", "))
        }
    }

    @discardableResult
    func open(_ path: String, altFlags: Bool = true) -> Bool {
        let p = Self.normalize(path)
        lock.lock()
        if let h = handles[p], h >= 0 { lock.unlock(); return true }
        lock.unlock()

        // ① WQFiles 流程
        var detail: NSString?
        let granted = wq_grant_target(p, &detail)
        if granted >= 0 {
            lock.lock(); handles[p] = granted; lock.unlock()
            logf("grant ok(%@) -> handle %lld  %@", p, granted, (detail as String?) ?? "")
            return true
        }
        logf("wq_grant(%@) -> %lld  %@", p, granted, (detail as String?) ?? "")

        // ② 自身容器模式
        var cls: Int32 = 0
        var usedGroupSetter = false
        var usedAlt = false
        var selfDetail: NSString?
        let handle = worse_query_self(p, &cls, &usedGroupSetter, &usedAlt, &selfDetail)
        if handle >= 0 {
            lock.lock(); handles[p] = handle; lock.unlock()
            logf("worse_query_self(%@) -> handle %lld  class=%d setter=%@ alt=%@",
                 p, handle, cls, usedGroupSetter ? "group" : "ids", usedAlt ? "26" : "legacy")
            return true
        }
        logf("worse_query_self(%@) -> %lld  %@", p, handle, (selfDetail as String?) ?? "")
        return false
    }

    func close(_ path: String) {
        let p = Self.normalize(path)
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
}
