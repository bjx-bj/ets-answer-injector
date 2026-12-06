import Foundation

struct WriteReport {
    var filesScanned = 0
    var filesChanged = 0
    var replacements = 0
    var backupDirectory: String?
}

/// 把标准答案写进「用户作答记录」里，等 App 自己上传。
///
/// 作答记录在 `Documents/<MD5(uid)>/xml/`（XML）与本地库 `paperQuest` / `homeworkQuest`
/// 表里；`isSync = 0` 表示待同步，App 下次进试卷/交卷时会把这份数据交给服务端评测。
/// 所以顺序是：改 XML/库 → 置 isSync=0 → 打开一次 App 让同步发生。
final class AnswerWriter {

    private let documents: String
    private let dryRun: Bool
    private var backupRoot: String?

    init(documents: String, dryRun: Bool) {
        self.documents = documents
        self.dryRun = dryRun
    }

    // MARK: - 用户作答 XML

    func userAnswerDirectories() -> [String] {
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(atPath: documents) else { return [] }
        var dirs: [String] = []
        for child in children {
            // 用户名目录 = MD5(uid)，32 位十六进制
            guard child.count == 32, child.allSatisfy({ $0.isHexDigit }) else { continue }
            let xml = documents + "/" + child + "/xml"
            if fm.fileExists(atPath: xml) { dirs.append(xml) }
        }
        if dirs.isEmpty {
            log("没找到 <MD5(uid)>/xml 目录（可能还没做过题，或用户名目录规则变了）")
        } else {
            logf("发现 %ld 个用户作答目录", dirs.count)
        }
        return dirs
    }

    func patchUserAnswers(index: AnswerIndex) -> WriteReport {
        var report = WriteReport()
        guard !index.answers.isEmpty else {
            log("标准答案表为空，跳过作答改写")
            return report
        }

        let fm = FileManager.default
        for dir in userAnswerDirectories() {
            guard let files = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for file in files where file.lowercased().hasSuffix(".xml") {
                let path = dir + "/" + file
                guard let data = fm.contents(atPath: path),
                      var text = String(data: data, encoding: .utf8) else { continue }
                report.filesScanned += 1

                let (patched, count) = Self.rewriteQuestBlocks(text: text, index: index)
                guard count > 0, patched != text else { continue }
                text = patched
                report.replacements += count
                report.filesChanged += 1

                if dryRun {
                    logf("[dry-run] 会改写 %@（%ld 处）", path, count)
                    continue
                }
                backup(path)
                do {
                    try text.data(using: .utf8)?.write(to: URL(fileURLWithPath: path), options: .atomic)
                    logf("改写 %@（%ld 处）", path, count)
                } catch {
                    log("写入失败 \(path)：\(error.localizedDescription)")
                }
            }
        }
        report.backupDirectory = backupRoot
        return report
    }

    /// 按 <quest id="…">…</quest> 分块，块内命中的 <answer> 换成标准答案。
    static func rewriteQuestBlocks(text: String, index: AnswerIndex) -> (String, Int) {
        let blockPattern = try! NSRegularExpression(
            pattern: "<(quest|item|question)\\b([^>]*)>(.*?)</\\1>",
            options: [.dotMatchesLineSeparators, .caseInsensitive])
        let answerPattern = try! NSRegularExpression(
            pattern: "<([A-Za-z0-9_]*answer[A-Za-z0-9_]*)([^>]*)>([^<]*)</\\1>",
            options: [.caseInsensitive])

        let ns = text as NSString
        let matches = blockPattern.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return (text, 0) }

        var output = ""
        var cursor = 0
        var total = 0

        for match in matches {
            output += ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            let block = ns.substring(with: match.range)
            let attributes = ns.substring(with: match.range(at: 2))

            var questID: String?
            for key in ["id", "questId", "quest_id", "itemId", "qid"] {
                if let range = attributes.range(of: "\(key)=\"", options: .caseInsensitive) {
                    let rest = attributes[range.upperBound...]
                    if let end = rest.firstIndex(of: "\"") {
                        questID = String(rest[..<end])
                        break
                    }
                }
            }

            var newBlock = block
            if let id = questID, let answer = index.answers[id] {
                let blockNS = block as NSString
                let answerMatches = answerPattern.matches(in: block,
                                                          range: NSRange(location: 0, length: blockNS.length))
                if !answerMatches.isEmpty {
                    let escaped = NSRegularExpression.escapedTemplate(for: answer)
                    newBlock = answerPattern.stringByReplacingMatches(
                        in: block,
                        range: NSRange(location: 0, length: blockNS.length),
                        withTemplate: "<$1$2>\(escaped)</$1>")
                    total += answerMatches.count
                }
            }
            output += newBlock
            cursor = match.range.location + match.range.length
        }
        output += ns.substring(from: cursor)
        return (output, total)
    }

    // MARK: - 备份

    private func backup(_ path: String) {
        let fm = FileManager.default
        if backupRoot == nil {
            let stamp = Int(Date().timeIntervalSince1970)
            backupRoot = documents + "/.injector_backup/\(stamp)"
            try? fm.createDirectory(atPath: backupRoot!, withIntermediateDirectories: true)
        }
        guard let root = backupRoot else { return }
        let flat = path.replacingOccurrences(of: "/", with: "_")
        let dest = root + "/" + (flat as NSString).lastPathComponent
        if !fm.fileExists(atPath: dest) {
            try? fm.copyItem(atPath: path, toPath: dest)
        }
    }
}
