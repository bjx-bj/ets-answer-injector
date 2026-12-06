import Foundation

/// Wraps the worse_query sandbox escape.
///
/// One call == one sandbox extension rooted at one path. Extensions live in this
/// process until released, so a session keeps a table of handles keyed by path.
///
/// 关键：group 名**不能硬编码**。签名工具会改写 entitlements 里的 App Group，
/// 所以每次都用 WQApplicationGroups() 读实际值。
final class EscapeSession {

    static let shared = EscapeSession()

    /// 本进程实际拥有的 App Group（可能为空 = 签名没给）。
    static var groups: [String] {
        (WQApplicationGroups() as? [String]) ?? []
    }

    /// 实际可用的 group；没有就退到预期名（只会让 worse_query 返回 -1，不会崩）。
    static var groupID: String {
        groups.first ?? "group.com.ets.injector"
    }

    static var hasGroup: Bool { WQHasApplicationGroup() }

    private var handles: [String: Int64] = [:]
    private let lock = NSLock()
    private var loggedGroups = false

    var activeCount: Int {
        lock.lock(); defer { lock.unlock() }
        return handles.count
    }

    /// 打印本进程的 App Group，排查「-1」用。
    func logGroups(force: Bool = false) {
        lock.lock()
        let already = loggedGroups
        if force { loggedGroups = false }
        loggedGroups = true
        lock.unlock()
        if already && !force { return }

        let groups = Self.groups
        if groups.isEmpty {
            log("App Group：**没有**（签名没给 com.apple.security.application-groups）")
            log("  → worse_query 一定返回 -1；换 TrollStore / AltStore / SideStore，或带 App Group 的描述文件")
        } else {
            log("App Group：" + groups.joined(separator: ", "))
            if !groups.contains("group.com.ets.injector") {
                log("  （实际名字和 entitlements 里写的不同，已自动改用实际值）")
            }
        }
    }

    @discardableResult
    func open(_ path: String, altFlags: Bool = true) -> Bool {
        let p = (path as NSString).standardizingPath
        lock.lock()
        if let h = handles[p], h >= 0 { lock.unlock(); return true }
        lock.unlock()

        let group = Self.groupID
        var handle = worse_query(p, group, altFlags, false)
        if handle == -255 {
            // lstat() 都被沙盒挡掉时，让 worse_query 跳过存在性检查再试一次
            log("lstat 被拒，按存在路径重试：" + p)
            handle = worse_query(p, group, altFlags, true)
        }
        if handle < 0 {
            logf("worse_query(%@) -> %lld group=%@ %@", p, handle, group, Self.explain(handle))
            if handle == -1 {
                let groups = Self.groups
                log("  实际 App Group：" + (groups.isEmpty ? "无" : groups.joined(separator: ", ")))
            }
            return false
        }
        lock.lock(); handles[p] = handle; lock.unlock()
        logf("worse_query(%@) -> handle %lld (group=%@)", p, handle, group)
        return true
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
        case -4: return "无法在 App Group 的 Library/Caches 建符号链接"
        case -5: return "containermanagerd 拒绝了查询（目标路径不是容器根 / 系统已修补）"
        case -6: return "内核没有签发 sandbox extension"
        case -255: return "目标路径不存在（lstat 失败）"
        default: return "未知错误"
        }
    }
}
