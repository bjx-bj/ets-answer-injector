import Foundation
import SwiftUI

/// 所有重活都在后台队列跑，@Published 的更新统一切回主线程。
final class InjectorEngine: ObservableObject {

    @Published var containerPath: String = "—"
    @Published var answerCount: Int = 0
    @Published var spokenCount: Int = 0
    @Published var packageHint: String = "—"
    @Published var busy = false
    @Published var dryRun = true
    @Published var maxInode: Double = 4_000_000
    @Published var manualPath: String = UserDefaults.standard.string(forKey: TargetLocator.manualKey) ?? ""
    @Published var papers: [PaperBrief] = []
    @Published var showPapers = false

    private(set) var target: TargetApp?
    private(set) var index: AnswerIndex?
    private var runToken = 0
    private var loggedVersion = false

    // MARK: - 基础

    func logVersion() {
        guard !loggedVersion else { return }
        loggedVersion = true
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        log("ETS 注入器 v\(version) (\(build))")
    }

    func forceIdle() {
        runToken += 1
        busy = false
        log("已手动解除 busy")
    }

    private func run(_ title: String, _ work: @escaping () -> Void) {
        guard !busy else {
            log("[busy] 上一个操作还没结束，点右上「解除卡死」可强制恢复")
            return
        }
        busy = true
        runToken += 1
        let token = runToken
        log("── \(title) ──")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            work()
            DispatchQueue.main.async {
                guard let self = self, self.runToken == token else { return }
                self.busy = false
            }
        }
    }

    private func publish(_ block: @escaping () -> Void) {
        DispatchQueue.main.async(execute: block)
    }

    // MARK: - 定位

    func applyManualPath() {
        let trimmed = manualPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            UserDefaults.standard.removeObject(forKey: TargetLocator.manualKey)
            log("已清除手动容器路径")
        } else {
            UserDefaults.standard.set(trimmed, forKey: TargetLocator.manualKey)
            log("手动容器路径已保存：" + trimmed)
        }
        locate()
    }

    func locate() {
        let maxInode = UInt64(self.maxInode)
        run("定位 E听说中学 容器") { [weak self] in
            guard let self = self else { return }
            self.logVersion()
            EscapeSession.shared.logEnvironment()
            do {
                let app = try TargetLocator().locate(maxInode: maxInode)
                self.target = app
                self.publish { self.containerPath = app.container }
                log("Documents = " + app.documents)

                let fm = FileManager.default
                if let zips = try? fm.contentsOfDirectory(atPath: app.zipRoot) {
                    logf("已下载试卷 zip：%ld 个", zips.count)
                }
                if let dirs = try? fm.contentsOfDirectory(atPath: app.documents) {
                    let userDirs = dirs.filter { $0.count == 32 && $0.allSatisfy { $0.isHexDigit } }
                    log("用户目录：" + (userDirs.isEmpty ? "无" : userDirs.joined(separator: ", ")))
                    for dir in userDirs {
                        let xml = app.documents + "/" + dir + "/xml"
                        let files = (try? fm.contentsOfDirectory(atPath: xml)) ?? []
                        log("  \(dir.prefix(8))…/xml：\(files.count) 个文件")
                    }
                }
                self.reloadPapers(app: app)
            } catch {
                log("定位失败：" + error.localizedDescription)
            }
        }
    }

    // MARK: - 试卷

    /// 不占 busy 通道：点开试卷页时立刻可用。
    func loadPapers() {
        guard let app = target else {
            log("还没定位容器，先点「1 定位容器」")
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.reloadPapers(app: app)
        }
    }

    private func reloadPapers(app: TargetApp) {
        let loaded = PaperRepository.load(papersRoot: app.papersRoot)
        let briefs = loaded.map { paper -> PaperBrief in
            let kinds = Set(paper.template.sections.map { $0.name }).sorted().joined(separator: "/")
            return PaperBrief(id: paper.template.folder,
                              title: "模板 " + paper.template.folder.prefix(8),
                              detail: "\(paper.template.sections.count) 个题型 · \(kinds) · \(paper.plan.count) 道题",
                              score: "总分 \(paper.template.totalScore)")
        }
        publish { self.papers = briefs }
        logf("试卷：%ld 套", briefs.count)
    }

    // MARK: - 数据库

    func inspectDatabase() {
        let dryRun = self.dryRun
        run("查看本地库") { [weak self] in
            guard let self = self, let app = self.target else { log("先点「定位容器」"); return }
            let files = DBPatcher(documents: app.documents, dryRun: dryRun).databaseFiles()
            if files.isEmpty { log("Documents 下没找到 .db / .sqlite") }
            for path in files {
                DBInspector(dbPath: path, dryRun: dryRun).report()
            }
        }
    }

    func markAllFinished() {
        let dryRun = self.dryRun
        run("标记为已完成") { [weak self] in
            guard let self = self, let app = self.target else { log("先点「定位容器」"); return }
            let files = DBPatcher(documents: app.documents, dryRun: dryRun).databaseFiles()
            var total = 0
            for path in files {
                total += DBInspector(dbPath: path, dryRun: dryRun).markAllFinished()
            }
            logf("合计更新 %ld 行%@", total, dryRun ? "（dry-run，未落盘）" : "")
            if !dryRun, total > 0 {
                log("提示：完全退出并重开 E听说，让它重新读库")
            }
        }
    }

    // MARK: - 答案

    func scan() {
        run("扫描试卷包里的标准答案") { [weak self] in
            guard let self = self, let app = self.target else { log("先点「定位容器」"); return }
            let index = AnswerIndex.build(papersRoot: app.papersRoot)
            self.index = index
            self.publish {
                self.answerCount = index.plans.count
                self.spokenCount = index.spokenCount
            }
            index.dump()
        }
    }

    func patchAnswers() {
        let dryRun = self.dryRun
        run("把标准答案写进作答记录") { [weak self] in
            guard let self = self, let app = self.target, let index = self.index else {
                log("先扫描试卷"); return
            }
            let report = AnswerWriter(documents: app.documents, dryRun: dryRun).patchUserAnswers(index: index)
            logf("扫描 %ld 个作答 XML，改写 %ld 个文件，共 %ld 处",
                 report.filesScanned, report.filesChanged, report.replacements)
            if let backup = report.backupDirectory { log("备份目录：" + backup) }
        }
    }

    func patchDatabase() {
        let dryRun = self.dryRun
        run("本地库改分") { [weak self] in
            guard let self = self, let app = self.target, let index = self.index else {
                log("先扫描试卷"); return
            }
            let db = DBPatcher(documents: app.documents, dryRun: dryRun)
            let files = db.databaseFiles()
            logf("发现 %ld 个数据库文件", files.count)
            for path in files {
                log("• " + path)
                log("  表：" + db.listTables(in: path).joined(separator: ", "))
                _ = db.injectResults(in: path, index: index)
                _ = db.forceFullScore(in: path)
            }
        }
    }

    func resetSandboxEscapes() {
        run("释放所有 sandbox extension") { [weak self] in
            EscapeSession.shared.closeAll()
            self?.publish { }
        }
    }
}
