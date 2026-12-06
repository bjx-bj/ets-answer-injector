import Foundation

struct TargetApp {
    let container: String
    var documents: String { container + "/Documents" }
    var papersRoot: String { documents + "/common/papers" }
    var zipRoot: String { documents + "/common/zip" }
}

enum LocatorError: LocalizedError {
    case notFound(Int)
    case escapeUnavailable

    var errorDescription: String? {
        switch self {
        case .notFound(let n):
            return "扫了 \(n) 个容器，没找到 com.ets100.ets（E听说中学）"
        case .escapeUnavailable:
            return "沙盒逃逸不可用"
        }
    }
}

/// Finds the E听说中学 container without being able to list directories.
///
/// Path 1: try to get an extension for `/var/mobile/Containers/Data/Application`
///         itself and list it (best case, one query).
/// Path 2: brute-force inodes with fsgetpath() and filter the prefix.
/// Then:   per candidate, take an extension and read
///         `.com.apple.mobile_container_manager.metadata.plist`.
final class TargetLocator {

    static let targetBundleID = "com.ets100.ets"
    static let appsRoot = "/var/mobile/Containers/Data/Application"

    private let session: EscapeSession

    init(session: EscapeSession = .shared) {
        self.session = session
    }

    func candidateContainers(maxInode: UInt64) -> [String] {
        var found: [String] = []
        var seen = Set<String>()

        // --- path 1: direct listing
        if session.open(Self.appsRoot) {
            if let kids = try? FileManager.default.contentsOfDirectory(atPath: Self.appsRoot) {
                for kid in kids where !kid.hasPrefix(".") {
                    let p = Self.appsRoot + "/" + kid
                    if seen.insert(p).inserted { found.append(p) }
                }
                logf("直接列目录成功：%ld 个容器", found.count)
            }
        }

        // --- path 2: inode brute force
        if found.isEmpty {
            log("开始 inode 暴力枚举（fsgetpath）…")
            let started = Date()
            var list = pathleak(Self.appsRoot, maxInode) as? [String]
            if list == nil || list!.isEmpty {
                list = pathleak_prefix(Self.appsRoot, "/", maxInode) as? [String]
            }
            let elapsed = Date().timeIntervalSince(started)
            if let list = list {
                for p in list where seen.insert(p).inserted { found.append(p) }
                logf("枚举完成：%ld 个候选，用时 %.1fs", found.count, elapsed)
            } else {
                log("枚举失败：statfs 不可用")
            }
        }

        return found.sorted()
    }

    func locate(maxInode: UInt64 = 4_000_000) throws -> TargetApp {
        let candidates = candidateContainers(maxInode: maxInode)
        guard !candidates.isEmpty else { throw LocatorError.notFound(0) }

        for path in candidates {
            guard session.open(path) else { continue }

            let identifier = bundleIdentifier(ofContainer: path)
            if identifier == Self.targetBundleID {
                log("命中容器：" + path)
                session.open(path + "/Documents")
                return TargetApp(container: path)
            }

            // metadata 读不到时的兜底：E听说 的解压目录特征
            let probe = path + "/Documents/common/papers"
            if FileManager.default.fileExists(atPath: probe) {
                log("按目录特征命中：" + path)
                session.open(path + "/Documents")
                return TargetApp(container: path)
            }

            session.close(path)
        }

        throw LocatorError.notFound(candidates.count)
    }

    private func bundleIdentifier(ofContainer path: String) -> String? {
        let meta = path + "/.com.apple.mobile_container_manager.metadata.plist"
        guard let data = FileManager.default.contents(atPath: meta),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return nil }
        return plist["MCMMetadataIdentifier"] as? String
    }
}
