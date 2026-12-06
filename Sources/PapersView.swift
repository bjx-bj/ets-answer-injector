import SwiftUI

struct PaperBrief: Identifiable {
    let id: String          // 模板文件夹名
    let title: String
    let detail: String
    let score: String
}

struct PapersView: View {

    @ObservedObject var engine: InjectorEngine
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationView {
            List {
                Section("试卷（来自 Documents/common/papers）") {
                    if engine.papers.isEmpty {
                        Text("还没有加载，先回上一页点「定位容器」，再点这里刷新")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    ForEach(engine.papers) { paper in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(paper.title).font(.subheadline.weight(.semibold))
                            Text(paper.detail).font(.caption2).foregroundColor(.secondary)
                            Text(paper.score).font(.caption2).foregroundColor(.secondary)
                        }
                    }
                }

                Section("本地库") {
                    Button("查看表结构与样本行") { engine.inspectDatabase() }
                    Button(engine.dryRun ? "标记完成（dry-run）" : "标记完成（写入）") {
                        engine.markAllFinished()
                    }
                }

                Section {
                    Text("E听说 的「已作答」来自本地库的 finishTime / score / completion。真正要让它显示满分，仍需把作答内容写好再让它同步；这里先解决「显示已完成」。")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }
            .navigationTitle("试卷与数据库")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear { engine.loadPapers() }
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("刷新") { engine.loadPapers() }
                }
            }
        }
        .navigationViewStyle(.stack)
    }
}
