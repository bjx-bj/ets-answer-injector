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
///   A. 手动指定（设置里填的路径，方便排查）
///   B. LaunchServices：`LSApplicationProxy` / `LSApplicationWorkspace.allApplications`
///      —— iOS 26 上一条调用就能拿到 `dataContainerURL`，WQFiles 就是这么做的
///   C. inode 暴力枚举（fsgetpath），前缀按 /private/var 归一化后比对
///
/// 注意：容器父目录 `/var/mobile/Containers/Data/Application` 本身拿不到扩展
/// （containermanagerd 只对"容器根"签发 token），所以 B/C 是唯一入口。
final class TargetLocator {

    static let targetBundleID = "com.ets100.ets"
    static let appsRoot = "/var/mobile/Containers/Data/Application"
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
            log("   手动路径不可用，继续自动查找")
        }

        // B. LaunchServices
        log("② 查 LaunchServices…")
        if let path = WQContainerForBundleID(Self.targetBundleID), !path.isEmpty {
            log("   LaunchServices 给出：" + path)
            if let app = accept(path) { return app }
            log("   该路径打不开，继续枚举")
        } else {
            let reason = WQLastLaunchServicesReason() ?? "未知"
            log("   LaunchServices 未命中：" + reason)
            hint = "LaunchServices：" + reason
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

    /// 拿到路径后：换扩展 → 校验是谁 → 打开 Documents。
    private func accept(_ rawPath: String) -> TargetApp? {
        var path = rawPath
        if path.hasSuffix("/") { path.removeLast() }
        // /var 与 /private/var 是同一处，统一成真实路径
        if path == "/var" || path.hasPrefix("/var/") {
            path = "/private" + path
        }

        guard session.open(path) else { return nil }
        _ = session.open(path + "/Documents")

        let identifier = bundleIdentifier(ofContainer: path)
        let hasPapers = FileManager.default.fileExists(atPath: path + "/Documents/common/papers")

        if let identifier = identifier {
            guard identifier == Self.targetBundleID else {
                log("   跳过 \(identifier)")
                session.close(path)
                return nil
            }
        } else if !hasPapers {
            // 读不到标识、也没有 papers 目录 → 没法确认，跳过
            session.close(path)
            return nil
        }

        log("   命中：" + path + (hasPapers ? "（有 papers 目录）" : ""))
        return TargetApp(container: path)
    }

    private func scanCandidates(maxInode: UInt64) -> [String] {
        log("③ fsgetpath 枚举（上限 \(maxInode)）…")
        let started = Date()

        var list: [String]? = pathleak(Self.appsRoot, maxInode)
        if list == nil || list!.isEmpty {
            // /var 与 /private/var 都可能被 fsgetpath 返回，两种前缀都试
            list = pathleak_prefix("/private/var/mobile/Containers/Data/Application", "/private/var", maxInode)
        }
        if list == nil || list!.isEmpty {
            list = pathleak_prefix("/var/mobile/Containers/Data/Application", "/private/var", maxInode)
        }

        let elapsed = Date().timeIntervalSince(started)
        guard let candidates = list else {
            log("   枚举失败：statfs/fsgetpath 不可用")
            return []
        }
        logf("   枚举到 %ld 个候选，用时 %.1fs", candidates.count, elapsed)
        return candidates.sorted()
    }

    private func bundleIdentifier(ofContainer path: String) -> String? {
        let meta = path + "/.com.apple.mobile_container_manager.metadata.plist"
        guard let data = FileManager.default.contents(atPath: meta),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return nil }
        return plist["MCMMetadataIdentifier"] as? String
    }
}
