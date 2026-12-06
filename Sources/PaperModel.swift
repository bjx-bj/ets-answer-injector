import Foundation

// MARK: - 题型

enum CollectorKind: String {
    case choose  = "collector.choose"
    case role    = "collector.role"
    case picture = "collector.picture"
    case read    = "collector.read"
    case unknown = "collector.unknown"

    var title: String {
        switch self {
        case .choose:  return "听后选择"
        case .role:    return "听后回答"
        case .picture: return "听后转述"
        case .read:    return "短文朗读"
        case .unknown: return "未知"
        }
    }

    init(raw: String?) {
        self = CollectorKind(rawValue: raw ?? "") ?? .unknown
    }
}

// MARK: - 内容包里的题目

struct ChoiceItem {
    let index: String        // xt_xh
    let stem: String         // xt_nr，题干（带 ets_thN 占位）
    let answer: String       // answer，正确选项字母
    let options: [(key: String, text: String)]   // xxlist: xx_mc / xx_nr

    var answerText: String {
        options.first(where: { $0.key == answer })?.text ?? ""
    }
}

struct SpokenItem {
    let index: String        // xh
    let ask: String          // ask
    let keywords: String     // keywords
    let role: String         // role，学生扮演的角色
    let candidates: [String] // std[].value，可接受答案

    var modelAnswer: String? { candidates.first }

    /// 挑一句最稳的：先过滤 ASR 垃圾串（首字母小写 / 单词数 < 2），
    /// 再优先命中 keywords，最后取最短。
    var bestAnswer: String? {
        guard !candidates.isEmpty else { return nil }
        let tokens = keywords
            .split(separator: "|")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }

        let sentenceLike = candidates.filter { Self.looksLikeSentence($0) }
        let pool = sentenceLike.isEmpty ? candidates : sentenceLike
        let scored = pool.map { candidate -> (String, Int) in
            let lower = candidate.lowercased()
            return (candidate, tokens.reduce(0) { $0 + (lower.contains($1) ? 1 : 0) })
        }
        if let best = scored.filter({ $0.1 > 0 }).min(by: { a, b in
            a.1 != b.1 ? a.1 > b.1 : a.0.count < b.0.count
        }) {
            return best.0
        }
        return pool.min(by: { $0.count < $1.count })
    }

    static func looksLikeSentence(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.first, first.isUppercase, trimmed.count >= 4 else { return false }
        guard let last = trimmed.last, ".?!".contains(last) else { return false }
        guard trimmed.split(separator: " ").count >= 2 else { return false }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 .,'?!-")
        return trimmed.unicodeScalars.allSatisfy { allowed.contains($0) }
    }
}

struct PassageItem {
    let topic: String        // picture: topic
    let text: String         // 原文（去标签）
    let keypoints: [String]  // picture: keypoint，按 </br> 切开
    let samples: [String]    // picture: std[]，转述范文
}

// MARK: - 内容包

struct ContentPackage {
    let folder: String
    let stid: Int
    let kind: CollectorKind
    let audio: String
    let script: String                 // role: 对话原文；choose: st_nr
    let choices: [ChoiceItem]
    let spoken: [SpokenItem]
    let passage: PassageItem?
    let readText: String?

