import Foundation

/// 试卷目录（`Documents/common/papers/`）的索引。
///
/// 目录布局（已用真实包验证）：
///   <MD5 命名的模板包>/res.json + ctrl.json + material/    ← 整卷结构
///   <MD5 命名的内容包>/content.json + content2.json + info.json + material/  ← 一题/一段材料
///   common/                                               ← 公共 html/js/css/图片
///
/// 整卷 = 模板里 `{{stN}}` 槽位按题型顺序 ↔ 同类型的内容包（按 stid 升序）。
final class AnswerIndex {

    static let idKeys = ["questId", "quest_id", "questid", "questionId", "question_id",
                         "qid", "itemId", "item_id", "subjectId", "subId", "xt_xh"]
    static let answerKeys = ["standard_answer", "standardAnswer", "standardanswer",
                             "correctAnswer", "correct_answer", "rightAnswer", "right_answer",
                             "answer", "correct", "key"]

    private(set) var answers: [String: String] = [:]     // 旧结构兜底：题号 → 答案
    private(set) var papers: [Paper] = []
    private(set) var scannedFiles = 0

    var plans: [PlannedQuestion] { papers.flatMap { $0.plan } }
    var choiceCount: Int { plans.filter { $0.kind == .choose }.count }
    var spokenCount: Int { plans.filter { $0.kind == .role }.count }

    static func build(papersRoot: String, maxFileSize: Int = 8 << 20) -> AnswerIndex {
        let index = AnswerIndex()

        // 1) 结构化解析：模板 + 内容包
        index.papers = PaperRepository.load(papersRoot: papersRoot)
        for paper in index.papers {
            logf("模板 %@ 总分=%@ 题目=%ld 段=%ld%@",
                 String(paper.template.folder.prefix(8)),
                 paper.template.totalScore,
                 paper.plan.count,
                 paper.assignments.count,
                 paper.leftovers.isEmpty ? "" : " 未用:" + paper.leftovers.joined(separator: ","))
        }

        // 2) 兜底：把 JSON/XML 里「id 类键 + 答案类键」的老结构也收进来
        let fm = FileManager.default
        guard let packages = try? fm.contentsOfDirectory(atPath: papersRoot) else { return index }
        for package in packages where package != "common" {
            let dir = papersRoot + "/" + package
            guard let files = fm.enumerator(atPath: dir) else { continue }
            for case let relative as String in files {
                let ext = (relative as NSString).pathExtension.lowercased()
                guard ["json", "xml", "res", "ets"].contains(ext) else { continue }
                let full = dir + "/" + relative
                let attrs = (try? fm.attributesOfItem(atPath: full)) ?? [:]
                guard ((attrs[.size] as? Int) ?? 0) < maxFileSize else { continue }
                guard let data = fm.contents(atPath: full) else { continue }
                index.scannedFiles += 1
                if ext == "json" { index.ingestJSON(data) } else { index.ingestXML(data) }
            }
        }

        logf("解析 %ld 个文件；结构化计划 %ld 条，兜底答案 %ld 条",
             index.scannedFiles, index.plans.count, index.answers.count)
        return index
    }

    // MARK: - 兜底解析

    private func ingestJSON(_ data: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: data) else { return }
        walk(object)
    }

    private func walk(_ any: Any) {
        if let dict = any as? [String: Any] {
            var identifier: String?
            for key in Self.idKeys where dict[key] != nil {
                identifier = stringify(dict[key]!); break
            }
            if let identifier = identifier {
                for key in Self.answerKeys where dict[key] != nil {
                    if let value = stringify(dict[key]!), !value.isEmpty {
                        answers[identifier] = value
                        break
                    }
                }
            }
            for (_, value) in dict { walk(value) }
        } else if let array = any as? [Any] {
            for value in array { walk(value) }
        }
    }

    private func stringify(_ value: Any) -> String? {
        switch value {
        case let s as String: return s
        case let n as NSNumber: return n.stringValue
        case let a as [Any]:
            let parts = a.compactMap { stringify($0) }
            return parts.isEmpty ? nil : parts.joined(separator: ",")
        default: return nil
        }
    }

    private func ingestXML(_ data: Data) {
        let parser = XMLParser(data: data)
        let delegate = AnswerXMLDelegate(owner: self)
        parser.delegate = delegate
        parser.parse()
        for (id, value) in delegate.collected where !value.isEmpty {
            answers[id] = value
        }
    }

    // MARK: - 输出

    func dump(limit: Int = 20) {
        for paper in papers {
            log("─ 模板 \(paper.template.folder.prefix(8))  总分 \(paper.template.totalScore)")
            for q in paper.plan.prefix(limit) {
                let head = "[\(q.kind.title)] \(q.label) \(q.score)分"
                let answer = q.answer.count > 70 ? String(q.answer.prefix(70)) + "…" : q.answer
                log("   \(head)  \(answer)")
            }
            if paper.plan.count > limit { log("   …") }
        }
        if papers.isEmpty {
            for (id, value) in answers.prefix(limit) {
                log("   \(id) -> \(value.prefix(40))")
            }
        }
    }
}

/// 收集形如 `<quest id="123"><answer>A</answer></quest>` 的节点（老结构）。
final class AnswerXMLDelegate: NSObject, XMLParserDelegate {

    private let owner: AnswerIndex
    private var currentID: String?
    private var pendingAnswer: String?
    var collected: [String: String] = [:]

    private static let idAttributes = ["id", "questId", "quest_id", "itemId", "qid"]
    private static let answerElements = ["standard_answer", "standardanswer", "correctanswer",
                                        "rightanswer", "answer", "correct", "key"]

    init(owner: AnswerIndex) { self.owner = owner }

    func parser(_ parser: XMLParser, didStartElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?,
                attributes attributeDict: [String: String] = [:]) {
        for attribute in Self.idAttributes where attributeDict[attribute] != nil {
            currentID = attributeDict[attribute]
            break
        }
        if Self.answerElements.contains(elementName.lowercased()) { pendingAnswer = "" }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if pendingAnswer != nil { pendingAnswer? += string }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?) {
        let name = elementName.lowercased()
        if Self.answerElements.contains(name), let id = currentID {
            let value = (pendingAnswer ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty { collected[id] = value }
            pendingAnswer = nil
        }
        if ["quest", "item", "question"].contains(name) { currentID = nil }
    }
}
