import Foundation
import SwiftUI

/// 所有操作都在后台队列跑，@Published 的更新统一切回主线程。
final class InjectorEngine: ObservableObject {

    @Published var containerPath: String = "—"
    @Published var answerCount: Int = 0
    @Published var spokenCount: Int = 0
    @Published var packageHint: String = "—"
    @Published var busy = false
    @Published var dryRun = true
    @Published var maxInode: Double = 4_000_000
    @Published var manualPath: String = UserDefaults.standard.string(forKey: TargetLocator.manualKey) ?? ""

    private(set) var target: TargetApp?
    private(set) var index: AnswerIndex?

    private func run(_ title: String, _ work: @escaping () -> Void) {
        guard !busy else { return }
        busy = true
        log("── \(title) ──")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            work()
            DispatchQueue.main.async { self?.busy = false }
        }
    }

    private func publish(_ block: @escaping () -> Void) {
        DispatchQueue.main.async(execute: block)
    }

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
            EscapeSession.shared.logEnvironment()
            do {
                let app = try TargetLocator().locate(maxInode: maxInode)
                self.target = app
                self.publish { self.containerPath = app.container }
                log("Documents = " + app.documents)

                let fm = FileManager.default
                if let zips = try? fm.contentsOfDirectory(atPath: app.zipRoot) {
                    logf("已下载试卷 zip：%ld 个", zips.count)
                } else {
                    log("还没下载过试卷（common/zip 不存在）")
                }
                if let papers = try? fm.contentsOfDirectory(atPath: app.papersRoot) {
                    logf("已解压试卷：%ld 个", papers.count)
                    self.publish { self.packageHint = "\(papers.count) 个试卷包" }
                }
            } catch {
                log("定位失败：" + error.localizedDescription)
            }
        }
    }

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