    static func load(packageDir: String, folder: String) -> ContentPackage? {
        let fm = FileManager.default
        guard let data = fm.contents(atPath: packageDir + "/content.json"),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let info = root["info"] as? [String: Any]
        else { return nil }

        let kind = CollectorKind(raw: root["structure_type"] as? String)
        let stid = Int(info["stid"] as? String ?? "") ?? 0
        let audio = info["audio"] as? String ?? ""

        var choices: [ChoiceItem] = []
        if let list = info["xtlist"] as? [[String: Any]] {
            for xt in list {
                let options = (xt["xxlist"] as? [[String: Any]] ?? []).map { option -> (String, String) in
                    ((option["xx_mc"] as? String ?? ""), plain(option["xx_nr"] as? String ?? ""))
                }
                choices.append(ChoiceItem(index: xt["xt_xh"] as? String ?? "",
                                          stem: xt["xt_nr"] as? String ?? "",
                                          answer: (xt["answer"] as? String ?? "").trimmingCharacters(in: .whitespaces),
                                          options: options))
            }
        }

        var spoken: [SpokenItem] = []
        if let list = info["question"] as? [[String: Any]] {
            for q in list {
                let candidates = (q["std"] as? [[String: Any]] ?? [])
                    .compactMap { $0["value"] as? String }
                    .filter { !$0.isEmpty }
                spoken.append(SpokenItem(index: q["xh"] as? String ?? "",
                                         ask: q["ask"] as? String ?? "",
                                         keywords: q["keywords"] as? String ?? "",
                                         role: q["role"] as? String ?? "",
                                         candidates: candidates))
            }
        }

        var passage: PassageItem?
        var readText: String?
        if kind == .picture {
            let samples = (info["std"] as? [[String: Any]] ?? []).compactMap { $0["value"] as? String }
            let keypoints = (info["keypoint"] as? String ?? "")
                .components(separatedBy: "</br>")
                .map { plain($0) }
                .filter { !$0.isEmpty }
            passage = PassageItem(topic: info["topic"] as? String ?? "",
                                  text: plain(info["value"] as? String ?? ""),
                                  keypoints: keypoints,
                                  samples: samples)
        }
        if kind == .read {
            readText = info["value"] as? String
        }

        return ContentPackage(folder: folder,
                              stid: stid,
                              kind: kind,
                              audio: audio,
                              script: plain(info["st_nr"] as? String ?? info["value"] as? String ?? ""),
                              choices: choices,
                              spoken: spoken,
                              passage: passage,
                              readText: readText)
    }

    static func plain(_ html: String) -> String {
        html.replacingOccurrences(of: "</p>", with: "\n")
            .replacingOccurrences(of: "<br/>", with: "\n")
            .replacingOccurrences(of: "<br>", with: "\n")
            .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - 整卷模板（res.json）

struct TemplateExam {
    let slot: String        // "{{st1}}"
    let order: String       // exam_order
    let score: String       // exam_score
    let count: String       // exam_count
    let evaluations: [String]
}

struct TemplateSection {
    let order: String
    let name: String        // 听后选择 / 听后回答 / 听后转述 / 短文朗读
    let kind: CollectorKind
    let score: String
    let count: String
    let exams: [TemplateExam]
}

struct PaperTemplate {
    let folder: String
    let totalScore: String
    let sections: [TemplateSection]

    static func load(packageDir: String, folder: String) -> PaperTemplate? {
        guard let data = FileManager.default.contents(atPath: packageDir + "/res.json"),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = root["exam_type_list"] as? [[String: Any]]
        else { return nil }

        var sections: [TemplateSection] = []
        for section in list {
            let exams = (section["exam_list"] as? [[String: Any]] ?? []).map { exam in
                TemplateExam(slot: exam["exam_id"] as? String ?? "",
                             order: exam["exam_order"] as? String ?? "",
                             score: exam["exam_score"] as? String ?? "",
                             count: exam["exam_count"] as? String ?? "",
                             evaluations: (exam["question_list"] as? [[String: Any]] ?? [])
                                 .compactMap { $0["evaluation_type"] as? String })
            }
            sections.append(TemplateSection(order: section["exam_type_order"] as? String ?? "",
                                            name: section["exam_type_name"] as? String ?? "",
                                            kind: CollectorKind(raw: section["exam_type_collect"] as? String),
                                            score: section["exam_type_score"] as? String ?? "",
                                            count: section["exam_type_count"] as? String ?? "",
                                            exams: exams))
        }
        return PaperTemplate(folder: folder,
                             totalScore: root["set_score"] as? String ?? "?",
                             sections: sections)
    }
}

// MARK: - 组装：模板槽位 ↔ 内容包

struct PlannedQuestion {
    let paper: String
    let section: String          // 题型名
    let slot: String             // {{stN}}
    let number: Int              // 卷内段序号
    let kind: CollectorKind
    let score: String
    let label: String            // 题1 / 题2
    let prompt: String           // 题干或问句
    let answer: String           // 该题的正确答案 / 应答句
    let detail: String           // 选项原文、keywords 等
}

struct Paper {
    let template: PaperTemplate
    let assignments: [(TemplateExam, ContentPackage?)]
    let plan: [PlannedQuestion]
    let leftovers: [String]
}

enum PaperRepository {

    /// 扫 papers/ 目录：有 res.json 的是模板，有 content.json 的是内容包。
    /// 槽位按题型顺序匹配同类型的内容包（按 stid 升序），并记录没被用上的包。
    static func load(papersRoot: String) -> [Paper] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: papersRoot) else { return [] }

        var templates: [PaperTemplate] = []
        var contents: [ContentPackage] = []
        for name in names.sorted() where name != "common" {
            let dir = papersRoot + "/" + name
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue else { continue }
            if let template = PaperTemplate.load(packageDir: dir, folder: name) {
                templates.append(template)
            } else if let content = ContentPackage.load(packageDir: dir, folder: name) {
                contents.append(content)
            }
        }
        contents.sort { $0.stid < $1.stid }
        logf("模板 %ld 个，内容包 %ld 个", templates.count, contents.count)

        var papers: [Paper] = []
        for template in templates {
            var used = Set<String>()
            var assignments: [(TemplateExam, ContentPackage?)] = []
            var plan: [PlannedQuestion] = []
            var number = 0

            for section in template.sections {
                for exam in section.exams {
                    number += 1
                    let match = contents.first {
                        $0.kind == section.kind && !used.contains($0.folder)
                    }
                    if let match = match { used.insert(match.folder) }
                    assignments.append((exam, match))

                    guard let content = match else {
                        plan.append(PlannedQuestion(paper: template.folder, section: section.name,
                                                    slot: exam.slot, number: number, kind: section.kind,
                                                    score: exam.score, label: "—",
                                                    prompt: "缺少 \(section.name) 内容包",
                                                    answer: "", detail: ""))
                        continue
                    }
                    plan.append(contentsOf: plans(for: content, template: template, section: section,
                                                  exam: exam, number: number))
                }
            }

            let leftovers = contents.filter { $0.kind != .unknown && !used.contains($0.folder) }
                .map { "\($0.folder.prefix(8))(\($0.kind.title) stid=\($0.stid))" }
            papers.append(Paper(template: template, assignments: assignments, plan: plan, leftovers: leftovers))
        }
        return papers
    }

