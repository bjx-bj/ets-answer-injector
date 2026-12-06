import Foundation

/// Wraps the worse_query sandbox escape.
///
/// One call == one sandbox extension rooted at one path. Extensions live in this
/// process until released, so a session keeps a table of handles keyed by path.
final class EscapeSession {

    /// Must match `com.apple.security.application-groups` in the entitlements *and*
    /// the App Group registered on your App ID.
    static let groupID = "group.com.ets.injector"

    static let shared = EscapeSession()

    private var handles: [String: Int64] = [:]
    private let lock = NSLock()

    var activeCount: Int {
        lock.lock(); defer { lock.unlock() }
        return handles.count
    }

    @discardableResult
    func open(_ path: String, altFlags: Bool = true) -> Bool {
        let p = (path as NSString).standardizingPath
        lock.lock()
        if let h = handles[p], h >= 0 { lock.unlock(); return true }
        lock.unlock()

        var handle = worse_query(p, Self.groupID, altFlags, false)
        if handle == -255 {
            // lstat() 都被沙盒挡掉时，让 worse_query 跳过存在性检查再试一次
            log("lstat 被拒，按存在路径重试：" + p)
            handle = worse_query(p, Self.groupID, altFlags, true)
        }
        if handle < 0 {
            logf("worse_query(%@) -> %lld %@", p, handle, Self.explain(handle))
            return false
        }
        lock.lock(); handles[p] = handle; lock.unlock()
        logf("worse_query(%@) -> handle %lld", p, handle)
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
        case -1: return "App Group 容器取不到（entitlement 没生效 / App Group 没在 App ID 上勾选）"
        case -2: return "libsystem_containermanager.dylib 打不开或符号缺失（系统版本不支持）"
        case -3: return "container_query_create 失败"
        case -4: return "无法在 App Group 的 Library/Caches 建符号链接"
        case -5: return "containermanagerd 拒绝了查询（目标路径不存在/不可达）"
        case -6: return "内核没有签发 sandbox extension"
        case -255: return "目标路径不存在"
        default: return "未知错误"
        }
    }
}
