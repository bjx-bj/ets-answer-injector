import Foundation

struct TargetApp {
    let container: String
    var documents: String { container + "/Documents" }
    var papersRoot: String { documents + "/common/papers" }
    var zipRoot: String { documents + "/common/zip" }
}

enum LocatorError: LocalizedError {
    case notFound(Int, String)

    var errorDescription: String? {
        switch self {
        case .notFound(let n, let hint):
            return "没找到 com.ets100.ets（候选 \(n) 个）" + (hint.isEmpty ? "" : "；" + hint)
        }
    }
}

/// 找 E听说中学 的容器。
///
/// 顺序（前一步成功就不往后走）：
///   A. 手动指定（贴 `/private/var/mobile/Containers/Data/Application/<UUID>`）
///   B. LaunchServices：`LSApplicationProxy` / `LSApplicationWorkspace.allApplications`
///   C. inode 枚举（fsgetpath）
///
/// 两个必须注意的点：
///   1. 容器父目录 `/var/mobile/Containers/Data/Application` 拿不到扩展，
///      containermanagerd 只对「容器根」签发 token。
///   2. fsgetpath 需要 **data 卷** 的 fsid。目标目录本身 statfs 不了（沙盒拒绝），
///      所以用 **自己容器的路径** 取 fsid —— 那一定在同一个 data 卷上。
final class TargetLocator {

    static let targetBundleID = "com.ets100.ets"
    static let appsRoot = "/private/var/mobile/Containers/Data/Application"
    static let manualKey = "WQManualContainer"

    private let session: EscapeSession

    init(session: EscapeSession = .shared) {
        self.session = session
    }

    func locate(maxInode: UInt64 = 8_000_000) throws -> TargetApp {
        var hint = ""

        // A. 手动
        if let manual = UserDefaults.standard.string(forKey: Self.manualKey), !manual.isEmpty {
            log("① 手动路径：" + manual)
            if let app = accept(manual) { return app }
            log("   手动路径打不开（看上面 worse_query 的返回码）")
            hint = "手动路径打不开"
        }

        // B. LaunchServices
        log("② 查 LaunchServices…")
        if let path = WQContainerForBundleID(Self.targetBundleID), !path.isEmpty {
            log("   LaunchServices 给出：" + path)
            if let app = accept(path) { return app }
            log("   该路径打不开")
        } else {
            let reason = WQLastLaunchServicesReason() ?? "未知"
            log("   LaunchServices 未命中：" + reason)
            if hint.isEmpty { hint = "LaunchServices：" + reason }
        }

        // C. inode 枚举
        let candidates = scanCandidates(maxInode: maxInode)
        guard !candidates.isEmpty else {
            throw LocatorError.notFound(0, hint.isEmpty ? "LaunchServices 与 fsgetpath 都没结果" : hint)
        }
        for path in candidates {
            if let app = accept(path) { return app }
        }
        throw LocatorError.notFound(candidates.count, hint)
    }

    /// 拿到路径后：换扩展 → 校验是谁。
    /// 只对**容器根**取扩展；根扩展覆盖整棵子树，别对 Documents 再要一次（会被拒）。
    private func accept(_ rawPath: String) -> TargetApp? {
        var path = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if path.hasSuffix("/") { path.removeLast() }
        if path == "/var" || path.hasPrefix("/var/") {
            path = "/private" + path
        }
        guard path.hasPrefix("/private/var/mobile/Containers/Data/Application/") else {
            log("   不是 App 容器路径：" + path)
            return nil
        }

        guard session.open(path) else { return nil }

        let identifier = bundleIdentifier(ofContainer: path)
        let hasPapers = FileManager.default.fileExists(atPath: path + "/Documents/common/papers")

        if let identifier = identifier {
            guard identifier == Self.targetBundleID else {
                log("   跳过 \(identifier)")
                session.close(path)
                return nil
            }
        } else if !hasPapers {
            log("   读不到容器标识，也没有 papers 目录，跳过")
            session.close(path)
            return nil
        }

        log("   命中：" + path + (hasPapers ? "（有 papers 目录）" : ""))
        return TargetApp(container: path)
    }

    private func scanCandidates(maxInode: UInt64) -> [String] {
        let own = NSHomeDirectory()
        log("③ fsgetpath 枚举，fsid 取自自身容器：" + own)
        log("   " + Self.describeFSID(own))

        let started = Date()
        var list: [String]? = pathleak_prefix(Self.appsRoot, own, maxInode)
        if list == nil || list!.isEmpty {
            list = pathleak_prefix("/var/mobile/Containers/Data/Application", own, maxInode)
        }
        let elapsed = Date().timeIntervalSince(started)

        guard let candidates = list else {
            log("   枚举失败：fsid 取不到（statfs 被拒）")
            return []
        }
        logf("   枚举到 %ld 个候选，用时 %.1fs", candidates.count, elapsed)
        if candidates.isEmpty {
            log("   0 个：inode 上限 \(maxInode) 可能不够，或 data 卷 fsid 不对")
        }
        return candidates.sorted()
    }

    /// Swift 侧自检：打印自己容器的 fsid，方便判断是不是同一个卷。
    private static func describeFSID(_ path: String) -> String {
        var st = statfs()
        guard statfs(path, &st) == 0 else { return "statfs(\(path)) 失败" }
        let fsid = "\(st.f_fsid.val.0)-\(st.f_fsid.val.1)"
        let free = Double(st.f_bsize) * Double(st.f_bavail) / 1_073_741_824.0
        return String(format: "fsid=%@ 可用%.1fGiB", fsid, free)
    }

    private func bundleIdentifier(ofContainer path: String) -> String? {
        let meta = path + "/.com.apple.mobile_container_manager.metadata.plist"
        guard let data = FileManager.default.contents(atPath: meta),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return nil }
        return plist["MCMMetadataIdentifier"] as? String
    }
}