    private static func plans(for content: ContentPackage, template: PaperTemplate,
                              section: TemplateSection, exam: TemplateExam, number: Int) -> [PlannedQuestion] {
        var result: [PlannedQuestion] = []
        switch content.kind {
        case .choose:
            for item in content.choices {
                result.append(PlannedQuestion(
                    paper: template.folder, section: section.name, slot: exam.slot, number: number,
                    kind: .choose, score: exam.score, label: "题\(item.index)",
                    prompt: ContentPackage.plain(item.stem),
                    answer: item.answer,
                    detail: item.options.map { "\($0.key).\($0.text)" }.joined(separator: " | ")))
            }
        case .role:
            for item in content.spoken {
                result.append(PlannedQuestion(
                    paper: template.folder, section: section.name, slot: exam.slot, number: number,
                    kind: .role, score: exam.score, label: "题\(item.index)",
                    prompt: ContentPackage.plain(item.ask),
                    answer: item.bestAnswer ?? "",
                    detail: "候选\(item.candidates.count) keywords=\(item.keywords)"))
            }
        case .picture:
            if let passage = content.passage, let sample = passage.samples.first {
                result.append(PlannedQuestion(
                    paper: template.folder, section: section.name, slot: exam.slot, number: number,
                    kind: .picture, score: exam.score, label: "转述",
                    prompt: passage.topic,
                    answer: sample,
                    detail: "要点\(passage.keypoints.count)条 范文\(passage.samples.count)篇"))
            }
        case .read:
            let text = ContentPackage.plain(content.readText ?? "")
            result.append(PlannedQuestion(
                paper: template.folder, section: section.name, slot: exam.slot, number: number,
                kind: .read, score: exam.score, label: "朗读",
                prompt: String(text.prefix(40)) + "…",
                answer: text,
                detail: "\(text.count) 字符"))
        case .unknown:
            break
        }
        return result
    }
}
